//
//  SettingsTunnelView.swift
//  Feather (idevice)
//
//  Created by samara on 29.04.2025.
//

import SwiftUI
import NimbleViews
import IDeviceSwift

// MARK: - View
struct TunnelView: View {
	@State private var _isImportingPairingPresenting = false
	
	@AppStorage(LoopbackTunnelManager.automaticKey) private var manageVPNAutomatically = true
	@State var doesHavePairingFile = false
	@State private var isLocalDevVpnAvailable = false
	
	// MARK: Body
	var body: some View {
		Group {
			Section {
				Toggle(.localized("Manage VPN automatically"), isOn: $manageVPNAutomatically)
			} footer: {
				Text(.localized("When this is on, Feather+ starts its loopback VPN before an idevice install and stops it afterward, so another VPN such as Tailscale can reconnect. The first time, iOS asks you to add a VPN configuration named Feather+. If LocalDevVPN or another loopback VPN is already connected, Feather+ leaves it alone. Restart Heartbeat on older iOS leaves the Feather+ VPN connected until the next install finishes."))
			}

			Section {
				if #available(iOS 17.4, *) {
				} else {
					_tunnelInfo()
					TunnelHeaderView()
				}
			} footer: {
				if doesHavePairingFile {
					Text(.localized("Seems like you've gotten your hands on your pairing file!"))
				} else {
					Text(.localized("No pairing file found, please import it."))
				}
			}
			
			Section {
				Button(.localized("Import Pairing File"), systemImage: "square.and.arrow.down") {
					_isImportingPairingPresenting = true
				}
				if #available(iOS 17.4, *) {
				} else {
					Button(.localized("Restart Heartbeat"), systemImage: "arrow.counterclockwise") {
						Task { @MainActor in
							do {
								_ = try await LoopbackTunnelManager.shared.prepare(hold: false)
							} catch {
								UIAlertController.showAlertWithOk(
									title: .localized("VPN"),
									message: error.localizedDescription
								)
								return
							}

							HeartbeatManager.shared.start(true)
							let connected = await Task.detached(priority: .userInitiated) {
								HeartbeatManager.shared.checkSocketConnection().isConnected
							}.value
							if !connected {
								UIAlertController.showAlertWithOk(
									title: "Socket",
									message: "Unable to connect to TCP. Make sure the Feather+ loopback VPN is connected and you are on Wi-Fi or Airplane Mode."
								)
							}
						}
					}
				}
			}
			
			NBSection(.localized("Help")) {
				Button(.localized("Pairing File Guide"), systemImage: "questionmark.circle") {
					UIApplication.open("https://github.com/claration/Impactor#pairing-file")
				}
				if isLocalDevVpnAvailable {
					Button(.localized("Connect to LocalDevVPN"), systemImage: "link") {
						UIApplication.open("localdevvpn://enable?scheme=feather")
					}
				} else {
					Button(.localized("Download LocalDevVPN"), systemImage: "arrow.down.app") {
						UIApplication.open("https://apps.apple.com/us/app/localdevvpn/id6755608044")
					}
				}
			}
		}
		.sheet(isPresented: $_isImportingPairingPresenting) {
			FileImporterRepresentableView(
				allowedContentTypes:  [.xmlPropertyList, .plist, .mobiledevicepairing],
				onDocumentsPicked: { urls in
					guard let selectedFileURL = urls.first else { return }
					FR.movePairing(selectedFileURL)
					doesHavePairingFile = true
				}
			)
			.ignoresSafeArea()
		}
		.onAppear {
			doesHavePairingFile = FileManager.default.fileExists(atPath: HeartbeatManager.pairingFile())
				? true
				: false
			if let url = URL(string: "localdevvpn://") {
				isLocalDevVpnAvailable = UIApplication.shared.canOpenURL(url)
			} else {
				isLocalDevVpnAvailable = false
			}
		}
	}
	
	@ViewBuilder
	private func _tunnelInfo() -> some View {
		HStack {
			VStack(alignment: .leading, spacing: 6) {
				Text(.localized("Heartbeat"))
					.font(.headline)
				Text(.localized("The heartbeat is activated in the background, it will restart when the app is re-opened or prompted. If the status below is pulsing, that means its healthy."))
					.font(.subheadline)
					.foregroundStyle(.secondary)
			}
			.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
		}
	}
}
