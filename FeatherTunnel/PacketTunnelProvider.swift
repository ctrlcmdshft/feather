//
//  PacketTunnelProvider.swift
//  FeatherTunnel
//
//  Loopback packet tunnel so on-device idevice/lockdownd can be reached at
//  10.7.0.1 (the address HeartbeatManager uses) without a separate VPN app.
//
//  The IPv4 rewrite is adapted from StosVPN's PacketTunnelProvider
//  (https://github.com/SideStore/StosVPN), Copyright (c) 2025 SideStore Team.
//  Feather+ uses that code under the StosVPN license reproduced in
//  STOSVPN-LICENSE.txt. This is not a copy of the StosVPN app.
//
//  StosVPN reflects packets between the tunnel address (10.7.0.0) and the
//  address clients dial (10.7.0.1), and excludes the default route so the
//  tunnel does not carry the user's other traffic. Checksums are recomputed
//  after the address rewrite; StosVPN leaves them stale, which some iOS
//  versions drop.
//

import NetworkExtension

public class PacketTunnelProvider: NEPacketTunnelProvider {
	private var tunnelDeviceIp = "10.7.0.0"
	private var tunnelFakeIp = "10.7.0.1"
	private var tunnelSubnetMask = "255.255.255.0"

	private var deviceIpValue: UInt32 = 0
	private var fakeIpValue: UInt32 = 0
	private var isRunning = false
	private let stateLock = NSLock()

	override public func startTunnel(
		options: [String: NSObject]?,
		completionHandler: @escaping (Error?) -> Void
	) {
		if let deviceIp = options?["TunnelDeviceIP"] as? String, !deviceIp.isEmpty {
			tunnelDeviceIp = deviceIp
		}
		if let fakeIp = options?["TunnelFakeIP"] as? String, !fakeIp.isEmpty {
			tunnelFakeIp = fakeIp
		}
		if let mask = options?["TunnelSubnetMask"] as? String, !mask.isEmpty {
			tunnelSubnetMask = mask
		}

		deviceIpValue = Self.ipv4(tunnelDeviceIp)
		fakeIpValue = Self.ipv4(tunnelFakeIp)

		let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: tunnelDeviceIp)
		let ipv4 = NEIPv4Settings(addresses: [tunnelDeviceIp], subnetMasks: [tunnelSubnetMask])
		ipv4.includedRoutes = [
			NEIPv4Route(destinationAddress: tunnelDeviceIp, subnetMask: tunnelSubnetMask)
		]
		ipv4.excludedRoutes = [.default()]
		settings.ipv4Settings = ipv4

		setTunnelNetworkSettings(settings) { [weak self] error in
			guard let self else {
				completionHandler(error)
				return
			}
			if let error {
				completionHandler(error)
				return
			}
			self.stateLock.lock()
			self.isRunning = true
			self.stateLock.unlock()
			self.readPackets()
			completionHandler(nil)
		}
	}

	override public func stopTunnel(
		with reason: NEProviderStopReason,
		completionHandler: @escaping () -> Void
	) {
		stateLock.lock()
		isRunning = false
		stateLock.unlock()
		completionHandler()
	}

	private func readPackets() {
		packetFlow.readPackets { [weak self] packets, protocols in
			guard let self else { return }
			self.stateLock.lock()
			let running = self.isRunning
			self.stateLock.unlock()
			guard running else { return }

			let rewritten = packets.map { self.rewrite($0) }
			self.packetFlow.writePackets(rewritten, withProtocols: protocols)
			self.readPackets()
		}
	}

	/// Swap 10.7.0.0 and 10.7.0.1 the same way StosVPN does, then fix checksums.
	private func rewrite(_ packet: Data) -> Data {
		guard packet.count >= 20 else { return packet }
		var packet = packet
		let count = packet.count
		packet.withUnsafeMutableBytes { raw in
			guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
			guard base[0] >> 4 == 4 else { return }
			let ihl = Int(base[0] & 0x0F) * 4
			guard ihl >= 20, count >= ihl else { return }

			let source = Self.readIPv4(base, 12)
			let destination = Self.readIPv4(base, 16)
			var changed = false
			if source == deviceIpValue {
				Self.writeIPv4(base, 12, fakeIpValue)
				changed = true
			}
			if destination == fakeIpValue {
				Self.writeIPv4(base, 16, deviceIpValue)
				changed = true
			}
			guard changed else { return }

			let declaredLength = Int((UInt16(base[2]) << 8) | UInt16(base[3]))
			let packetLength = (declaredLength >= ihl && declaredLength <= count) ? declaredLength : count

			base[10] = 0
			base[11] = 0
			Self.writeChecksum(base, 10, Self.checksum(base, length: ihl))

			let fragmentOffset = ((UInt16(base[6]) << 8) | UInt16(base[7])) & 0x1FFF
			guard fragmentOffset == 0 else { return }

			let proto = base[9]
			if proto == 6, packetLength >= ihl + 20 {
				Self.fixTransportChecksum(base, packetLength: packetLength, ihl: ihl, checksumOffset: 16)
			} else if proto == 17, packetLength >= ihl + 8 {
				let checksumOffset = ihl + 6
				let hadChecksum = base[checksumOffset] != 0 || base[checksumOffset + 1] != 0
				guard hadChecksum else { return }
				Self.fixTransportChecksum(base, packetLength: packetLength, ihl: ihl, checksumOffset: 6)
				if base[checksumOffset] == 0 && base[checksumOffset + 1] == 0 {
					base[checksumOffset] = 0xFF
					base[checksumOffset + 1] = 0xFF
				}
			}
		}
		return packet
	}

	private static func ipv4(_ string: String) -> UInt32 {
		let parts = string.split(separator: ".")
		guard parts.count == 4,
			  let b1 = UInt32(parts[0]),
			  let b2 = UInt32(parts[1]),
			  let b3 = UInt32(parts[2]),
			  let b4 = UInt32(parts[3]) else {
			return 0
		}
		return (b1 << 24) | (b2 << 16) | (b3 << 8) | b4
	}

	private static func readIPv4(_ bytes: UnsafePointer<UInt8>, _ offset: Int) -> UInt32 {
		(UInt32(bytes[offset]) << 24)
			| (UInt32(bytes[offset + 1]) << 16)
			| (UInt32(bytes[offset + 2]) << 8)
			| UInt32(bytes[offset + 3])
	}

	private static func writeIPv4(_ bytes: UnsafeMutablePointer<UInt8>, _ offset: Int, _ value: UInt32) {
		bytes[offset] = UInt8((value >> 24) & 0xFF)
		bytes[offset + 1] = UInt8((value >> 16) & 0xFF)
		bytes[offset + 2] = UInt8((value >> 8) & 0xFF)
		bytes[offset + 3] = UInt8(value & 0xFF)
	}

	private static func writeChecksum(_ bytes: UnsafeMutablePointer<UInt8>, _ offset: Int, _ value: UInt16) {
		bytes[offset] = UInt8(value >> 8)
		bytes[offset + 1] = UInt8(value & 0xFF)
	}

	private static func checksum(_ bytes: UnsafePointer<UInt8>, length: Int) -> UInt16 {
		var sum: UInt32 = 0
		var index = 0
		while index + 1 < length {
			sum += (UInt32(bytes[index]) << 8) | UInt32(bytes[index + 1])
			index += 2
		}
		if index < length {
			sum += UInt32(bytes[index]) << 8
		}
		while (sum >> 16) != 0 {
			sum = (sum & 0xFFFF) + (sum >> 16)
		}
		return ~UInt16(sum & 0xFFFF)
	}

	private static func fixTransportChecksum(
		_ bytes: UnsafeMutablePointer<UInt8>,
		packetLength: Int,
		ihl: Int,
		checksumOffset: Int
	) {
		let absolute = ihl + checksumOffset
		guard packetLength >= absolute + 2 else { return }
		bytes[absolute] = 0
		bytes[absolute + 1] = 0

		var sum: UInt32 = 0
		for offset in [12, 14, 16, 18] {
			sum += (UInt32(bytes[offset]) << 8) | UInt32(bytes[offset + 1])
		}
		sum += UInt32(bytes[9])
		let segmentLength = packetLength - ihl
		sum += UInt32(segmentLength)

		var index = ihl
		while index + 1 < packetLength {
			sum += (UInt32(bytes[index]) << 8) | UInt32(bytes[index + 1])
			index += 2
		}
		if index < packetLength {
			sum += UInt32(bytes[index]) << 8
		}
		while (sum >> 16) != 0 {
			sum = (sum & 0xFFFF) + (sum >> 16)
		}
		writeChecksum(bytes, absolute, ~UInt16(sum & 0xFFFF))
	}
}
