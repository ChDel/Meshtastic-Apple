//
//  Connect.swift
//  Meshtastic Apple
//
//  Copyright(c) Garth Vander Houwen 8/18/21.
//

import SwiftUI
import MapKit
@preconcurrency import SwiftData
import CoreLocation
import CoreBluetooth
import MeshtasticProtobufs
import OSLog
import TipKit

struct Connect: View {
	
	@Environment(\.modelContext) private var context
	@EnvironmentObject var accessoryManager: AccessoryManager
	@EnvironmentObject var lockdown: LockdownCoordinator
	@Environment(\.colorScheme) private var colorScheme
	@Environment(\.openURL) private var openURL
	@State var router: Router
	@State var node: NodeInfoEntity?
	@State private var firmwareUpdateNotice: FirmwareUpdateNotice?
	/// The update started from the Connect notice. Kept apart from the notice, which clears when
	/// the radio disconnects; the update disconnects it on purpose and the sheet has to stay up.
	@State private var firmwareUpdatePlan: FirmwareUpdatePlan?
	/// The window radio the update sheet works with: the radio the plan is for, by its number, so
	/// the sheet keeps to it when the window shows another radio or another radio becomes the first
	/// (feature 022). Set with the plan (`openDownloadedFirmwareUpdate`).
	@State private var firmwareUpdateWindow = RadioWindow.firstRadio
	/// An update whose download has finished, until the view as it is now decides whether it opens
	/// (`openDownloadedFirmwareUpdate`). `startFirmwareUpdate` still sees the window's radio from
	/// before the download.
	@State private var downloadedFirmwareUpdatePlan: FirmwareUpdatePlan?
	@State var showSecurityVersionNag = false
	@ObservedObject private var liveActivities = MeshLiveActivityManager.shared
#if os(iOS) && !targetEnvironment(macCatalyst)
	@ObservedObject private var widgetInventory = WidgetInventory.shared
#endif
	@ObservedObject var manualConnections = ManualConnectionList.shared
	@ObservedObject private var nymeaProvisioning = NymeaProvisioningManager.shared
	@Environment(\.scenePhase) private var scenePhase
	@Environment(\.eventFirmwarePresentation) private var eventPresentation
	@Environment(\.openEventFirmwareInfo) private var openEventFirmwareInfo
	@Environment(\.openRadioSetup) private var openRadioSetup
	@State private var pendingNymeaDevice: NymeaDiscoveredDevice?
	@State private var isSwitchingRadio = false
	/// Why a connect link's radio couldn't connect (#2969).
	@State private var connectLinkError: String?
	@State private var showingShutdownConfirm = false
	@State private var showingShareContactQR = false
	@State private var showingWidgetsSheet = false
	/// The connected node as a plain protobuf value, copied when the share menu item is tapped.
	/// The sheet outlives the row it was opened from, and reading a faulted @Model after a
	/// reconnect traps, so nothing SwiftData-backed is held here.
	@State private var shareContactNode: NodeInfo?
	/// Stable identity of the node whose context menu opened the shutdown dialog, captured at tap
	/// time so the confirmation can't drift to a different node if the connection changes first.
	@State private var pendingShutdownNodeNum: Int64?
	/// The last number the window's radio had, kept while it has none, so a switch to another
	/// radio that passes through nil still counts as one (`windowRadioNumChanged`).
	@State private var lastWindowRadioNum: Int64?
	/// All cached event-firmware editions, kept live via `@Query` so branding data
	/// refreshes automatically once the bundled seed or a later background API refresh populates
	/// or updates a row, with no manual re-fetch wiring on connect or appear.
	@Query private var eventFirmwareEditions: [EventFirmwareEntity]

	/// The radio this window works with (feature 022, D-19, T303), and what it reads about it.
	@Environment(\.windowRadio) private var windowRadio
	@Environment(\.selectWindowRadio) private var selectWindowRadio
	/// The window's radio, when the user asks to remove it (D-18).
	@State private var radioToRemove: RadioToRemove?
	/// This tab's radio list, among the Connect screens that keep discovery going.
	@State private var connectScreenID = UUID()
	private var radioSession: RadioSession? { accessoryManager.session(for: windowRadio) }
	private var link: RadioLinkStatus { accessoryManager.linkStatus(for: windowRadio) }
	private var isRadioConnected: Bool { accessoryManager.isConnected(windowRadio) }
	private var isRadioConnecting: Bool { accessoryManager.isConnecting(windowRadio) }
	private var radioFirmwareEdition: FirmwareEditions { radioSession?.firmwareEdition ?? .vanilla }
	/// The connected radios this window doesn't show; tapping one shows it (W-13).
	private var otherConnectedRadios: [Device] {
		accessoryManager.connectedRadios.filter { $0.id != radioSession?.device.id }
	}
	/// This window's radio, to disconnect: its session's, or the one it's connecting, also on
	/// another device it's known by (W-03): the device whose connection the window shows.
	private var radioDeviceId: UUID? {
		if let session = radioSession { return session.device.id }
		return windowRadio.deviceId == nil ? accessoryManager.firstDeviceId : accessoryManager.linkDeviceId(for: windowRadio)
	}
	/// This window's radio when it's one of the user's and is off: shown with Connect (W-02). For
	/// the one window's first radio, the preferred radio once the user has several; a single
	/// radio's window is as before, and one released for a firmware update isn't offered.
	private var offlineWindowRadio: OfflineRadio? {
		if windowRadio.deviceId != nil {
			return accessoryManager.offlineRadio(for: windowRadio)
		}
		guard accessoryManager.hasSeveralRadios, !accessoryManager.firstRadioReleasedForUpdate, !isRadioConnected, !isRadioConnecting,
			  let preferred = UUID(uuidString: PreferredRadio.peripheralId) else {
			return nil
		}
		return accessoryManager.offlineRadio(preferred)
	}

	/// The window's radio's off row says why its last connect failed itself (T472).
	private var offlineRowShowsError: Bool {
		guard let offlineWindowRadio, case .couldNotConnect = accessoryManager.status(of: offlineWindowRadio) else { return false }
		return true
	}

	/// Disconnects this window's radio. On iPhone and iPad with several radios the window keeps
	/// showing it, off, until the user picks another (W-02); a single radio's window is as before.
	/// `OneWindowRadioScope` keeps it for every Disconnect, told before the link closes (review
	/// V27-7, V28-1); picking it here first also covers a radio still connecting, which the window
	/// hasn't shown connected, so the scope wouldn't know it as its radio.
	private func disconnectWindowRadio() {
		guard link.canDisconnect, let radioDeviceId else { return }
		if !RadioWindows.areEnabled, accessoryManager.hasSeveralRadios {
			selectWindowRadio(radioDeviceId)
		}
		// Its connect on the window's own device before the radio there has reported its number
		// (`linkDeviceId(for:)`): the window's radio is the one the user disconnects, also on the
		// other devices it's known by and at the next launch (W-02, W-03).
		let unconfirmedRadio = accessoryManager.radioNumsNow[radioDeviceId] == nil ? accessoryManager.radioNum(of: windowRadio) : nil
		Task {
			await accessoryManager.disconnectRadio(radioDeviceId)
			if let unconfirmedRadio {
				await accessoryManager.setRadioRemembered(unconfirmedRadio, false)
				await accessoryManager.stopRadio(unconfirmedRadio, onDevicesOtherThan: radioDeviceId)
			}
		}
	}

	/// This window's radio's number while Remove Radio can be offered for it: connected with its
	/// connect done (review V27-5).
	private var removableRadioNum: Int64? {
		guard let num = radioSession?.nodeNum, accessoryManager.canRemoveRadio(num) else { return nil }
		return num
	}

	/// Asks to remove this window's connected radio (D-18).
	private func askToRemoveWindowRadio(_ device: Device) {
		guard let radioNum = removableRadioNum else { return }
		radioToRemove = RadioToRemove(nodeNum: radioNum, name: device.longName ?? device.name)
	}

	private var sortedAvailableDevices: [Device] {
		accessoryManager.devices.sorted { lhs, rhs in
			let preferredId = PreferredRadio.peripheralId
			let lhsIsPreferred = lhs.id.uuidString == preferredId
			let rhsIsPreferred = rhs.id.uuidString == preferredId

			if lhsIsPreferred != rhsIsPreferred {
				return lhsIsPreferred
			}

			return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
		}
	}

	/// Discovered radios that aren't connected yet (feature 022).
	/// Radios that can be added while connected: the discovered ones, and saved manual
	/// connections (a TCP radio Bonjour doesn't find), none of them already connected (T156), also
	/// on another device it's known by (T472), nor the window's own radio that's off, which shows
	/// above with its own Connect, nor one being removed.
	private var addableDevices: [Device] {
		let discovered = sortedAvailableDevices
		let manual = manualConnections.connectionsList.filter { saved in !discovered.contains { $0.id == saved.id } }
		return (discovered + manual).filter {
			!accessoryManager.isRadioConnected($0.id) && !accessoryManager.isOtherDeviceOfConnectedRadio($0) && isOfferedToConnect($0)
		}
	}

	/// The discovered radios with no radio connected, but for the window's own radio that's off,
	/// shown above, and one being removed.
	private var availableDevices: [Device] {
		sortedAvailableDevices.filter(isOfferedToConnect)
	}

	/// Not the window's own radio that's off, by any device it's known by (W-03), nor a radio
	/// being removed (review V27-2). A serial port or manual TCP address it's known by is still
	/// offered, but for the one it's listed by: another radio may be on it now.
	private func isOfferedToConnect(_ device: Device) -> Bool {
		guard !accessoryManager.deviceIdsBeingRemoved.contains(device.id) else { return false }
		guard let radio = offlineWindowRadio else { return true }
		if device.id == radio.deviceId { return false }
		return accessoryManager.knownNodeNums[device.id] != radio.nodeNum || RadioDeviceIds.isByAddress(device)
	}

	/// The connected node, but only while it's still a live SwiftData object.
	///
	/// `node` is cached in `@State` and survives across connection state changes, so after a
	/// disconnect/reconnect or node switch — which recreate the ModelContext/container — the
	/// cached reference can become faulted or detached. Reading any real attribute on a faulted
	/// `@Model` traps (`_SD_get_faulting_backingdata` → `SIGTRAP`), and because the Connect tab
	/// is always mounted and re-renders on `accessoryManager` state changes, that trap fires
	/// during render. `modelContext` is safe metadata (nil on a detached/deleted object), so
	/// gating every read through this accessor prevents the crash. (Same guard pattern as #1944.)
	private var safeNode: NodeInfoEntity? {
		Connect.liveNode(node)
	}

	/// This window's radio's LoRa preset, or "Custom" when it uses its own modem settings.
	/// Nil until the radio has sent its LoRa config, or if `node` is not the window's radio.
	private var presetName: String? {
		guard let node = safeNode,
			  node.num == accessoryManager.nodeNum(for: windowRadio),
			  let loRaConfig = node.loRaConfig,
			  loRaConfig.modelContext != nil else { return nil }
		if !loRaConfig.usePreset {
			return String(localized: "Custom", comment: "LoRa preset shown when the radio uses its own modem settings")
		}
		return ModemPresets(rawValue: Int(loRaConfig.modemPreset))?.description
	}

	/// The window's radio reported no LoRa region. Read from its session, which the radio's
	/// config and the app's own LoRa saves keep current.
	private var isUnsetRegion: Bool {
		accessoryManager.loRaRegionCode(for: windowRadio) == RegionCodes.unset.rawValue
	}

	/// Returns `node` only while it is still a live SwiftData object (`modelContext != nil`),
	/// otherwise nil. Reading attributes on a faulted/detached `@Model` traps, so callers gate
	/// every read through this. Static + value-in/value-out so it can be unit-tested directly.
	static func liveNode(_ node: NodeInfoEntity?) -> NodeInfoEntity? {
		guard let node, node.modelContext != nil, !node.isDeleted else { return nil }
		return node
	}

	/// The user a shutdown should be sent to, or nil when the shutdown must be safely skipped.
	///
	/// Resolved at confirm time — never captured ahead of the dialog — so a faulted/detached
	/// `@Model` is gated by `liveNode` rather than trapping (the #2006 crash class). It also
	/// verifies the live node still matches `expectedNum`, the identity captured when the menu was
	/// opened: the dialog deliberately survives connection changes, so without this check a radio
	/// switch between the long-press and tapping "Shutdown Node?" would shut down the newly
	/// connected node instead of the one the user chose.
	///
	/// The node must also be `windowRadioNum`, the radio the window shows now. With several radios
	/// the other ones stay connected, so a node left over from the radio the window showed before
	/// would otherwise be shut down while the window shows another.
	static func shutdownTarget(for node: NodeInfoEntity?, expectedNum: Int64?, windowRadioNum: Int64?) -> UserEntity? {
		guard let expectedNum, expectedNum == windowRadioNum, let live = liveNode(node), live.num == expectedNum else { return nil }
		return live.user
	}

	var body: some View {
		NavigationStack {
			List {
					Section {
						if let connectedDevice = radioSession?.device,
						   isRadioConnected || isRadioConnecting {
							TipView(ConnectionTip(), arrowEdge: .bottom)
										.tipViewStyle(PersistentTipStyle())
								.tipBackground(colorScheme == .dark ? Color(.systemBackground) : Color(.secondarySystemBackground))
								.listRowSeparator(.hidden)
							VStack(alignment: .leading) {
								HStack {
									VStack(alignment: .center) {
										CircleText(text: safeNode?.user?.shortName?.addingVariationSelectors ?? "?", color: Color(UIColor(hex: UInt32(safeNode?.num ?? 0))), circleSize: 90)
											.padding(.trailing, 5)
										if let batteryLevel = safeNode?.batteryLevel, batteryLevel > 0 {
											BatteryCompact(batteryLevel: batteryLevel, font: .caption, iconFont: .callout, color: .accentColor)
												.padding(.trailing, 5)
										}
									}
									.padding(.trailing)
									VStack(alignment: .leading) {
										if safeNode != nil {
											HStack {
												Text((connectedDevice.num.flatMap(NodeDisplayNameStore.displayName(for:)) ?? connectedDevice.longName)?.addingVariationSelectors ?? "Unknown".localized).font(.title2)
												if connectedDevice.wasRestored {
													Circle()
														.fill(Color.gray)
														.frame(width: 8, height: 8)
												}
											}
										}
										Text("Connection Name").font(.callout)+Text(": \(connectedDevice.name.addingVariationSelectors)")
											.font(.callout).foregroundColor(Color.gray)
										HStack(alignment: .firstTextBaseline) {
											TransportIcon(transportType: connectedDevice.transportType)
											if connectedDevice.transportType == .ble {
												connectedDevice.getSignalStrength().map { SignalStrengthIndicator(signalStrength: $0, width: 5, height: 20) }
											}
											Spacer()
										}
										.padding(0)
										if safeNode != nil {
											Text("Firmware Version").font(.callout)+Text(": \(safeNode?.metadata?.firmwareVersion ?? "Unknown".localized)")
												.font(.callout).foregroundColor(Color.gray)
										}
										if let presetName {
											// The preset names are a known, short set — the longest `ModemPresets`
											// renders is "Long Range - Moderate" — so they get one line and shrink
											// to fit rather than wrapping the row in this narrow column.
											(Text("Preset").font(.callout)+Text(": \(presetName)")
												.font(.callout).foregroundColor(Color.gray))
												.lineLimit(1)
												.minimumScaleFactor(0.6)
										}
										if radioFirmwareEdition.isEvent {
											// Event branding lives here, in the Connect device box — never in the
											// top-left nav logo. When event metadata is available the edition row
											// becomes the tappable entry to the event info sheet, with the event icon.
											if let eventPresentation {
												Button {
													openEventFirmwareInfo()
												} label: {
													VStack(alignment: .leading, spacing: 6) {
														HStack(spacing: 4) {
															Text(eventPresentation.info.displayName ?? radioFirmwareEdition.name)
																.font(.headline)
															Image(systemName: "chevron.right")
																.font(.caption2)
																.foregroundColor(.gray)
														}
														EventFirmwareIcon(
															edition: eventPresentation.edition,
															iconURL: eventPresentation.info.iconURL,
															size: 88
														)
													}
												}
												.buttonStyle(.plain)
												.accessibilityLabel(
													String(
														localized: "\(eventPresentation.info.displayName ?? eventPresentation.edition.name) event information",
														comment: "VoiceOver label for the event firmware info entry in the connect box"
													)
												)
											} else {
												Text("Firmware Edition").font(.callout)
													+ Text(": \(eventFirmware?.displayName ?? radioFirmwareEdition.name)")
													.font(.callout)
													.foregroundColor(Color.gray)
											}
										}
										switch link.state {
										case .subscribed:
											Text("Subscribed").font(.callout)
												.foregroundColor(.green)
										case .retrievingDatabase(let nodeCount):
											HStack {
												Image(systemName: "square.stack.3d.down.forward")
													.symbolRenderingMode(.multicolor)
													.symbolEffect(.variableColor.reversing.cumulative, options: .repeat(20).speed(3))
													.foregroundColor(.teal)
												if let expectedNodeDBSize = radioSession?.expectedNodeDBSize {
													if UIDevice.current.userInterfaceIdiom == .phone {
														VStack(alignment: .leading, spacing: 2.0) {
															Text("Retrieving nodes").font(.callout)
																.foregroundColor(.teal)
															ProgressView(value: Double(nodeCount), total: Double(expectedNodeDBSize))
														}
													} else {
														// iPad/Mac with more space, show progress bar AFTER the label
														HStack {
															Text("Retrieving nodes").font(.callout)
																.foregroundColor(.teal)
															ProgressView(value: Double(nodeCount), total: Double(expectedNodeDBSize))
														}
													}
													
												} else {
													Text("Retrieving nodes \(nodeCount)").font(.callout)
														.foregroundColor(.teal)
												}
											}
										case .communicating:
											HStack {
												Image(systemName: "square.stack.3d.down.forward")
													.symbolRenderingMode(.multicolor)
													.symbolEffect(.variableColor.reversing.cumulative, options: .repeat(20).speed(3))
													.foregroundColor(.orange)
												Text("Communicating").font(.callout)
													.foregroundColor(.orange)
											}
											.accessibilityElement(children: .combine)
										case .retrying(let attempt):
											HStack {
												Image(systemName: "square.stack.3d.down.forward")
													.symbolRenderingMode(.multicolor)
													.symbolEffect(.variableColor.reversing.cumulative, options: .repeat(20).speed(3))
													.foregroundColor(.orange)
												Text("Retrying (attempt \(attempt))").font(.callout)
													.foregroundColor(.orange)
											}
											.accessibilityElement(children: .combine)
										default:
											EmptyView()
										}
									}
								}
							}
							.font(.caption)
							.foregroundColor(Color.gray)
							.padding([.top])
							.swipeActions {
								if link.canDisconnect {
									Button(role: .destructive) {
										disconnectWindowRadio()
									} label: {
										Label("Disconnect", systemImage: "antenna.radiowaves.left.and.right.slash")
									}
									// Tinted explicitly: a destructive role alone leaves the swipe action
									// the default gray here, and dropping the radio should read as
									// destructive before the user commits to the swipe.
									.tint(.red)
								}
							}
							.contextMenu {
								
								if let node = safeNode {
									Label("\(String(node.num))", systemImage: "number")
									if ShareContactQR.canShareContact(for: node) {
										Button {
											// Same liveness re-check as Power Off below: the node captured
											// when the menu opened can fault before the tap lands. Share
											// eligibility is re-checked too — the menu condition ran when the
											// menu was built, and a node that loses its key or turns
											// unmessagable in between would produce a QR of an empty string.
											guard let live = Connect.liveNode(node),
												  ShareContactQR.canShareContact(for: live) else { return }
											shareContactNode = live.toProto()
											showingShareContactQR = true
										} label: {
											Label("Share Contact", systemImage: "qrcode")
										}
									}
									if link.canDisconnect {
										Button(role: .destructive) {
											disconnectWindowRadio()
										} label: {
											Label("Disconnect", systemImage: "antenna.radiowaves.left.and.right.slash")
										}
										if removableRadioNum != nil {
											Button(role: .destructive) {
												askToRemoveWindowRadio(connectedDevice)
											} label: {
												Label("Remove Radio…", systemImage: "trash")
											}
										}
										Button(role: .destructive) {
											// Re-check liveness at tap time: the menu-captured `node` can fault if
											// the context is recreated between the menu appearing and this tap, and
											// reading `.num` on a faulted @Model would trap (the #2006 crash class).
											pendingShutdownNodeNum = Connect.liveNode(node)?.num
											showingShutdownConfirm = true
										} label: {
											Label("Power Off", systemImage: "power")
										}
									}
								}
							}
							// FR-013: suppress action-prompting banners when the
							// connected device is lockdown-enabled but the current
							// connection is not yet authorized. Non-lockdown
							// firmware leaves the coordinator at .none, so the
							// banner shows normally there too.
							// A radio with no region cannot talk to anyone, so the setup row shouts
							// until it has one, then stays as a quiet way back into the flow to edit its settings.
							if !lockdown.isBlockingSession, let deviceNum = accessoryManager.nodeNum(for: windowRadio) {
								Button {
									openRadioSetup(deviceNum)
								} label: {
									if isUnsetRegion {
										VStack(alignment: .leading, spacing: 2) {
											Label("Set Up Radio", systemImage: "globe.americas.fill")
												.font(.title)
											Text("Region not set")
												.font(.caption)
										}
										.foregroundColor(.red)
									} else {
										Label("Edit Radio Settings", systemImage: "slider.horizontal.3")
											.font(.callout)
									}
								}
							}
						} else {
							if isRadioConnecting {
								HStack {
									Image(systemName: "antenna.radiowaves.left.and.right")
										.resizable()
										.symbolRenderingMode(.hierarchical)
										.foregroundColor(.orange)
										.frame(width: 60, height: 60)
										.padding(.trailing)
									switch link.state {
									case .connecting, .communicating:
										Text("Connecting . .")
											.font(.title2)
											.foregroundColor(.orange)
									case .retrievingDatabase:
										Text("Retreiving nodes . .")
											.font(.callout)
											.foregroundColor(.orange)
									case .retrying(let attempt, let maxAttempts):
										Text("Connection Attempt \(attempt) of \(maxAttempts)")
											.font(.callout)
											.foregroundColor(.orange)
									default:
										EmptyView()
									}
								}
								.padding()
								.swipeActions {
									if link.canDisconnect {
										Button(role: .destructive) {
											disconnectWindowRadio()
										} label: {
											Label("Disconnect", systemImage: "antenna.radiowaves.left.and.right.slash")
										}
										.tint(.red)
									}
								}
								
							} else {
								
								// An off radio's row says why its last connect failed itself (T472).
								if let lastError = link.lastError, !offlineRowShowsError {
									Text(lastError.localizedDescription).font(.callout).foregroundColor(.red)
								}
								if let offlineWindowRadio {
									// The window's radio, off: it stays until the user picks another (W-02).
									OfflineRadioRow(radio: offlineWindowRadio, isSwitchingRadio: $isSwitchingRadio)
								} else {
									HStack {
										Image("custom.link.slash")
											.resizable()
											.symbolRenderingMode(.hierarchical)
											.foregroundColor(.red)
											.frame(width: 60, height: 60)
											.padding(.trailing)
										Text("No device connected").font(.title3)
									}
									.padding()
								}
							}
						}
					}
					.textCase(nil)

					// Feature 022: radios connected alongside the first one, and radios that can be
					// added while connected.
					if !otherConnectedRadios.isEmpty {
						Section(header: Text("Also Connected").font(.title)) {
							ForEach(otherConnectedRadios, id: \.id) { device in
								AdditionalRadioRow(device: device, isSwitchingRadio: $isSwitchingRadio)
							}
						}
						.textCase(nil)
					}
					// Any radio connected, the first one included or not (review V11 W3).
					if accessoryManager.isConnected || !accessoryManager.additionalRadios.isEmpty {
						Section(header: HStack {
							Text("Add a Radio").font(.title)
							Spacer()
							ManualConnectionMenu(isSwitchingRadio: $isSwitchingRadio)
						}) {
							if !accessoryManager.canConnectAnotherRadio {
								Text("You can connect up to \(AccessoryManager.maxConnectedRadios) radios at once. Disconnect one to add another.")
									.font(.callout)
									.foregroundStyle(.secondary)
							} else if addableDevices.isEmpty {
								Label("Looking for radios…", systemImage: "antenna.radiowaves.left.and.right")
									.font(.callout)
									.foregroundStyle(.secondary)
							}
							ForEach(addableDevices) { device in
								DeviceConnectRow(device: device, isSwitchingRadio: $isSwitchingRadio)
							}
						}
						.textCase(nil)
						// The first radio's connect stops discovery when it finishes, so start it
						// again for each radio the window shows; scanning stops when the tab goes away,
						// unless something else needs it (review V40-2).
						.task(id: accessoryManager.nodeNum(for: windowRadio)) { accessoryManager.startDiscovery() }
						.onAppear { accessoryManager.connectScreenAppeared(connectScreenID) }
						.onDisappear { accessoryManager.connectScreenDisappeared(connectScreenID) }
					}

					if let firmwareUpdateNotice, isRadioConnected {
						Section {
							FirmwareUpdateConnectNotice(
								notice: firmwareUpdateNotice,
								onUpdate: startFirmwareUpdate,
								onOpen: { openFirmwareUpdateDestination(firmwareUpdateNotice) }
							)
						}
						.textCase(nil)
					}

#if os(iOS) && !targetEnvironment(macCatalyst)
					// Widgets don't need a radio; a running Live Activity keeps the row even
					// under lockdown, so it can always be stopped.
					if liveActivities.currentMode != nil || !lockdown.isBlockingSession {
						WidgetsSection(liveActivities: liveActivities, inventory: widgetInventory) {
							showingWidgetsSheet = true
						}
					}
#endif
					
					if !(accessoryManager.isConnected || accessoryManager.isConnecting), accessoryManager.additionalRadios.isEmpty {
						Group {
							Section(header: HStack {
								Text("Available Radios").font(.title)
								Spacer()
								ManualConnectionMenu(isSwitchingRadio: $isSwitchingRadio)
							}) {
									// #2175: the system "Bluetooth is turned off" alert is intentionally suppressed
									// (#2162), so this is the only in-app signal telling a BLE user why no devices
									// are appearing here. Shown alongside — not instead of — any devices already
									// found over other transports (TCP/manual).
									if accessoryManager.isBluetoothPoweredOff {
										BluetoothPoweredOffRow()
									}
									ForEach(availableDevices) { device in
										DeviceConnectRow(device: device, isSwitchingRadio: $isSwitchingRadio)
								}
							}
						if manualConnections.connectionsList.count > 0 {
							Section(header: Text("Manual Connections").font(.title)) {
								ForEach(manualConnections.connectionsList) { device in
										DeviceConnectRow(device: device, isSwitchingRadio: $isSwitchingRadio)
#if targetEnvironment(macCatalyst)
										.contextMenu {
											Button {
												manualConnections.remove(device: device)
											} label: {
												Label("Delete", systemImage: "trash")
											}
										}
#endif
								}.onDelete { offsets in
									manualConnections.remove(atOffsets: offsets)
								}

							}
						}

						// ── Wi-Fi Provisioning (mPWRD-OS / nymea-networkmanager) ──
						// Devices broadcasting nymea-networkmanager service are picked
						// up by the passive scan started in .onAppear below.
						if !nymeaProvisioning.discoverable.isEmpty {
							Section(header: Text("Wi-Fi Setup").font(.title)) {
								ForEach(nymeaProvisioning.discoverable) { device in
								NymeaDeviceConnectRow(device: device) {
									pendingNymeaDevice = device
								}
								}
							}
						}
						}
						.textCase(nil)
					}
				}
#if targetEnvironment(macCatalyst)
				// A view under the list, even an empty one, lifts the list off the
				// bottom safe area. The tab bar inset then shows as a blank strip.
				.safeAreaInset(edge: .bottom, spacing: 0) {
					if link.canDisconnect {
						HStack {
							Spacer()
							Button(role: .destructive, action: disconnectWindowRadio) {
								Label("Disconnect", systemImage: "antenna.radiowaves.left.and.right.slash")
							}
							.buttonStyle(.bordered)
							.buttonBorderShape(.capsule)
							.controlSize(.large)
							.padding()
							Spacer()
						}
						.padding(.bottom, 10)
						.background(Color(.systemGroupedBackground))
					}
				}
#endif
			.disabled(isSwitchingRadio)
			.overlay {
				if isSwitchingRadio {
					ZStack {
						Color.black.opacity(0.2)
							.ignoresSafeArea()

						VStack(spacing: 14) {
							ProgressView()
								.controlSize(.large)
							Text("Switching Radio")
								.font(.headline)
						}
						.padding(.horizontal, 28)
						.padding(.vertical, 22)
						.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
					}
				}
			}
			.navigationTitle("Connect")
			.toolbar {
				ToolbarItem(placement: .topBarLeading) {
					MeshtasticLogo()
				}
				ToolbarItem(placement: .topBarTrailing) {
					ConnectedDevice(
						deviceConnected: isRadioConnected,
						name: radioSession?.device.shortName ?? "?",
						mqttProxyConnected: radioSession?.mqtt?.isConnected ?? false,
						mqttTopic: radioSession?.mqtt?.topics.first ?? ""
					)
				}
			}
			// Attached to the list (not the connected-device subtree, which unmounts
			// on disconnect) so the confirmation survives a connection state change between
			// the long-press and the user tapping "Shutdown Node?".
			.hostedConfirmation(
				"Are you sure?",
				isPresented: $showingShutdownConfirm,
				titleVisibility: .visible
			) {
				Button("Shutdown Node?", role: .destructive) {
					Task {
						// Resolve the target at confirm time rather than capturing it ahead of the
						// dialog: a cached @Model can fault if the context is recreated (disconnect/
						// reconnect, node switch) while the dialog is up, and reading a faulted model
						// traps. shutdownTarget gates on modelContext != nil and verifies the live
						// node still matches the identity captured when the menu was opened and is
						// the window's radio, so the shutdown can't drift to a node connected after
						// the long-press, nor go to a radio the window no longer shows.
						guard let user = Connect.shutdownTarget(
							for: node,
							expectedNum: pendingShutdownNodeNum,
							windowRadioNum: accessoryManager.nodeNum(for: windowRadio)
						) else {
							Logger.mesh.warning("Shutdown skipped: no live connected node or connection changed")
							return
						}
						do {
							try await accessoryManager.sendShutdown(fromUser: user, toUser: user)
						} catch {
							Logger.mesh.error("Shutdown Failed: \(error)")
						}
					}
				}
			}
			// Attached here for the same reason as the dialog above: the connected-device
			// row unmounts on disconnect, which would tear the sheet down with it.
			.removeRadioConfirmation($radioToRemove)
			.hostedSheet(isPresented: $showingShareContactQR) {
				if let shareContactNode {
					// This menu only ever shows on the window's own connected radio, which is
					// verified by definition.
					ShareContactQRDialog(manuallyVerified: true, node: shareContactNode)
				}
			}
			// On the list, not its row: the list redraws with every packet, and a sheet
			// attached to a row it rebuilds loses its choices mid-edit.
#if os(iOS) && !targetEnvironment(macCatalyst)
			.hostedSheet(isPresented: $showingWidgetsSheet) {
				WidgetsSheet(liveActivities: liveActivities, inventory: widgetInventory)
			}
#endif
		}
		.hostedSheet(item: $firmwareUpdatePlan) { plan in
			switch plan.file.firmwareType {
			case .otaZip:
				NRFDFUSheet(firmwareToFlash: plan.file.localUrl, bootloaderAdvice: plan.bootloaderAdvice, platformioTarget: plan.firmwareTarget)
					.environment(\.firmwareUpdateRadio, plan.radio)
					.environment(\.windowRadio, firmwareUpdateWindow)
					.trackScreen(.nordicDFUUpdate)
					// An update has to keep running and can't be backed out of mid-transfer, which a page
					// on the cinema screen can't promise; it runs in the app window.
					.hostedWindowOnly()
			case .bin:
				ESP32OTAIntroSheet(binFileURL: plan.file.localUrl)
					.environment(\.firmwareUpdateRadio, plan.radio)
					.environment(\.windowRadio, firmwareUpdateWindow)
					.trackScreen(.esp32Update)
					.hostedWindowOnly()
			case .uf2:
				// Never planned: the phone only installs DFU zips and OTA bins.
				EmptyView()
			}
		}
		.hostedSheet(isPresented: $showSecurityVersionNag) {
			SecurityVersionNag(minimumSecureVersion: accessoryManager.securityVersion, version: radioSession?.device.firmwareVersion ?? "?.?.?")
				.trackScreen(.firmwareSecurityWarning)
				.presentationDetents([.large])
				.presentationDragIndicator(.automatic)
		}
		.onChange(of: link.state) { _, state in
			if state != .subscribed {
				node = nil
				firmwareUpdateNotice = nil
			}
			refreshConnectedNodeState()
		}
		.hostedSheet(item: $pendingNymeaDevice, onDismiss: {
			updateNymeaDiscovery()
		}) { device in
			WifiProvisioningView(preselectedDevice: device)
				.trackScreen(.wifiProvisioning)
		}
		.onAppear {
			updateNymeaDiscovery()
			refreshConnectedNodeState()
		}
		.onDisappear { nymeaProvisioning.stopDiscovery() }
		// A confirmed connect link for a TCP radio.
		.onReceive(router.$pendingTCPConnection) { connection in
			guard let connection else { return }
			router.pendingTCPConnection = nil
			Task {
				connectLinkError = await connectManually(
					connection,
					transportType: .tcp,
					isSwitchingRadio: $isSwitchingRadio,
					accessoryManager: accessoryManager,
					router: router,
					windowRadio: windowRadio,
					selectWindowRadio: selectWindowRadio
				)
			}
		}
		.hostedAlert("Couldn't Connect", isPresented: Binding(get: { connectLinkError != nil }, set: { if !$0 { connectLinkError = nil } })) {
			Button("OK", role: .cancel) {}
		} message: {
			Text(connectLinkError ?? "")
		}
		.onChange(of: scenePhase) { _, _ in updateNymeaDiscovery() }
		.onChange(of: accessoryManager.isConnected) { _, _ in updateNymeaDiscovery() }
		.onChange(of: accessoryManager.isConnecting) { _, _ in updateNymeaDiscovery() }
		// The window's radio connected, dropped or, on iPhone and iPad, was switched for another.
		.onChange(of: accessoryManager.nodeNum(for: windowRadio)) { oldNum, newNum in
			windowRadioNumChanged(from: oldNum, to: newNum)
		}
		.onChange(of: downloadedFirmwareUpdatePlan?.id) { _, _ in openDownloadedFirmwareUpdate() }
	}

	/// The cached branding for the currently connected event edition, or nil when on vanilla
	/// firmware or the edition isn't cached yet. Reads from the `@Query` results, so it updates
	/// automatically as the bundled seed / background API refresh populates rows and as the
	/// connected edition changes.
	private var eventFirmware: EventFirmwareEntity? {
		EventFirmwarePresentation.resolve(
			isConnected: isRadioConnected,
			edition: radioFirmwareEdition,
			metadata: eventFirmwareEditions,
			deviceFirmwareVersion: radioSession?.device.firmwareVersion
		)?.info
	}

	/// Starts nymea passive discovery only when the Connect view is foreground-visible
	/// and the app has no primary transport in flight; otherwise stops it.
	private func updateNymeaDiscovery() {
		let canScan = scenePhase == .active
			&& !accessoryManager.isConnected
			&& !accessoryManager.isConnecting
			&& pendingNymeaDevice == nil
			&& !UserDefaults.firstLaunch
		if canScan {
			nymeaProvisioning.startDiscovery()
		} else {
			nymeaProvisioning.stopDiscovery()
		}
	}

	/// The window's radio's number changed. `node`, and the update notice and security nag worked
	/// out from it, belong to the radio the window showed before: with several radios that one
	/// stays connected, so the box, its menu and Power Off would act on it while the window shows
	/// another. They're dropped and loaded again for this radio, which happens once it's
	/// subscribed. When a number arrives that isn't the last one the window had, the Power Off
	/// confirmation and the security nag opened for the previous radio close too, and an update
	/// downloaded for it doesn't open; the nag comes back if this radio needs it. An update sheet
	/// already open stays: it keeps to its own radio (`firmwareUpdateWindow`). That covers a switch
	/// straight from one radio to another, and one through nil while the new radio connects, as
	/// the launch switch to the radio used last (T431) or the fall-back to another radio after a
	/// Disconnect from Shortcuts can be.
	///
	/// With one radio, and in a Mac radio window, the number goes to nil and back to the same one
	/// as the radio drops and reconnects, and a first connect has no number before it: nothing is
	/// closed, and the link state's change clears the node and the notice then anyway. The 2.8
	/// renumber changes it straight from the old number to the new one during a connect; that
	/// rebuilds the window's content with a new `databaseResetID`, which starts this state over.
	@MainActor
	private func windowRadioNumChanged(from oldNum: Int64?, to newNum: Int64?) {
		node = nil
		if let oldNum { lastWindowRadioNum = oldNum }
		if let newNum {
			if let last = lastWindowRadioNum, last != newNum {
				showingShutdownConfirm = false
				pendingShutdownNodeNum = nil
				showSecurityVersionNag = false
				downloadedFirmwareUpdatePlan = nil
			}
			lastWindowRadioNum = newNum
		}
		refreshConnectedNodeState()
	}

	@MainActor
	private func refreshConnectedNodeState() {
		guard let deviceNum = accessoryManager.nodeNum(for: windowRadio),
		      PreferredRadio.peripheralId.count > 0,
		      link.state == .subscribed else {
			firmwareUpdateNotice = nil
			return
		}

		var fetchNodeInfoRequest = FetchDescriptor<NodeInfoEntity>(
			predicate: #Predicate<NodeInfoEntity> { $0.num == deviceNum }
		)
		fetchNodeInfoRequest.fetchLimit = 1

		do {
			node = try context.fetch(fetchNodeInfoRequest).first
		} catch {
			node = nil
			firmwareUpdateNotice = nil
			Logger.data.error("💥 Error fetching node info: \(error.localizedDescription, privacy: .public)")
			return
		}

		refreshFirmwareUpdateNotice()
		if let firmwareVersion = radioSession?.device.firmwareVersion, firmwareVersion != "?.?.?" && !firmwareVersion.isEmpty {
			let meetsMinimumVersion = accessoryManager.isVersionSupported(forVersion: accessoryManager.minimumVersion, for: windowRadio)
			let meetsSecurityVersion = accessoryManager.isVersionSupported(forVersion: accessoryManager.securityVersion, for: windowRadio)
			showSecurityVersionNag = meetsMinimumVersion && !meetsSecurityVersion
		}
	}

	@MainActor
	private func refreshFirmwareUpdateNotice() {
		firmwareUpdateNotice = FirmwareUpdateNotifier.notice(accessoryManager: accessoryManager, window: windowRadio)
	}

	/// Downloads the newest stable build for the window's radio if needed, then opens the update
	/// screen. Falls back to the Firmware Updates page when there's no file the phone can install.
	@MainActor
	private func startFirmwareUpdate() async throws {
		guard let plan = FirmwareUpdateNotifier.updatePlan(accessoryManager: accessoryManager, window: windowRadio) else {
			if let firmwareUpdateNotice {
				openFirmwareUpdateDestination(firmwareUpdateNotice)
			}
			return
		}
		if plan.file.status != .downloaded {
			try await plan.file.download()
		}
		// This copy of the view still has the window's radio from the tap, so the view as it is now
		// decides whether the update opens.
		downloadedFirmwareUpdatePlan = plan
	}

	/// Opens the update just downloaded. The download can outlast the connection, and on iPhone and
	/// iPad the window can show another radio by now: if the radio it was for is gone or isn't the
	/// window's any more, it's dropped, so one radio's firmware never goes to another.
	@MainActor
	private func openDownloadedFirmwareUpdate() {
		guard let plan = downloadedFirmwareUpdatePlan else { return }
		downloadedFirmwareUpdatePlan = nil
		guard Self.opensDownloadedFirmwareUpdate(
			forRadio: plan.nodeNum,
			windowRadioNum: accessoryManager.nodeNum(for: windowRadio),
			windowRadioConnected: isRadioConnected
		), let updateWindow = Self.firmwareUpdateWindow(forRadio: plan.nodeNum, onDevice: radioSession?.device.id) else { return }
		firmwareUpdateWindow = updateWindow
		firmwareUpdatePlan = plan
	}

	/// Whether an update downloaded for radio `radioNum` opens: only while the window shows that
	/// radio, connected. `main` checks the connected radio the same way.
	static func opensDownloadedFirmwareUpdate(forRadio radioNum: Int64, windowRadioNum: Int64?, windowRadioConnected: Bool) -> Bool {
		windowRadioConnected && windowRadioNum == radioNum
	}

	/// The window radio for the update sheet of radio `radioNum`, connected on device `deviceId`:
	/// that radio by its number, in every window. `.firstRadio` would follow whichever radio is
	/// first, which can be another once this one drops. The sheet keeps to it while it's released
	/// for the update and when the window shows another radio; with one radio it reads as
	/// `.firstRadio` does. Nil without a device, as a nil device id means the first radio.
	static func firmwareUpdateWindow(forRadio radioNum: Int64, onDevice deviceId: UUID?) -> RadioWindow? {
		deviceId.map { RadioWindow(deviceId: $0, nodeNum: radioNum) }
	}

	@MainActor
	private func openFirmwareUpdateDestination(_ notice: FirmwareUpdateNotice) {
		guard let url = notice.actionURL else { return }
		if url.scheme == "meshtastic" {
			router.route(url: url)
		} else {
			openURL(url)
		}
	}
	func didDismissSheet() {
		// bleManager.disconnectPeripheral(reconnect: false)
		Task {
			try await accessoryManager.disconnect()
		}
	}
}

/// Inline "Bluetooth is off" row shown in Available Radios when `AccessoryManager
/// .isBluetoothPoweredOff` is true — i.e. the BLE transport's status has settled on
/// `.error(BLETransport.poweredOffStatusMessage)` (see #2161/#2163). The system "Bluetooth is
/// turned off" alert is intentionally suppressed (#2162), so this row is the only in-app
/// signal telling a BLE user why no devices are appearing. Tapping it opens Settings (#2175).
/// Not `private`: `SwiftUIViewSnapshotTests` renders it standalone for `docs/user/bluetooth.md`.
struct BluetoothPoweredOffRow: View {
	@Environment(\.openURL) private var openURL

	var body: some View {
		Button {
			if let url = URL(string: UIApplication.openSettingsURLString) {
				openURL(url)
			}
		} label: {
			HStack(alignment: .top, spacing: 10) {
				Image(systemName: "exclamationmark.triangle.fill")
					.foregroundColor(.orange)
					.accessibilityHidden(true)
				VStack(alignment: .leading, spacing: 2) {
					Text("Bluetooth is off")
						.font(.callout.weight(.semibold))
						.foregroundColor(.primary)
					Text("Turn on Bluetooth in Settings to see nearby radios.")
						.font(.caption)
						.foregroundColor(.secondary)
						.multilineTextAlignment(.leading)
						// Without this, the subtitle competes for space with the icon + Spacer inside
						// the HStack and can get compressed/truncated at larger Dynamic Type sizes
						// instead of wrapping and growing the row — matches FirmwareUpdateConnectNotice.
						.fixedSize(horizontal: false, vertical: true)
				}
				Spacer()
				Image(systemName: "chevron.right")
					.font(.caption)
					.foregroundColor(.secondary)
					.accessibilityHidden(true)
			}
			.padding(.vertical, 6)
		}
		.buttonStyle(.plain)
		.accessibilityElement(children: .combine)
		.accessibilityHint("Opens Settings")
	}
}

struct TransportIcon: View {
	var transportType: TransportType
	@EnvironmentObject var accessoryManager: AccessoryManager
	
	var body: some View {
		let transport = accessoryManager.transportForType(transportType)
		return HStack(spacing: 3.0) {
			if let icon = transport?.type.icon {
				icon
					.font(.title2)
					.foregroundColor(transport?.type == .ble ? Color.accentColor : Color.primary)
			} else {
				Image(systemName: "questionmark")
					.font(.title2)
			}
			Text(transport?.type.rawValue ?? "Unknown".localized)
				.font(.title3)
		}
	}
}

private struct FirmwareUpdateConnectNotice: View {
	let notice: FirmwareUpdateNotice
	/// Downloads the firmware and opens the update screen.
	let onUpdate: () async throws -> Void
	/// Opens Firmware Updates, or the Flasher for radios the phone can't update.
	let onOpen: () -> Void

	@State private var isDownloading = false
	@State private var downloadFailed = false

	var body: some View {
		switch notice.installMethod {
		case .appOTA:
			updateRow
		case .flasher:
			Button(action: onOpen) {
				HStack(alignment: .top, spacing: 12) {
					icon
					text
					Spacer(minLength: 8)
					Image(systemName: "chevron.right")
						.font(.footnote)
						.foregroundColor(.secondary)
						.padding(.top, 4)
						.accessibilityHidden(true)
				}
				.padding(.vertical, 6)
			}
			.buttonStyle(.plain)
			.accessibilityElement(children: .combine)
			.accessibilityHint(notice.accessibilityHint)
		}
	}

	private var updateRow: some View {
		HStack(alignment: .top, spacing: 12) {
			icon
			VStack(alignment: .leading, spacing: 10) {
				text
					.accessibilityElement(children: .combine)
				if downloadFailed {
					Text("Couldn't download the firmware. Check your internet connection and try again.")
						.font(.footnote)
						.foregroundColor(.red)
						.fixedSize(horizontal: false, vertical: true)
				}
				HStack(spacing: 10) {
					Button {
						Task { await update() }
					} label: {
						if isDownloading {
							HStack(spacing: 6) {
								ProgressView()
									.controlSize(.small)
								Text("Downloading")
							}
						} else {
							Text("Update")
						}
					}
					.buttonStyle(.borderedProminent)
					.tint(.accentFill)
					.disabled(isDownloading)
					Button(action: onOpen) {
						Text("Other Versions")
					}
					.buttonStyle(.bordered)
					.accessibilityHint(notice.accessibilityHint)
				}
				.controlSize(.small)
				// Rounded rectangles, not capsules. Bordered styles also keep each tap to its
				// own button; plain buttons in one list row would all fire together.
				.buttonBorderShape(.roundedRectangle(radius: 8))
			}
			Spacer(minLength: 0)
		}
		.padding(.vertical, 6)
	}

	private var icon: some View {
		Image(systemName: FirmwareUpdateNotice.symbolName)
			.font(.title3)
			.foregroundColor(.accentColor)
			.padding(.top, 2)
			.accessibilityHidden(true)
	}

	private var text: some View {
		VStack(alignment: .leading, spacing: 2) {
			Text("Firmware update available")
				.font(.callout)
				.fontWeight(.semibold)
				.foregroundColor(.primary)
			Text(notice.connectMessage)
				.font(.footnote)
				.foregroundColor(.secondary)
				.fixedSize(horizontal: false, vertical: true)
		}
	}

	private func update() async {
		isDownloading = true
		downloadFailed = false
		defer { isDownloading = false }
		do {
			try await onUpdate()
		} catch is CancellationError {
		} catch {
			downloadFailed = true
		}
	}
}

struct ManualConnectionMenu: View {

	@EnvironmentObject var accessoryManager: AccessoryManager
	@EnvironmentObject private var router: Router
	@Environment(\.modelContext) private var context
	@Binding var isSwitchingRadio: Bool

	private struct IterableTransport: Identifiable {
		let id: UUID
		let icon: Image
		let title: String
		let transport: any Transport
	}
	
	private var transports: [IterableTransport]
	
	init(isSwitchingRadio: Binding<Bool>) {
		self._isSwitchingRadio = isSwitchingRadio
		self.transports = AccessoryManager.shared.transports.filter { $0.supportsManualConnection }.map { transport in
			IterableTransport(id: UUID(), icon: transport.type.icon, title: transport.type.rawValue, transport: transport)
		}
	}
	
	@State private var selectedTransport: IterableTransport?
	@State private var showAlert: Bool = false
	@State private var connectionString = ""
	/// Why connecting the entered radio failed, as the other rows under Add a Radio show.
	@State private var connectError: String?
	@Environment(\.selectWindowRadio) private var selectWindowRadio
	@Environment(\.windowRadio) private var windowRadio

	/// Entered by hand: connected as picking a radio from the list does (`connectPickedRadio`):
	/// the first radio, through a switch when another is the preferred one, or added alongside the
	/// others (W-12). Either way a window showing a radio that's off shows it (review V27-7).
	private func connectEntered(_ device: Device) {
		guard !accessoryManager.isRadioConnected(device.id) else { return }
		guard accessoryManager.connectedRadioCount == 0 || accessoryManager.canConnectAnotherRadio else {
			connectError = String.localizedStringWithFormat("You can connect up to %lld radios at once. Disconnect one to add another.".localized, AccessoryManager.maxConnectedRadios)
			return
		}
		Task {
			do {
				try await accessoryManager.connectPickedRadio(device, isSwitchingRadio: $isSwitchingRadio, router: router, windowRadio: windowRadio, selectWindowRadio: selectWindowRadio)
			} catch {
				connectError = error.localizedDescription
			}
		}
	}

	var body: some View {
		menu
			.hostedAlert("Couldn't Connect", isPresented: Binding(get: { connectError != nil }, set: { if !$0 { connectError = nil } })) {
				Button("OK", role: .cancel) {}
			} message: {
				Text(connectError ?? "")
			}
	}

	private var menu: some View {
		Menu {
			ForEach(transports) { transport in
				Button {
					self.selectedTransport = transport
					self.showAlert = true
				} label: {
					Label(title: { Text(transport.title)}, icon: { transport.icon })
				}
			}
		} label: {
			Label("Manual", systemImage: "plus")
		}.hostedFormAlert("Manual connection string", isPresented: $showAlert, presenting: selectedTransport) { selectedTransport in
			// This continues to be quick and dirty. A better system is needed.
			TextField("Enter hostname[:port]", text: $connectionString)
				.keyboardType(.URL)
				.autocapitalization(.none)
				.disableAutocorrection(true)
				.onChange(of: connectionString) { _, newValue in
					// Filter to only allow valid characters for hostname/IP:port
					let allowedCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:")
					let filtered = String(newValue.unicodeScalars.filter { allowedCharacters.contains($0) })
					if filtered != newValue {
						connectionString = filtered
					}
				}
			
			Button("OK", action: {
				if !connectionString.isEmpty, let device = selectedTransport.transport.device(forManualConnection: connectionString) {
					connectEntered(device)
				}
			})
		}
	}
}

struct DeviceConnectRow: View {
	@Environment(\.modelContext) private var context
	@EnvironmentObject var accessoryManager: AccessoryManager
	@EnvironmentObject private var router: Router
	let device: Device
	@Binding var isSwitchingRadio: Bool
	@State private var connectError: String?
	@Environment(\.selectWindowRadio) private var selectWindowRadio
	@Environment(\.windowRadio) private var windowRadio

	/// With a radio already connected, this one is added alongside it (W-12).
	private func handleTap() {
		guard !accessoryManager.isRadioConnected(device.id), !isAtRadioLimit else { return }
		Task {
			do {
				try await accessoryManager.connectPickedRadio(device, isSwitchingRadio: $isSwitchingRadio, router: router, windowRadio: windowRadio, selectWindowRadio: selectWindowRadio)
			} catch {
				connectError = error.localizedDescription
			}
		}
	}

	/// At the radio limit, the radios to add are disabled; the section says why.
	private var isAtRadioLimit: Bool {
		accessoryManager.connectedRadioCount > 0 && !accessoryManager.canConnectAnotherRadio
	}

	var body: some View {
		HStack {
			if PreferredRadio.peripheralId == device.id.uuidString {
				Image(systemName: "star.fill")
					.imageScale(.large).foregroundColor(.yellow)
					.padding(.trailing)
			} else {
				Image(systemName: "circle.fill")
					.imageScale(.large).foregroundColor(.gray)
					.padding(.trailing)
			}
			VStack(alignment: .leading) {
				Button(action: handleTap) {
					Text(device.name).font(.callout)
				}
				.disabled(isAtRadioLimit)
				.hostedAlert("Couldn't Connect", isPresented: Binding(get: { connectError != nil }, set: { if !$0 { connectError = nil } })) {
					Button("OK", role: .cancel) {}
				} message: {
					Text(connectError ?? "")
				}
				// Show transport type
#if !targetEnvironment(macCatalyst)
				HStack(alignment: .center) {
					TransportIcon(transportType: device.transportType)
					if device.isManualConnection && (device.longName != nil || device.shortName != nil) {
						VStack(alignment: .leading) {
							Text("Last seen device:")
							Text("\(String(describing: device))")
						}
					}
				}.padding(.top, 3.0)
#else
				// Different alignment for Mac
				HStack(alignment: .firstTextBaseline) {
					TransportIcon(transportType: device.transportType)
					if device.isManualConnection && (device.longName != nil || device.shortName != nil) {
						Text("Last seen device: \(String(describing: device))")
					}
				}
#endif
			}
			Spacer()
			VStack {
				device.getSignalStrength().map {
					SignalStrengthIndicator(signalStrength: $0)
				}
			}
		}.padding([.bottom, .top])
	}
}

/// Connects to a radio named by a connect link (#2969) as picking it from the list does
/// (`connectPickedRadio`, feature 022): the first radio, through a switch when another is the
/// preferred one, or added alongside the connected radios and shown in `windowRadio`'s window.
/// Returns why it couldn't connect, or nil.
@MainActor
// swiftlint:disable:next function_parameter_count
func connectManually(
	_ connectionString: String,
	transportType: TransportType,
	isSwitchingRadio: Binding<Bool>,
	accessoryManager: AccessoryManager,
	router: Router,
	windowRadio: RadioWindow,
	selectWindowRadio: SelectWindowRadioAction
) async -> String? {
	guard let transport = accessoryManager.transportForType(transportType),
		  let device = transport.device(forManualConnection: connectionString) else {
		Logger.transport.error("🔗 Can't make a \(transportType.rawValue, privacy: .public) connection from \(connectionString, privacy: .private)")
		return nil
	}
	guard !accessoryManager.isRadioConnected(device.id) else { return nil }
	guard accessoryManager.connectedRadioCount == 0 || accessoryManager.canConnectAnotherRadio else {
		return String.localizedStringWithFormat("You can connect up to %lld radios at once. Disconnect one to add another.".localized, AccessoryManager.maxConnectedRadios)
	}
	do {
		try await accessoryManager.connectPickedRadio(device, isSwitchingRadio: isSwitchingRadio, router: router, windowRadio: windowRadio, selectWindowRadio: selectWindowRadio)
		return nil
	} catch {
		return error.localizedDescription
	}
}

@MainActor
func performRadioSwitch(_ device: Device, isSwitchingRadio: Binding<Bool>, accessoryManager: AccessoryManager, router: Router, connectTimeout: Duration? = nil, startedBy start: ConnectStart = .user(radio: nil)) async {
	isSwitchingRadio.wrappedValue = true

	await switchToDevice(
		device,
		accessoryManager: accessoryManager,
		appState: accessoryManager.appState,
		router: router,
		connectTimeout: connectTimeout,
		startedBy: start,
		onRestoreComplete: {
			isSwitchingRadio.wrappedValue = false
		}
	)
}

extension AccessoryManager {
	/// Connects `device`, picked by the user from the radios found or as one of theirs that's off
	/// (W-02). With no radio connected it becomes the first radio, through a switch when another
	/// radio is the preferred one. Otherwise it's added alongside the connected radios (W-12) and
	/// shown (`selectWindowRadio`). With several radios, one connecting as the first radio is
	/// joined the same way, not switched away from: the switch would cancel that radio's connect as
	/// if the user had disconnected it (T472). A window showing another radio that's off shows
	/// `device` once it's connected. Throws when a radio added alongside can't connect.
	///
	/// The user's Connect undoes their Disconnect: the radio, `radioNum` or the one known on
	/// `device`, comes back on its own again from now on, also at later launches, whether this
	/// connect works or not (T472). `connectTimeout` bounds a connect to a radio discovery doesn't
	/// list, reached by its Bluetooth peripheral id, which CoreBluetooth would otherwise wait for
	/// indefinitely with the scan paused. `radioNum` is the radio whose row's Connect this is: on a
	/// serial port or manual TCP address another radio that answers isn't connected (T474).
	func connectPickedRadio(
		_ device: Device,
		radioNum: Int64? = nil,
		connectTimeout: Duration? = nil,
		isSwitchingRadio: Binding<Bool>,
		router: Router,
		windowRadio: RadioWindow,
		selectWindowRadio: SelectWindowRadioAction
	) async throws {
		guard !isRadioConnected(device.id) else { return }
		// On a serial port or manual TCP address another radio may be on now (W-03): only the
		// radio the caller names.
		if let radio = radioNum ?? (RadioDeviceIds.isByAddress(device) ? nil : device.num ?? knownNodeNums[device.id]) {
			await setRadioRemembered(radio, true)
		}
		let start = ConnectStart.user(radio: radioNum)
		guard connectedRadioCount > 0 || (reconnectsEveryRadio && hasRadioToJoin) else {
			if PreferredRadio.peripheralId.count > 0 && device.id.uuidString != PreferredRadio.peripheralId {
				await performRadioSwitch(device, isSwitchingRadio: isSwitchingRadio, accessoryManager: self, router: router, connectTimeout: connectTimeout, startedBy: start)
			} else {
				try? await connect(to: device, connectTimeout: connectTimeout, startedBy: start)
			}
			if let shown = windowRadio.deviceId, shown != device.id, isRadioConnected(device.id) {
				selectWindowRadio(device.id)
			}
			return
		}
		guard canConnectAnotherRadio else { return }
		try await addRadio(device, connectTimeout: connectTimeout, startedBy: start)
		if activeConnection?.device.id == device.id {
			// The radio it was to join failed before its turn, and it took the first place
			// (`addRadio`): shown as a first radio picked is.
			if let shown = windowRadio.deviceId, shown != device.id {
				selectWindowRadio(device.id)
			}
		} else if radioConnectErrors[device.id] == nil {
			selectWindowRadio(device.id)
		}
	}
}

// The caller resolves `currentNodeNum` BEFORE starting its switch flow. Re-deriving it
// here broke after the switch began writing the target's num into preferredPeripheralNum
// up front and disconnect nils activeDeviceNum — the "current" node resolved to the
// target and the backup was silently skipped on every switch, losing everything written
// since the previous backup.
/// Returns false when the current radio's data needed a backup and it failed. Callers clear the
/// store next, so they stop instead: the clear would delete that radio's messages for good.
@MainActor
@discardableResult
func backupCurrentDatabase(forTargetNode targetNodeNum: Int64?, currentNodeNum: Int64?, accessoryManager: AccessoryManager) async -> Bool {
	let currentNodeName = currentNodeNum.flatMap { num in
		accessoryManager.devices.first(where: { $0.num == num })?.longName
	}

	await MeshPackets.shared.flushDebouncedSaves()
	try? accessoryManager.context.save()

	if let currentNodeNum, currentNodeNum != targetNodeNum {
		Logger.backup.info("💾 Creating backup for current node \(currentNodeNum) before restore")
		let backupResult = await NodeBackupManager.shared.createBackup(
			forNode: currentNodeNum,
			deviceId: accessoryManager.connectedDeviceId,
			nodeName: currentNodeName
		)
		switch backupResult {
		case .success(let entry):
			Logger.backup.info("💾 Backup created: \(entry.fileSize) bytes for node \(currentNodeNum)")
		case .skipped(let reason):
			Logger.backup.error("💾 Backup failed: \(reason, privacy: .public)")
			return false
		case .noBackupFound:
			break
		}
	} else if currentNodeNum == targetNodeNum {
		Logger.backup.info("💾 Skipping current backup because target backup is for the active node")
	} else {
		Logger.backup.warning("💾 No current node num — skipping backup")
	}
	return true
}

/// The current radio's data could not be backed up, so nothing was cleared.
struct RadioSwitchBackupError: LocalizedError {
	var errorDescription: String? {
		String(localized: "This radio's messages and nodes could not be backed up, so nothing was deleted.")
	}
}

/// With `holdingHandshakeGate`, takes the handshake gate before the store work and returns still
/// holding it (a throw comes before that, without it), so the caller's work on the restored store
/// comes before any radio's handshake. The caller releases it (T462).
@MainActor
func backupCurrentAndRestoreDatabase(
	forNode targetNodeNum: Int64?,
	currentNodeNum: Int64?,
	accessoryManager: AccessoryManager,
	appState: AppState,
	router: Router,
	selectedTab: NavigationState.Tab,
	disconnectCurrentDevice: Bool = false,
	holdingHandshakeGate: Bool = false
) async throws -> NodeBackupResult {
	guard await backupCurrentDatabase(forTargetNode: targetNodeNum, currentNodeNum: currentNodeNum, accessoryManager: accessoryManager) else {
		throw RadioSwitchBackupError()
	}

	// A restore replaces the whole shared store, so no other radio may keep writing to it
	// (feature 022). The user reconnects them afterwards.
	await accessoryManager.disconnectAllAdditionalRadios()

	if disconnectCurrentDevice, accessoryManager.allowDisconnect {
		Logger.backup.info("💾 Disconnecting current device before restore")
		try? await accessoryManager.disconnect()
	}

	// Every window drops the detail views that are about to point at a destroyed
	// store. Only the window that started the switch changes tab.
	appState.windows.popAllStacks()
	router.popAllStacks()
	router.selectedTab = selectedTab

	// Unmount every @Query holder (the gate replaces the tree AND the query-owning wrappers —
	// see ContentView.gatedContent / EventFirmwareTintScope) before touching the store. Stale
	// subscriptions process store-change notifications from ANY SwiftData save in the process
	// (TipKit's internal store saves on background queues) against the swapped-out container —
	// the switch-nodes SIGTRAP, Datadog 324bff02-6b22-11f1.
	//
	// Sequencing is load-bearing, learned from on-device crash reports:
	// 1. Settle FIRST with the tree intact, so the confirmation dialog's dismissal animation
	//    finishes — flipping mid-dismissal produced dead-view SIGTRAPs in UIKit/CA commits.
	// 2. Flip WITHOUT animation: animated List removal goes through UICollectionView batch
	//    updates, which assert ("attempt to delete item…") when the data churns mid-flight;
	//    non-animated replacement reloads instead.
	// 3. Settle again so the unmount commits before the store work begins.
	try? await Task.sleep(for: .milliseconds(350))
	var gateTransaction = Transaction()
	gateTransaction.disablesAnimations = true
	withTransaction(gateTransaction) { appState.isDatabaseResetting = true }
	defer {
		var dropTransaction = Transaction()
		dropTransaction.disablesAnimations = true
		withTransaction(dropTransaction) { appState.isDatabaseResetting = false }
	}
	await Task.yield()
	try? await Task.sleep(for: .milliseconds(300))

	// Held through the clear and the restore and handed to the caller, so no radio's handshake
	// writes into the store meanwhile, nor before the caller's checks once the reset gate drops
	// (T462). Every radio was disconnected above, so this waits only for work holding it now: a
	// connect being cancelled, or the launch's backup merge.
	if holdingHandshakeGate {
		await accessoryManager.handshakeGate.acquire()
	}

	await MeshPackets.shared.flushDebouncedSaves()

	// The clear is unconditional and IN PLACE, on the one process-lifetime container — a
	// switch must NEVER dump the new radio's nodes on top of the old radio's (nodes have no
	// owner column; the store is global). Deliberately NO repointToFreshContainer here:
	// replacing the container mints an immortal stale observer bridge — SwiftUI's
	// _SwiftData_SwiftUI bridges unregister from NotificationCenter only on dealloc and stay
	// retained after any amount of unmounting, so the next save's synchronous callout traps
	// in SwiftData (caught live in lldb: restore saves, and post-swap dump saves, on any
	// thread, gate up or down — every container-replacement variant died there). Keeping the
	// container's identity means every observer processes every save against the store it
	// actually belongs to. The mounted-view hazard that container recreation was introduced
	// for (#1922's "destroyed by ModelContext.reset") is covered by the reset gate above —
	// nothing is mounted during the clear — plus the databaseResetID remount below.
	let cleared = await MeshPackets.shared.clearDatabase(includeRoutes: false)
	if !cleared {
		// The per-model clear aborted part-way (e.g. a relationship constraint failed a batch
		// delete). A half-cleared store MUST NOT receive the next radio's dump, so escalate:
		// destroy the store files and reopen a guaranteed-empty container. This rare path
		// does replace the container (accepting the stale-bridge risk) because proceeding on
		// a half-cleared store is how one radio's nodes bleed into another's session.
		Logger.backup.error("💾 clearDatabase failed — escalating to store destruction before the switch")
		PersistenceController.shared.destroyStoreAndRecreateContainer()
		// destroy… already recreated the container; rebind rather than repoint so the
		// escalation recreates exactly once (every recreation mints a potential stale
		// observer bridge).
		accessoryManager.rebindToCurrentContainer()
	}

	// The restore imports the backup's object graph into the SAME live container. With no
	// resolvable target node (first connect to a never-seen radio) there is no backup, and
	// the radio populates the now-empty store fresh.
	let restoreResult: NodeBackupResult
	if let targetNodeNum {
		restoreResult = await NodeBackupManager.shared.restoreFromBackup(
			forNode: targetNodeNum,
			into: PersistenceController.shared.container
		)
	} else {
		restoreResult = .noBackupFound
	}

	// The clear ran on the MeshPackets context and the restore imported through a separate
	// liveContext, neither of which the UI's main context observes — and a batch delete sends
	// no change notification, so the existing @Query views keep their previously-fetched
	// results (the previous node's nodes/pins linger; e.g. switching back to a local node
	// still shows the other node's map pins). Bumping databaseResetID re-identifies the root
	// view, forcing every @Query to re-execute its fetch and return only the restored data.
	appState.databaseResetID = UUID()
	// The caller forgets the radios the restored store doesn't have, once the gate has dropped
	// (`forgetRadiosNotInStore`, review V28-2): while it's up the Mac's radio windows are
	// unmounted, and wouldn't hear that they close.

	return restoreResult
}

// MARK: - Disconnect Helper

/// Disconnect on the radio the app connected first (feature 022): it disconnects as a single
/// radio does, and isn't remembered, so it doesn't come back on its own until the user connects
/// it, also at later launches, with one radio as with several (W-02, T472). The other radios stay
/// as they are; nothing takes its place (D-19). With another radio connected, that one becomes the
/// preferred radio (review V12 Y3); with one radio it stays the preferred one.
@MainActor
func disconnectFirstRadio(accessoryManager: AccessoryManager) async throws {
	// By its known number when its connect doesn't have it yet (review V17 U2), taken before the
	// link goes.
	let deviceId = accessoryManager.activeConnection?.device.id
		?? accessoryManager.connectAttempts.values.first(where: \.isFirst)?.device.id
	let previousNum = accessoryManager.activeConnection?.nodeNum ?? deviceId.flatMap { accessoryManager.knownNodeNums[$0] }
	var disconnectError: Error?
	do {
		try await accessoryManager.disconnect()
	} catch {
		disconnectError = error
	}
	// Recorded after `disconnect()` has stopped its connect, so a connect ending meanwhile doesn't
	// remember the radio again after it (`recordConnected`, T472).
	if let previousNum {
		await accessoryManager.setRadioRemembered(previousNum, false)
	}
	if let other = accessoryManager.connectedRadioAfterFirst {
		PreferredRadio.set(other)
	}
	if let disconnectError {
		throw disconnectError
	}
}

// MARK: - Node Switch Helper

/// Makes `device` the first radio (feature 022, T066).
///
/// The store is shared by every radio, so a switch no longer backs up, clears and restores
/// it: the first radio disconnects and `device` connects in its place. The same radio reached
/// another way, by its IP address instead of its hostname say, keeps its messages and nodes, as
/// on `main` (#3139), and its window (W-03). Additional radios stay connected. If `device` is
/// one of them, it is disconnected first and reconnects as the first radio, and the previous
/// first radio comes back as an additional one. A radio away stays remembered: a pick or a switch
/// never turns a radio's reconnect off, only the user's Disconnect does (T472). `start` is the
/// user's, for the radio whose row's Connect this is, if it is (T474).
@MainActor
func switchToDevice(
	_ device: Device,
	accessoryManager: AccessoryManager,
	appState: AppState,
	keepPreviousRadio: Bool = true,
	router: Router,
	connectTimeout: Duration? = nil,
	startedBy start: ConnectStart = .user(radio: nil),
	onRestoreComplete: (@MainActor () -> Void)? = nil
) async {
	Logger.transport.info("🔀 Switching the first radio from \(accessoryManager.activeConnection?.device.name ?? "none", privacy: .public) to \(device.name, privacy: .public)")

	let isAlongside = accessoryManager.additionalRadios[device.id] != nil || accessoryManager.additionalRadioReconnects[device.id] != nil

	// The user's explicit choice is the new preferred radio, recorded up front so an
	// error-path auto-reconnect retries this radio rather than the previous one. Not a serial port
	// or manual TCP address for a radio's row: another radio may answer there, which isn't connected
	// and leaves the preferred radio as it was. The connect records it once its radio has answered,
	// at Step 5, after the MyInfo that would refuse it (T474).
	if case .user(radio: _?) = start, RadioDeviceIds.isByAddress(device) {
		Logger.transport.info("🔀 \(device.name, privacy: .public) becomes the preferred radio once its radio answers there")
	} else {
		PreferredRadio.peripheralId = device.id.uuidString
		PreferredRadio.nodeNum = device.num ?? 0
	}

	// Keeps the disconnect's teardown from re-arming discovery and auto-connect mid-switch.
	accessoryManager.isSwitchingDevices = true
	defer {
		accessoryManager.isSwitchingDevices = false
		if !accessoryManager.isConnected {
			accessoryManager.startDiscovery()
		}
	}

	// Making a radio connected alongside the first: the previous first radio stays in the set.
	// Remembering it lets the connect below bring it back as an additional radio
	// (`reconnectRememberedRadios`). A plain switch replaces a connected first radio instead.
	if keepPreviousRadio, isAlongside, let previousNum = accessoryManager.activeConnection?.nodeNum, previousNum != device.num {
		Logger.transport.notice("🔀 \(previousNum.toHex(), privacy: .public) stays remembered, to come back alongside \(device.name, privacy: .public)")
		await accessoryManager.setRadioRemembered(previousNum, true)
	}
	if isAlongside {
		let pickedNum = accessoryManager.radioNumsNow[device.id] ?? device.num
		await accessoryManager.disconnectAdditionalRadio(device.id, byUser: true)
		// Disconnected only to connect again as the first radio: the user picked it, so it stays
		// remembered, also if that connect fails (T472).
		if let pickedNum {
			await accessoryManager.setRadioRemembered(pickedNum, true)
		}
	}
	if accessoryManager.allowDisconnect {
		try? await accessoryManager.disconnect()
	}
	// Settings screens describe the first radio; leave them before it changes.
	router.popToRoot(tab: .settings)
	onRestoreComplete?()

	do {
		try await accessoryManager.connect(to: device, refreshDeviceHardwareFromAPI: true, connectTimeout: connectTimeout, startedBy: start)
		Logger.transport.info("🔀 Connected to the new first radio")
	} catch {
		Logger.transport.error("🔀 Failed to connect to the new first radio: \(error.localizedDescription, privacy: .public)")
	}
}

// MARK: - Nymea (mPWRD-OS) discovery row

/// A row representing a discovered nymea-networkmanager device that needs Wi-Fi
/// provisioning. Tapping it begins the provisioning workflow targeted at the device.
struct NymeaDeviceConnectRow: View {
	let device: NymeaDiscoveredDevice
	let onSelect: () -> Void

	var body: some View {
		HStack {
			Image(systemName: "circle.fill")
				.foregroundColor(.gray)
			VStack(alignment: .leading) {
				Text(device.name).font(.callout)
				HStack(alignment: .center) {
					Image(systemName: "wifi.router")
						.foregroundColor(.accentColor)
					Text("Wi-Fi Setup")
						.font(.caption)
						.foregroundColor(.secondary)
				}.padding(.top, 3.0)
			}
			Spacer()
			SignalStrengthIndicator(signalStrength: rssiToSignalStrength(device.rssi))
		}
		.padding([.bottom, .top])
		.contentShape(Rectangle())
		.onTapGesture { onSelect() }
		.accessibilityElement(children: .combine)
		.accessibilityLabel(device.name)
		.accessibilityValue("\(String(localized: "Wi-Fi Setup")), \(signalStrengthAccessibilityDescription)")
		.accessibilityAddTraits(.isButton)
		.accessibilityAction {
			onSelect()
		}
	}

	private func rssiToSignalStrength(_ rssi: Int) -> BLESignalStrength {
		switch rssi {
		case ..<(-80): return .weak
		case -80 ..< -65: return .normal
		default: return .strong
		}
	}

	/// Mirrors `SignalStrengthIndicator.accessibilityDescription`. Combining this row into a
	/// single accessibility element (for the tap-gesture trait fix) replaces, rather than
	/// appends to, the indicator's own `.accessibilityValue` — so its "Signal strength
	/// weak/normal/strong" announcement has to be folded in here or VoiceOver users lose it.
	private var signalStrengthAccessibilityDescription: String {
		switch rssiToSignalStrength(device.rssi) {
		case .weak: return String(localized: "Signal strength weak")
		case .normal: return String(localized: "Signal strength normal")
		case .strong: return String(localized: "Signal strength strong")
		}
	}
}
