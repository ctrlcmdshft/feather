//
//  LoopbackTunnelManager.swift
//  Feather
//
//  Starts and stops the embedded FeatherTunnel packet tunnel around idevice
//  work. The extension (see FeatherTunnel/PacketTunnelProvider.swift) is the
//  loopback that makes 10.7.0.1 reach this device. A third-party loopback VPN
//  that is already connected is left alone.
//

import Foundation
import NetworkExtension
import IDeviceSwift
import OSLog

struct LoopbackTunnelLease: Sendable {
	/// When true, `finish` stops the Feather+ tunnel after the caller is done.
	let stopWhenDone: Bool
	/// The Feather+ tunnel is the path idevice should use, so a heartbeat can be restarted.
	let usesOurTunnel: Bool

	static let unmanaged = LoopbackTunnelLease(stopWhenDone: false, usesOurTunnel: false)
}

enum IdeviceTiming {
	private static let log = Logger(subsystem: "Feather", category: "Idevice")

	static func event(_ name: String) {
		log.info("idevice \(name, privacy: .public)")
	}

	static func phase(_ name: String, since start: Date) {
		let ms = Int((Date().timeIntervalSince(start) * 1000).rounded())
		log.info("idevice \(name, privacy: .public) \(ms)ms")
	}
}

enum LoopbackTunnelError: LocalizedError, CustomStringConvertible, Sendable {
	case needsApproval
	case timedOut
	case disconnectedWhileStarting
	case unreachable(String)
	case failed(String)
	case unavailableOnMac

	var errorDescription: String? { description }

	var description: String {
		switch self {
		case .needsApproval:
			return "Feather+ needs permission to add a VPN configuration named \(LoopbackTunnelManager.configurationName). When iOS shows “Add VPN Configuration”, tap Allow, then install again."
		case .timedOut:
			return "Feather+ VPN did not connect. If the Add VPN Configuration prompt is still on screen, tap Allow. Otherwise confirm Network Extensions → Packet Tunnel is enabled for \(LoopbackTunnelManager.tunnelBundleIdentifier) and for the app, then rebuild."
		case .disconnectedWhileStarting:
			return "Feather+ VPN disconnected while it was starting. Another VPN may have taken over. Try the install again."
		case .unreachable(let endpoint):
			return "Feather+ VPN is connected, but \(endpoint) is not accepting connections. Turn on Wi-Fi or Airplane Mode and try again. The loopback tunnel needs one of those."
		case .failed(let reason):
			return "Feather+ could not start its loopback VPN. \(reason)"
		case .unavailableOnMac:
			return "Feather+’s built-in loopback VPN runs on iOS. On Mac, use the server installation method."
		}
	}

	static func wrapping(_ error: Error) -> LoopbackTunnelError {
		let ns = error as NSError
		let text = ns.localizedDescription
		if ns.domain == NEVPNErrorDomain, let code = NEVPNError.Code(rawValue: ns.code) {
			switch code {
			case .configurationDisabled, .configurationInvalid, .configurationReadWriteFailed:
				return .needsApproval
			case .connectionFailed:
				return .failed(text)
			default:
				break
			}
		}
		let lowered = text.lowercased()
		if lowered.contains("permission") || lowered.contains("denied") || lowered.contains("not allowed") {
			return .needsApproval
		}
		return .failed(text.isEmpty ? "Unknown VPN error." : text)
	}
}

@MainActor
final class LoopbackTunnelManager {
	static let shared = LoopbackTunnelManager()

	static let automaticKey = "Feather.manageVPNAutomatically"
	static let deviceAddress = "10.7.0.0"
	static let fakeAddress = "10.7.0.1"
	static let subnetMask = "255.255.255.0"

	/// Missing key means on, including the first time idevice is selected.
	static var managesAutomatically: Bool {
		guard UserDefaults.standard.object(forKey: automaticKey) != nil else { return true }
		return UserDefaults.standard.bool(forKey: automaticKey)
	}

	nonisolated static var configurationName: String {
		if let display = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String {
			let trimmed = display.trimmingCharacters(in: .whitespacesAndNewlines)
			if !trimmed.isEmpty, !trimmed.contains("$(") {
				return trimmed
			}
		}
		return "Feather+"
	}

	nonisolated static var tunnelBundleIdentifier: String {
		if let configured = Bundle.main.object(forInfoDictionaryKey: "FeatherTunnelBundleIdentifier") as? String {
			let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
			if trimmed.contains("."), !trimmed.contains("$(") {
				return trimmed
			}
		}
		let base = Bundle.main.bundleIdentifier ?? "com.ctrlcmdshft.Feather"
		return base.hasSuffix(".Tunnel") ? base : base + ".Tunnel"
	}

	private var holds = 0
	private var warmTask: Task<LoopbackTunnelLease, Error>?
	private var cachedManager: NETunnelProviderManager?

	private init() {}

	/// Start the tunnel without waiting. Call when signing begins so it overlaps signing and packaging.
	func prewarm() {
		guard Self.managesAutomatically else { return }
		#if targetEnvironment(macCatalyst)
		return
		#else
		guard warmTask == nil else { return }
		IdeviceTiming.event("tunnel prewarm")
		warmTask = Task { try await self.bringUp(hold: false) }
		#endif
	}

	/// Drop a prewarm that will not be used (signing failed or install was not requested).
	func cancelPrewarm() {
		let pending = warmTask
		warmTask = nil
		Task { @MainActor in
			if let pending {
				_ = try? await pending.value
			}
			guard self.holds == 0 else { return }
			let started = Date()
			await self.stopOurTunnel()
			IdeviceTiming.phase("tunnel down", since: started)
		}
	}

	/// Bring up a loopback path. `hold` is for installs: the matching `finish` stops our tunnel.
	func prepare(hold: Bool) async throws -> LoopbackTunnelLease {
		if let pending = warmTask {
			warmTask = nil
			let lease = try await pending.value
			if hold && lease.usesOurTunnel {
				holds += 1
				return LoopbackTunnelLease(stopWhenDone: true, usesOurTunnel: true)
			}
			return lease
		}
		return try await bringUp(hold: hold)
	}

	/// Schedules the tunnel to stop and returns immediately so the success UI is not blocked.
	func finish(_ lease: LoopbackTunnelLease) {
		guard lease.stopWhenDone else { return }
		holds = max(0, holds - 1)
		guard holds == 0 else { return }
		Task { @MainActor in
			let started = Date()
			await self.stopOurTunnel()
			IdeviceTiming.phase("tunnel down", since: started)
		}
	}

	/// On iOS before 17.4 the lockdown provider is created on a background thread.
	/// Poll that flag instead of sleeping a fixed 800ms.
	func restartLegacyHeartbeatIfNeeded() async {
		guard !HeartbeatManager.shared.isRsd else { return }
		let started = Date()
		HeartbeatManager.shared.start(true)
		let deadline = Date().addingTimeInterval(0.5)
		while HeartbeatManager.shared.isRestartInProgress, Date() < deadline {
			try? await Task.sleep(nanoseconds: 20_000_000)
		}
		IdeviceTiming.phase("heartbeat", since: started)
	}

	private func bringUp(hold: Bool) async throws -> LoopbackTunnelLease {
		guard Self.managesAutomatically else {
			return .unmanaged
		}

		#if targetEnvironment(macCatalyst)
		throw LoopbackTunnelError.unavailableOnMac
		#else
		let started = Date()
		if await ourTunnelIsActive() {
			if await becomeReachable(timeout: 8) {
				IdeviceTiming.phase("tunnel ready", since: started)
				return take(hold: hold, usesOurTunnel: true)
			}
			Logger.misc.error("Feather+ VPN is up but \(Self.fakeAddress) is unreachable. Restarting it.")
			await stopOurTunnel()
		} else if await deviceIsReachable() {
			Logger.misc.info("A loopback VPN is already connected. Leaving it in place.")
			IdeviceTiming.phase("foreign loopback", since: started)
			return LoopbackTunnelLease(stopWhenDone: false, usesOurTunnel: false)
		}

		let manager = try await loadOrCreateManager()
		do {
			try await start(manager)
		} catch {
			await stopOurTunnel()
			throw error
		}
		IdeviceTiming.phase("tunnel up", since: started)
		let ready = Date()
		guard await becomeReachable(timeout: 8) else {
			await stopOurTunnel()
			let heartbeat = HeartbeatManager.shared
			let port = heartbeat.isRsd ? heartbeat.port_rsd : heartbeat.port
			throw LoopbackTunnelError.unreachable("\(heartbeat.ipAddress):\(port)")
		}
		IdeviceTiming.phase("tunnel ready", since: ready)
		return take(hold: hold, usesOurTunnel: true)
		#endif
	}

	private func take(hold: Bool, usesOurTunnel: Bool) -> LoopbackTunnelLease {
		if hold {
			holds += 1
		}
		return LoopbackTunnelLease(stopWhenDone: hold, usesOurTunnel: usesOurTunnel)
	}

	// MARK: Profile

	private func loadOrCreateManager() async throws -> NETunnelProviderManager {
		let ours = try await ourManagers()
		if ours.count > 1 {
			for extra in ours.dropFirst() {
				await remove(extra)
			}
		}

		if let existing = ours.first {
			let manager = try await reload(existing)
			if configurationMatches(manager) {
				cachedManager = manager
				return manager
			}
			applyConfiguration(manager)
			try await save(manager)
			let reloaded = try await reload(manager)
			cachedManager = reloaded
			return reloaded
		}

		let manager = NETunnelProviderManager()
		applyConfiguration(manager)
		try await save(manager)
		let reloaded = try await reload(manager)
		cachedManager = reloaded
		return reloaded
	}

	/// Skip saveToPreferences when the profile is already the Feather+ tunnel.
	/// Saving every install makes iOS show the VPN prompt again.
	private func configurationMatches(_ manager: NETunnelProviderManager) -> Bool {
		guard manager.isEnabled, manager.isOnDemandEnabled == false else { return false }
		guard manager.localizedDescription == Self.configurationName else { return false }
		guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else { return false }
		return proto.providerBundleIdentifier == Self.tunnelBundleIdentifier
			&& proto.serverAddress == Self.configurationName
			&& proto.disconnectOnSleep == false
	}

	private func applyConfiguration(_ manager: NETunnelProviderManager) {
		let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
		proto.providerBundleIdentifier = Self.tunnelBundleIdentifier
		proto.serverAddress = Self.configurationName
		proto.disconnectOnSleep = false
		manager.protocolConfiguration = proto
		manager.localizedDescription = Self.configurationName
		manager.isOnDemandEnabled = false
		manager.isEnabled = true
	}

	private func ourManagers() async throws -> [NETunnelProviderManager] {
		let managers = try await loadAll()
		let bundleID = Self.tunnelBundleIdentifier
		let matched = managers.filter { manager in
			(manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == bundleID
		}
		let active = matched.filter { isActive($0.connection.status) }
		let idle = matched.filter { !isActive($0.connection.status) }
		return active + idle
	}

	private func ourTunnelIsActive() async -> Bool {
		if let cachedManager, isActive(cachedManager.connection.status) {
			return true
		}
		guard let managers = try? await ourManagers() else { return false }
		if let active = managers.first(where: { isActive($0.connection.status) }) {
			cachedManager = active
			return true
		}
		return false
	}

	private func isActive(_ status: NEVPNStatus) -> Bool {
		switch status {
		case .connected, .connecting, .reasserting:
			return true
		default:
			return false
		}
	}

	private func start(_ manager: NETunnelProviderManager) async throws {
		switch manager.connection.status {
		case .connected:
			return
		case .connecting, .reasserting:
			try await wait(for: manager, until: [.connected, .disconnected, .invalid], timeout: 25)
			if manager.connection.status != .connected {
				throw LoopbackTunnelError.disconnectedWhileStarting
			}
			return
		case .disconnecting:
			try await wait(for: manager, until: [.disconnected, .invalid], timeout: 8)
		default:
			break
		}

		let options: [String: NSObject] = [
			"TunnelDeviceIP": Self.deviceAddress as NSString,
			"TunnelFakeIP": Self.fakeAddress as NSString,
			"TunnelSubnetMask": Self.subnetMask as NSString
		]

		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			let box = ContinuationBox(continuation)
			let observer = ObserverToken()
			box.onResume = {
				if let token = observer.value {
					NotificationCenter.default.removeObserver(token)
				}
			}
			observer.value = NotificationCenter.default.addObserver(
				forName: .NEVPNStatusDidChange,
				object: manager.connection,
				queue: .main
			) { _ in
				switch manager.connection.status {
				case .connected:
					box.resume(with: nil)
				case .disconnected, .invalid:
					box.resume(with: LoopbackTunnelError.disconnectedWhileStarting)
				default:
					break
				}
			}

			do {
				try manager.connection.startVPNTunnel(options: options)
			} catch {
				box.resume(with: LoopbackTunnelError.wrapping(error))
				return
			}

			if manager.connection.status == .connected {
				box.resume(with: nil)
			}

			Task { @MainActor in
				try? await Task.sleep(nanoseconds: 25_000_000_000)
				box.resume(with: LoopbackTunnelError.timedOut)
			}
		}
	}

	private func stopOurTunnel() async {
		let managers: [NETunnelProviderManager]
		if let cachedManager {
			managers = [cachedManager]
		} else if let loaded = try? await ourManagers() {
			managers = loaded
		} else {
			return
		}
		for manager in managers where isActive(manager.connection.status) || manager.connection.status == .disconnecting {
			manager.connection.stopVPNTunnel()
			try? await wait(for: manager, until: [.disconnected, .invalid], timeout: 8)
		}
	}

	private func wait(
		for manager: NETunnelProviderManager,
		until statuses: Set<NEVPNStatus>,
		timeout: TimeInterval
	) async throws {
		if statuses.contains(manager.connection.status) { return }
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			let box = ContinuationBox(continuation)
			let observer = ObserverToken()
			box.onResume = {
				if let token = observer.value {
					NotificationCenter.default.removeObserver(token)
				}
			}
			observer.value = NotificationCenter.default.addObserver(
				forName: .NEVPNStatusDidChange,
				object: manager.connection,
				queue: .main
			) { _ in
				if statuses.contains(manager.connection.status) {
					box.resume(with: nil)
				}
			}
			if statuses.contains(manager.connection.status) {
				box.resume(with: nil)
			}
			Task { @MainActor in
				try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
				box.resume(with: LoopbackTunnelError.timedOut)
			}
		}
	}

	private func loadAll() async throws -> [NETunnelProviderManager] {
		try await withCheckedThrowingContinuation { continuation in
			NETunnelProviderManager.loadAllFromPreferences { managers, error in
				if let error {
					continuation.resume(throwing: LoopbackTunnelError.wrapping(error))
				} else {
					continuation.resume(returning: managers ?? [])
				}
			}
		}
	}

	private func save(_ manager: NETunnelProviderManager) async throws {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			manager.saveToPreferences { error in
				if let error {
					continuation.resume(throwing: LoopbackTunnelError.wrapping(error))
				} else {
					continuation.resume()
				}
			}
		}
	}

	private func reload(_ manager: NETunnelProviderManager) async throws -> NETunnelProviderManager {
		try await withCheckedThrowingContinuation { continuation in
			manager.loadFromPreferences { error in
				if let error {
					continuation.resume(throwing: LoopbackTunnelError.wrapping(error))
				} else {
					continuation.resume(returning: manager)
				}
			}
		}
	}

	private func remove(_ manager: NETunnelProviderManager) async {
		await withCheckedContinuation { continuation in
			manager.removeFromPreferences { _ in
				continuation.resume()
			}
		}
	}

	// MARK: Reachability

	private func becomeReachable(timeout: TimeInterval) async -> Bool {
		let deadline = Date().addingTimeInterval(timeout)
		while Date() < deadline {
			if await deviceIsReachable() {
				return true
			}
			try? await Task.sleep(nanoseconds: 30_000_000)
		}
		return false
	}

	/// A closed loopback port fails in milliseconds. 150ms only covers a blackholed route.
	/// The secondary port is tried only after the primary misses, so a live tunnel is not
	/// charged for the port that is not listening.
	private func deviceIsReachable() async -> Bool {
		let heartbeat = HeartbeatManager.shared
		let host = heartbeat.ipAddress
		let primary: UInt16 = heartbeat.isRsd ? heartbeat.port_rsd : heartbeat.port
		let secondary: UInt16 = heartbeat.isRsd ? heartbeat.port : heartbeat.port_rsd
		if await Self.probe(host: host, port: primary, timeout: 0.15) {
			return true
		}
		if primary == secondary {
			return false
		}
		return await Self.probe(host: host, port: secondary, timeout: 0.15)
	}

	private nonisolated static func probe(host: String, port: UInt16, timeout: Double) async -> Bool {
		await Task.detached(priority: .userInitiated) {
			tcpProbe(host: host, port: port, timeout: timeout)
		}.value
	}
}

private final class ObserverToken: @unchecked Sendable {
	var value: NSObjectProtocol?
}

private final class ContinuationBox: @unchecked Sendable {
	private var continuation: CheckedContinuation<Void, Error>?
	private let lock = NSLock()
	var onResume: (@Sendable () -> Void)?

	init(_ continuation: CheckedContinuation<Void, Error>) {
		self.continuation = continuation
	}

	func resume(with error: Error?) {
		lock.lock()
		let continuation = self.continuation
		self.continuation = nil
		lock.unlock()
		guard let continuation else { return }
		onResume?()
		if let error {
			continuation.resume(throwing: error)
		} else {
			continuation.resume()
		}
	}
}

private func tcpProbe(host: String, port: UInt16, timeout: Double) -> Bool {
	let socketFD = socket(AF_INET, SOCK_STREAM, 0)
	if socketFD < 0 { return false }
	defer { close(socketFD) }

	let flags = fcntl(socketFD, F_GETFL, 0)
	if flags < 0 || fcntl(socketFD, F_SETFL, flags | O_NONBLOCK) < 0 {
		return false
	}

	var address = sockaddr_in()
	address.sin_family = sa_family_t(AF_INET)
	address.sin_port = CFSwapInt16HostToBig(port)
	guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
		return false
	}

	let connectResult = withUnsafePointer(to: &address) {
		$0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
			connect(socketFD, pointer, socklen_t(MemoryLayout<sockaddr_in>.size))
		}
	}

	if connectResult == 0 { return true }
	if errno != EINPROGRESS { return false }

	var writeSet = fd_set()
	__darwin_fd_set(socketFD, &writeSet)
	var time = timeval()
	time.tv_sec = Int(timeout)
	time.tv_usec = __darwin_suseconds_t((timeout - Double(Int(timeout))) * 1_000_000)
	let selected = select(socketFD + 1, nil, &writeSet, nil, &time)
	if selected <= 0 { return false }

	var socketError: Int32 = 0
	var length = socklen_t(MemoryLayout<Int32>.size)
	if getsockopt(socketFD, SOL_SOCKET, SO_ERROR, &socketError, &length) < 0 {
		return false
	}
	return socketError == 0
}
