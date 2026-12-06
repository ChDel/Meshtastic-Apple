//
//  RadioWindowViews.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import SwiftUI

// MARK: - One window per radio on the Mac (feature 022, D-19, T310–T313)

/// Which radios' windows to open. A radio's window opens once when it connects; closing it only
/// hides it (W-01), so it isn't opened again while the radio stays connected. Disconnecting the
/// radio (W-02) keeps its window, showing it off, and forgets it here, so a window closed since
/// opens again the next time it connects. Removing it forgets it too.
///
/// Windows are their radios' (`RadioWindow`): a radio that connects on another device (over BLE
/// after serial, say) has the window it has already, which comes to the front, not a second one;
/// another radio plugged into its old port gets a window of its own (W-03). Radios are matched by
/// node number (`nodeNums`, `AccessoryManager.radioNumsNow`).
@MainActor
final class RadioWindowTracker: ObservableObject {
	/// A radio connected on one device, by its node number once known.
	struct Connection: Hashable {
		let deviceId: UUID
		let radio: Int64?
	}

	/// The connections whose window has been opened, or brought to the front.
	private(set) var opened: Set<Connection> = []
	/// Radios the user disconnected that were still connected when told (review V28-1): forgotten
	/// once they've gone, so a change of another radio meanwhile doesn't open their window again.
	private var leaving: Set<Connection> = []

	nonisolated init() {}

	private func connections(_ connected: Set<UUID>, nodeNums: [UUID: Int64]) -> Set<Connection> {
		Set(connected.map { Connection(deviceId: $0, radio: nodeNums[$0]) })
	}

	/// The windows to open now, or bring to the front, for the radios among `connected` that
	/// connected since last asked, and marks them opened: each radio's own window
	/// (`window(for:radio:)`), which can be one opened for another device it's known by.
	func toOpen(connected: Set<UUID>, nodeNums: [UUID: Int64] = [:]) -> [RadioWindow] {
		let now = connections(connected, nodeNums: nodeNums)
		let gone = leaving.subtracting(now)
		opened.subtract(gone)
		leaving.subtract(gone)
		let new = now.subtracting(opened)
		opened.formUnion(new)
		return Self.inOrder(Set(new.compactMap { window(for: $0.deviceId, radio: $0.radio) }))
	}

	/// `windows` in a fixed order.
	static func inOrder(_ windows: Set<RadioWindow>) -> [RadioWindow] {
		windows.sorted { ($0.deviceId?.uuidString ?? "", $0.nodeNum ?? 0) < ($1.deviceId?.uuidString ?? "", $1.nodeNum ?? 0) }
	}

	/// The window of radio `radio` on device `deviceId`: the one on screen whose radio it is, whatever
	/// device it was opened for; while the radio isn't known, one on screen opened for `deviceId`
	/// that doesn't know its radio either; else a new one (W-03). Opening it brings it to the front.
	/// Nil when a new one would be a window on screen that's another radio's: one opened for
	/// `deviceId` before its radio was known, while the radio on it now hasn't reported its number
	/// (`RadioWindow` equality). Its window opens once it has (`toOpen`).
	func window(for deviceId: UUID, radio: Int64?) -> RadioWindow? {
		let onScreen = Self.inOrder(shownWindows)
		if let radio, let open = onScreen.first(where: { self.radio(of: $0) == radio }) {
			return open
		}
		if let open = onScreen.first(where: { $0.deviceId == deviceId && self.radio(of: $0) == nil }) {
			return open
		}
		let new = RadioWindow(deviceId: deviceId, nodeNum: radio)
		return shownWindows.contains(new) ? nil : new
	}

	/// The window of the radio on device `deviceId` (`window(for:radio:)`).
	func window(for deviceId: UUID, nodeNums: [UUID: Int64]) -> RadioWindow? {
		window(for: deviceId, radio: nodeNums[deviceId])
	}

	/// Whether the radio on device `deviceId` has a window on screen. One that can't have a window
	/// yet (`window(for:radio:)`) counts as having one: its own opens once it reports its number.
	func hasWindowShown(for deviceId: UUID, nodeNums: [UUID: Int64]) -> Bool {
		window(for: deviceId, nodeNums: nodeNums).map { shownWindows.contains($0) } ?? true
	}

	/// Radio `radio` was removed, or the store no longer has it (`RadioRemoval`): its windows open
	/// again when it's back. Connections whose radio isn't known are matched by `deviceIds`.
	func forget(radio: Int64?, deviceIds: Set<UUID>) {
		let isForgotten: (Connection) -> Bool = { connection in
			if let radio, connection.radio == radio { return true }
			return connection.radio == nil && deviceIds.contains(connection.deviceId)
		}
		opened = opened.filter { !isForgotten($0) }
		leaving = leaving.filter { !isForgotten($0) }
	}

	/// Radio `oldNum` reports node number `newNum` now (a firmware update, 2.8): its windows are its
	/// windows by the new number, and its connect finds them rather than opening another (W-03).
	/// Told before its connect counts it connected.
	func radioRenumbered(from oldNum: Int64, to newNum: Int64) {
		let renumbered: (Connection) -> Connection = {
			$0.radio == oldNum ? Connection(deviceId: $0.deviceId, radio: newNum) : $0
		}
		opened = Set(opened.map(renumbered))
		leaving = Set(leaving.map(renumbered))
		for window in windowViews.keys where radio(of: window) == oldNum {
			learnedRadios[window] = newNum
		}
		if let lastClosed, lastClosed.nodeNum == oldNum {
			self.lastClosed = RadioWindow(deviceId: lastClosed.deviceId, nodeNum: newNum)
		}
	}

	/// The radio on `deviceId` was disconnected by the user. The Disconnect says so before the link
	/// closes (review V28-1), so while it's still among `connected` it's forgotten once it has gone.
	/// Its connections on the other devices it's known by are forgotten too, so its window opens
	/// again whichever way it next connects.
	func forgetOnceGone(_ deviceId: UUID, connected: Set<UUID>, nodeNums: [UUID: Int64] = [:]) {
		let radio = nodeNums[deviceId]
		let now = connections(connected, nodeNums: nodeNums)
		let ofRadio = opened.union([Connection(deviceId: deviceId, radio: radio)]).filter { connection in
			radio.map { connection.radio == $0 } ?? (connection.deviceId == deviceId && connection.radio == nil)
		}
		for connection in ofRadio {
			if now.contains(connection) {
				leaving.insert(connection)
			} else {
				opened.remove(connection)
				leaving.remove(connection)
			}
		}
	}

	// MARK: The last window (T393)

	/// How many views each radio window has on screen, by its value. A store reset or a renumber
	/// swaps a window's view for a new one (`.id(databaseResetID)`), and the new one appears
	/// before the old one goes, so a set would lose the window (review V33-1).
	@Published private var windowViews: [RadioWindow: Int] = [:]
	/// The radio of each window on screen whose value doesn't name it, once the window knows it
	/// (`RadioWindowRoot` keeps it with the window): a window opened before its radio reported its
	/// number, or one whose radio has renumbered since. Learned once; changed only by a renumber.
	private var learnedRadios: [RadioWindow: Int64] = [:]
	/// Radio windows told to close because their radio was removed or forgotten.
	private var closingWindows: Set<RadioWindow> = []
	/// The window closed last by hand, with its radio: the one the Dock brings back (W-16).
	private(set) var lastClosed: RadioWindow?
	/// Why the Connect window was asked for, until it opens and takes it (W-16).
	private var connectWindowRequest: ConnectWindowRequest?

	/// The radio windows on screen. A window closed by hand is hidden (W-01), not here.
	var shownWindows: Set<RadioWindow> { Set(windowViews.keys) }

	/// The radios of the windows on screen, where known.
	var shownRadios: Set<Int64> { Set(shownWindows.compactMap(radio(of:))) }

	/// The radio of window `window`: the one it learned, else the one its value names.
	func radio(of window: RadioWindow) -> Int64? {
		learnedRadios[window] ?? window.nodeNum
	}

	/// `window` appeared, its radio `radio` when it knows it.
	func windowAppeared(_ window: RadioWindow, radio: Int64? = nil) {
		let views = windowViews[window, default: 0] + 1
		windowViews[window] = views
		// A window opening again isn't closing; a swap of a closing window's view still is.
		if views == 1 {
			closingWindows.remove(window)
		}
		windowKnowsRadio(window, radio: radio)
	}

	/// `window` knows its radio now: `radio`, when its value doesn't name it.
	func windowKnowsRadio(_ window: RadioWindow, radio: Int64?) {
		guard let radio, radio != window.nodeNum, learnedRadios[window] == nil else { return }
		learnedRadios[window] = radio
	}

	func windowDisappeared(_ window: RadioWindow) {
		let views = windowViews[window, default: 0] - 1
		if views > 0 {
			windowViews[window] = views
			return
		}
		let radio = self.radio(of: window)
		windowViews[window] = nil
		learnedRadios[window] = nil
		if !closingWindows.contains(window) {
			lastClosed = RadioWindow(deviceId: window.deviceId, nodeNum: radio)
		}
		closingWindows.remove(window)
	}

	// MARK: Reopening from the Dock (W-16)

	/// What the Connect window was asked for: Radios › Add Radio…, or the Choose Radios sheet
	/// (W-15), which on the Mac shows there (review V50-2). Either way it opens as it is.
	enum ConnectWindowRequest {
		case addRadio
		case radioChoice
	}

	func requestConnectWindow(_ request: ConnectWindowRequest = .addRadio) {
		connectWindowRequest = request
	}

	/// What the Connect window opening now was asked for, if it was. Taken once.
	func takeConnectWindowRequest() -> ConnectWindowRequest? {
		defer { connectWindowRequest = nil }
		return connectWindowRequest
	}

	/// The Connect window was asked for and hasn't opened yet.
	var hasConnectWindowRequest: Bool { connectWindowRequest != nil }

	/// With no radio window on screen, the window that opens instead of the Connect window
	/// (`reopenCandidate`). Nil with none connected, when the Connect window is the one wanted.
	func windowToReopen(connected: [UUID], nodeNums: [UUID: Int64] = [:]) -> RadioWindow? {
		guard shownWindows.isEmpty else { return nil }
		return reopenCandidate(connected: connected, nodeNums: nodeNums)
	}

	/// Of the radios on `connected`, the window to open in place of the last one closed: the one
	/// closed last by hand while its radio is connected, on whichever device (W-03), else the first
	/// connected radio's.
	func reopenCandidate(connected: [UUID], nodeNums: [UUID: Int64] = [:]) -> RadioWindow? {
		if let lastClosed, let deviceId = lastClosed.deviceId, connected.contains(where: { id in
			lastClosed.nodeNum.map { nodeNums[id] == $0 } ?? (id == deviceId)
		}) {
			return lastClosed
		}
		return connected.lazy.compactMap { self.window(for: $0, nodeNums: nodeNums) }.first
	}

	/// `window` closes because its radio was removed or forgotten. Whether no window is left once
	/// it has, so the Connect window opens in its place, as the one window on `main` stays (T393).
	/// `connectWindows` counts the Connect windows open. When several close at once (Clear App
	/// Data with several radios), the last one told opens it, once.
	func closesLastWindow(_ window: RadioWindow, connectWindows: Int) -> Bool {
		closingWindows.insert(window)
		return connectWindows == 0 && shownWindows.subtracting(closingWindows).isEmpty
	}
}

/// Opens each radio's window when it connects (T310). In every window on the Mac, so one is
/// always there to do it; the tracker makes sure a radio's window is opened only once.
struct RadioWindowOpener: ViewModifier {
	@ObservedObject private var accessoryManager = AccessoryManager.shared
	/// TAK being on is one of the services that need a radio chosen, as the Choose Radios gate
	/// observes it (review V51-1).
	@ObservedObject private var tak = TAKServerManager.shared
	let tracker: RadioWindowTracker
	@Environment(\.openWindow) private var openWindow

	private var connectedRadios: Set<UUID> {
		Set(accessoryManager.connectedRadios.map(\.id).filter { accessoryManager.linkStatus(of: $0).isConnected })
	}

	private var needsRadioChoice: Bool { !accessoryManager.servicesNeedingRadio().isEmpty }

	func body(content: Content) -> some View {
		if RadioWindows.areEnabled {
			content
				.onAppear {
					openNewWindows()
					// A link about a radio whose window is hidden or closed opens it (W4).
					AccessoryManager.shared.appState?.windows.openWindowHandler = { [tracker] window in
						let open: RadioWindow? = window.deviceId == nil ? window : window.deviceId.flatMap { tracker.window(for: $0, radio: window.nodeNum) }
						if let open {
							openWindow(id: RadioWindows.radioWindowID, value: open)
						}
					}
				}
				.onChange(of: connectedRadios) { _, _ in openNewWindows() }
				.onAppear { if needsRadioChoice { openConnectWindowForChoice() } }
				.onChange(of: needsRadioChoice) { _, needed in if needed { openConnectWindowForChoice() } }
				.onReceive(accessoryManager.radioDisconnectedByUser) {
					tracker.forgetOnceGone($0, connected: connectedRadios, nodeNums: accessoryManager.radioNumsNow)
				}
				.onReceive(accessoryManager.radioRemoved) { tracker.forget(radio: $0.nodeNum, deviceIds: $0.deviceIds) }
		} else {
			content
		}
	}

	/// The node number is known by now: a radio counts as connected from its node download, which
	/// starts after its MyInfo. So a radio on another device finds its window.
	private func openNewWindows() {
		for window in tracker.toOpen(connected: connectedRadios, nodeNums: accessoryManager.radioNumsNow) {
			openWindow(id: RadioWindows.radioWindowID, value: window)
		}
	}

	/// The Choose Radios sheet (W-15) shows in the Connect window on the Mac, so with none open it
	/// opens for the choice (review V50-2). A moment later, so a Connect window just closing has
	/// gone, and once: the first window to see it asks.
	private func openConnectWindowForChoice() {
		Task { @MainActor in
			try? await Task.sleep(for: .seconds(1))
			guard needsRadioChoice, RadioWindows.connectWindowsOpen == 0, !tracker.hasConnectWindowRequest else { return }
			tracker.requestConnectWindow(.radioChoice)
			openWindow(id: RadioWindows.mainWindowID)
		}
	}
}

extension RadioWindows {
	/// The Connect windows open, as `RadioWindowCommands.showConnectWindow()` finds them. The Mesh
	/// Map window doesn't count: it closes itself when it's the only window left.
	static var connectWindowsOpen: Int {
		UIApplication.shared.connectedScenes.filter {
			$0.session.configuration.name == RadioWindows.mainWindowID && $0.activationState != .unattached
		}.count
	}
}

extension AccessoryManager {
	/// The connected radios whose window can take a closed one's place (W-16), the first radio first.
	var radioIDsWithWindows: [UUID] {
		connectedRadios.map(\.id).filter { linkStatus(of: $0).isConnected && !deviceIdsBeingRemoved.contains($0) }
	}
}

extension RadioWindowTracker {
	/// What to open for the window of the radio on device `deviceId`: the one it has on screen,
	/// also when that was opened for another device it's known by, which comes to the front; else
	/// a new one (W-03). Nil while it can't have one yet (`window(for:radio:)`).
	func radioWindow(for deviceId: UUID, manager: AccessoryManager) -> RadioWindow? {
		window(for: deviceId, nodeNums: manager.radioNumsNow)
	}
}

/// A radio's own window on the Mac: the whole app, for that radio (T310). It stays when the user
/// disconnects the radio, showing it off with Connect (W-02), and closes when they remove it;
/// closing it by hand only hides it (W-01). macOS brings back the windows open at quit.
struct RadioWindowRoot: View {
	let window: RadioWindow?
	@EnvironmentObject private var appState: AppState
	@EnvironmentObject private var accessoryManager: AccessoryManager
	@Environment(\.dismissWindow) private var dismissWindow
	@Environment(\.openWindow) private var openWindow
	@StateObject private var router = Router()
	/// This window's node filters: each window filters on its own.
	@StateObject private var nodeFilters = NodeFilterParameters()
	/// This window's radio, when Radios › Remove asks to remove it (D-18).
	@State private var radioToRemove: RadioToRemove?
	/// This window's radio's node number, kept with the window where its value doesn't name it: for
	/// a window opened before the radio reported its number, or restored from an older build; or
	/// the radio's new number once it has renumbered (a firmware update, 2.8). Set once, and changed
	/// only by a renumber, so another radio on the window's device since never becomes this
	/// window's (W-03).
	@SceneStorage("radioWindowNodeNum") private var savedNodeNum = 0

	/// This window's radio, for every lookup: the node number kept with the window, else its
	/// value's, as the radio reports it now (`RadioRenumbers`).
	private func withKeptRadio(_ window: RadioWindow) -> RadioWindow {
		let num: Int64? = savedNodeNum != 0 ? Int64(savedNodeNum) : window.nodeNum
		return RadioWindow(deviceId: window.deviceId, nodeNum: num.map { RadioRenumbers.current($0) })
	}

	var body: some View {
		if let window, window.deviceId != nil {
			let radioWindow = withKeptRadio(window)
			ContentView(appState: appState, router: router)
#if targetEnvironment(macCatalyst)
				.background(ToolbarLayoutNudge())
#endif
				.modifier(WindowLockdownScope())
				.modifier(RadioWindowOpener(tracker: appState.radioWindowTracker))
				.focusedSceneValue(\.windowRadio, radioWindow)
				.focusedSceneValue(\.removeWindowRadio, removeAction(for: radioWindow))
				.environmentObject(router)
				.environmentObject(nodeFilters)
				.environment(\.windowRadio, radioWindow)
				// Showing another radio opens its own window (W-13), or brings it to the front.
				.environment(\.selectWindowRadio, SelectWindowRadioAction { deviceId in
					if let other = appState.radioWindowTracker.radioWindow(for: deviceId, manager: accessoryManager) {
						openWindow(id: RadioWindows.radioWindowID, value: other)
					}
				})
				.navigationTitle(accessoryManager.radioName(for: radioWindow) ?? "Meshtastic")
				.removeRadioConfirmation($radioToRemove)
				// A map file opened while this window was the last one used is imported by its
				// router, so the window says when that fails, as the main window does.
				.alert("Couldn't Import Map File", isPresented: Binding(
					get: { router.mapImportError != nil },
					set: { if !$0 { router.mapImportError = nil } }
				)) {
					Button("OK", role: .cancel) { router.mapImportError = nil }
				} message: {
					Text(router.mapImportError ?? "")
				}
				.onAppear { appState.radioWindowTracker.windowAppeared(window, radio: radioWindow.nodeNum) }
				.onDisappear { appState.radioWindowTracker.windowDisappeared(window) }
				// A window whose value names no radio keeps the one it shows first, once it has
				// reported its number.
				.onChange(of: accessoryManager.radioNodeNum(for: radioWindow), initial: true) { _, num in
					guard num != 0, radioWindow.nodeNum == nil else { return }
					savedNodeNum = Int(num)
					appState.radioWindowTracker.windowKnowsRadio(window, radio: num)
				}
				// Its radio renumbered: the window keeps it by its new number.
				.onReceive(accessoryManager.radioRenumbered) { renumber in
					if radioWindow.nodeNum == renumber.from {
						savedNodeNum = Int(renumber.to)
					}
				}
				.onReceive(accessoryManager.radioRemoved) { removal in
					guard removal.closes(radioWindow) else { return }
					// The last window open: another connected radio's window takes its place (W-16,
					// review V50-1), else the Connect window (T393).
					let tracker = appState.radioWindowTracker
					if tracker.closesLastWindow(window, connectWindows: RadioWindows.connectWindowsOpen) {
						let others = accessoryManager.radioIDsWithWindows.filter { !removal.deviceIds.contains($0) }
						if let other = tracker.reopenCandidate(connected: others, nodeNums: accessoryManager.radioNumsNow) {
							openWindow(id: RadioWindows.radioWindowID, value: other)
						} else {
							tracker.requestConnectWindow()
							openWindow(id: RadioWindows.mainWindowID)
						}
					}
					dismissWindow()
				}
		} else {
			Color.clear.onAppear { dismissWindow() }
		}
	}

	/// Radios › Remove for this window's radio: once it has reported its node number, while it's
	/// connected with its connect done or it's one of the user's radios that's off (review V27-4,
	/// V27-5).
	private func removeAction(for window: RadioWindow) -> RemoveWindowRadioAction? {
		let num = accessoryManager.session(for: window)?.nodeNum ?? accessoryManager.offlineRadio(for: window)?.nodeNum
		guard let radioNum = num, accessoryManager.canRemoveRadio(radioNum) else {
			return nil
		}
		let name = accessoryManager.radioName(for: window) ?? radioNum.toHex()
		return RemoveWindowRadioAction(name: name) {
			radioToRemove = RadioToRemove(nodeNum: radioNum, name: name)
		}
	}
}

#if targetEnvironment(macCatalyst)
/// After a radio window opens, macOS can pull it into a window tab group and resize it, and the
/// toolbar keeps the layout from its first size until the window lays out again: the Messages,
/// Nodes, Map, Settings and Connect control sits off centre until the sidebar is toggled. Once
/// the window has settled, it's made a point narrower and back, which makes it lay out again.
/// Once per window.
private struct ToolbarLayoutNudge: UIViewRepresentable {
	func makeUIView(context: Context) -> NudgeView { NudgeView() }
	func updateUIView(_ uiView: NudgeView, context: Context) {}

	final class NudgeView: UIView {
		private var hasNudged = false

		override func didMoveToWindow() {
			super.didMoveToWindow()
			guard !hasNudged, window != nil else { return }
			hasNudged = true
			isUserInteractionEnabled = false
			Task { @MainActor [weak self] in
				try? await Task.sleep(for: .milliseconds(800))
				await self?.nudge()
			}
		}

		private func nudge() async {
			guard let scene = window?.windowScene else { return }
			let frame = scene.effectiveGeometry.systemFrame
			guard frame.width > 1 else { return }
			var narrower = frame
			narrower.size.width -= 1
			scene.requestGeometryUpdate(.Mac(systemFrame: narrower)) { _ in }
			try? await Task.sleep(for: .milliseconds(50))
			scene.requestGeometryUpdate(.Mac(systemFrame: frame)) { _ in }
		}
	}
}
#endif

/// The Connect window on the Mac (W-02): the user's radios, connected or off, each opening its
/// own window, and the radios that can be added. Adding one opens its window once it's connected.
struct RadioListWindow: View {
	@EnvironmentObject private var accessoryManager: AccessoryManager
	@EnvironmentObject private var appState: AppState
	/// This window's router: connect links come to it while no radio's window is open (T462).
	@EnvironmentObject private var router: Router
	@ObservedObject private var manualConnections = ManualConnectionList.shared
	@Environment(\.openWindow) private var openWindow
	@Environment(\.dismissWindow) private var dismissWindow
	@Environment(\.windowRadio) private var windowRadio
	@Environment(\.selectWindowRadio) private var selectWindowRadio
	/// The radio windows on screen when this window opened. One that opens later, for a radio
	/// added or connected at launch, closes this window (`closeIfDone`); a radio reconnecting into
	/// its existing window doesn't.
	@State private var radioWindowsWhenOpened: Set<RadioWindow> = []
	/// Opened for the Choose Radios sheet (review V50-2): it closes once the choice is made.
	@State private var openedForChoice = false
	/// This window, among the Connect screens that keep discovery going.
	@State private var connectScreenID = UUID()
	@State private var isSwitchingRadio = false
	@State private var isShowingDeviceOnboardingFlow = false
	/// A radio the user asked to remove; the list asks, so the dialog outlives the row.
	@State private var radioToRemove: RadioToRemove?
	/// Why a radio that's off didn't connect; its row is gone by then.
	@State private var connectError: String?
	/// The connect link being asked about, as the one window asks on `main` (T462).
	@State private var connectLink: ConnectLink?
	@State private var isShowingConnectLink = false
	/// This window as the one connect links come to (`WindowRouters.registerConnectWindow`).
	@State private var connectWindowToken: UUID?

	/// Neither connected, also on another device it's known by (T472), nor one of the user's radios
	/// that's off, which are listed above by any device they're known by (W-03), nor one being
	/// removed. A serial port or manual TCP address a radio is known by is still offered, but for
	/// the one an off radio is listed by: another radio may be on it now
	/// (`RadioDeviceIds.isByAddress`).
	private var addableDevices: [Device] {
		let discovered = accessoryManager.devices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
		let manual = manualConnections.connectionsList.filter { saved in !discovered.contains { $0.id == saved.id } }
		let offline = accessoryManager.offlineKnownRadios
		let offlineIds = Set(offline.map(\.deviceId))
		let offlineNums = Set(offline.map(\.nodeNum))
		return (discovered + manual).filter {
			!accessoryManager.isRadioConnected($0.id) && !accessoryManager.isOtherDeviceOfConnectedRadio($0)
				&& !offlineIds.contains($0.id) && !accessoryManager.deviceIdsBeingRemoved.contains($0.id)
				&& (RadioDeviceIds.isByAddress($0) || !offlineNums.contains(accessoryManager.knownNodeNums[$0.id] ?? 0))
		}
	}

	/// Opens radio `deviceId`'s window, or brings to the front the one it has, also for another
	/// device it's known by (W-03).
	private func openRadioWindow(_ deviceId: UUID) {
		if let window = appState.radioWindowTracker.radioWindow(for: deviceId, manager: accessoryManager) {
			openWindow(id: RadioWindows.radioWindowID, value: window)
		}
	}

	/// The radios whose connect has finished. A radio's window opens earlier, when its node
	/// download starts (`RadioWindowOpener`), but whether a service needs a radio chosen is only
	/// known once the connect is done, and the choice shows in this window (review V40-1).
	private var connectedRadioIDs: Set<UUID> {
		Set(accessoryManager.connectedRadios.map(\.id).filter(accessoryManager.hasFinishedConnecting))
	}

	/// Nothing in this window waits for the user: first-launch setup, the Choose Radios sheet
	/// (W-15, which on the Mac shows here), a connect error, a Remove confirmation or a connect
	/// link.
	private var isFree: Bool {
		canAsk && !isShowingConnectLink && router.connectLinkRequest == nil
	}

	/// Nothing is up that a connect link's prompt waits for. First-launch setup also asks for
	/// Bluetooth, so a link waits for it, as on `main`.
	private var canAsk: Bool {
		!isShowingDeviceOnboardingFlow && radioToRemove == nil && connectError == nil
			&& accessoryManager.servicesNeedingRadio().isEmpty
	}

	/// Once a radio's window has opened since this window did, this one closes, as the Connect
	/// screen gives way once a radio is connected; Radios › Add Radio… brings it back (review
	/// V39). Not while something in it waits for the user; it closes when that's done. A moment
	/// after the connect, so the radio's window has opened.
	private func closeIfDone() {
		Task { @MainActor in
			try? await Task.sleep(for: .seconds(1))
			let opened = appState.radioWindowTracker.shownWindows.subtracting(radioWindowsWhenOpened)
			guard isFree, openedForChoice || !opened.isEmpty else { return }
			dismissWindow()
		}
	}

	var body: some View {
		NavigationStack {
			List {
				if !accessoryManager.connectedRadios.isEmpty || !accessoryManager.connectingRadios.isEmpty || !accessoryManager.offlineKnownRadios.isEmpty {
					Section(header: Text("Your Radios").font(.title)) {
						// A radio whose connect is running is listed as connecting from its start,
						// also while it waits for another radio's handshake (T472).
						ForEach(accessoryManager.connectedRadios + accessoryManager.connectingRadios, id: \.id) { device in
							ConnectedRadioRow(device: device) {
								openRadioWindow(device.id)
							}
						}
						ForEach(accessoryManager.offlineKnownRadios) { radio in
							OfflineRadioRow(
								radio: radio,
								isSwitchingRadio: $isSwitchingRadio,
								open: { openRadioWindow(radio.deviceId) },
								connectFailed: { connectError = $0 }
							)
						}
					}
					.textCase(nil)
				}
				Section(header: HStack {
					Text("Add a Radio").font(.title)
					Spacer()
					ManualConnectionMenu(isSwitchingRadio: $isSwitchingRadio)
				}) {
					if accessoryManager.connectedRadioCount > 0, !accessoryManager.canConnectAnotherRadio {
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
				// App-wide settings, reachable with no radio connected too.
				Section {
					NavigationLink {
						AppSettings()
					} label: {
						Label("App Settings", systemImage: "gearshape")
					}
				}
			}
			.navigationTitle("Radios")
			.removeRadioConfirmation($radioToRemove)
			.alert("Couldn't Connect", isPresented: Binding(get: { connectError != nil }, set: { if !$0 { connectError = nil } })) {
				Button("OK", role: .cancel) {}
			} message: {
				Text(connectError ?? "")
			}
		}
		.modifier(ServiceRadioChoiceGate())
		.onAppear {
			// Opened with no radio window on screen, as from the Dock, while a radio is connected:
			// a radio's window instead (W-16). This window is for adding radios, and for when none
			// is connected; Radios › Add Radio… opens it as it is. Not with a connect link to ask
			// about (T462).
			let request = appState.radioWindowTracker.takeConnectWindowRequest()
			if request == nil, router.connectLinkRequest == nil,
			   let radio = appState.radioWindowTracker.windowToReopen(connected: accessoryManager.radioIDsWithWindows, nodeNums: accessoryManager.radioNumsNow) {
				openWindow(id: RadioWindows.radioWindowID, value: radio)
				dismissWindow()
				return
			}
			openedForChoice = request == .radioChoice
			radioWindowsWhenOpened = appState.radioWindowTracker.shownWindows
			accessoryManager.connectScreenAppeared(connectScreenID)
			accessoryManager.startDiscovery()
			// The first-launch setup runs here on the Mac, as ContentView runs it elsewhere.
			if UserDefaults.firstLaunch && UIApplication.shared.isProtectedDataAvailable {
				isShowingDeviceOnboardingFlow = true
			}
			if connectWindowToken == nil {
				connectWindowToken = appState.windows.registerConnectWindow(router)
			}
			presentConnectLinkIfReady()
		}
		.onDisappear {
			if let connectWindowToken {
				appState.windows.unregisterConnectWindow(connectWindowToken)
			}
			connectWindowToken = nil
		}
		.sheet(isPresented: $isShowingDeviceOnboardingFlow, onDismiss: {
			UserDefaults.firstLaunch = false
			accessoryManager.startDiscovery()
		}, content: {
			DeviceOnboarding()
		})
		// A connect stops discovery when it finishes; keep looking while this window is open.
		.onChange(of: accessoryManager.connectedRadioCount) { _, _ in accessoryManager.startDiscovery() }
		.onChange(of: connectedRadioIDs) { old, new in
			if !new.subtracting(old).isEmpty { closeIfDone() }
		}
		.onChange(of: isFree) { _, free in
			if free { closeIfDone() }
		}
		// Connect links, asked about as the one window asks on `main` (T462).
		.onChange(of: router.connectLinkRequest?.id) { _, _ in presentConnectLinkIfReady() }
		.onChange(of: canAsk) { _, can in
			if can { presentConnectLinkIfReady() }
		}
		// A link that came in while another was being asked about.
		.onChange(of: isShowingConnectLink) { _, showing in
			if !showing { presentConnectLinkIfReady() }
		}
		.hostedAlert("Connect to this device?", isPresented: $isShowingConnectLink, presenting: connectLink) { link in
			Button("Connect") { confirmConnectLink(link) }
			Button("Cancel", role: .cancel) { connectLink = nil }
		} message: { link in
			Text(ContentView.connectLinkMessage(link))
		}
		// Scanning is for this window: it stops with it, unless something else needs it (review V39).
		.onDisappear { accessoryManager.connectScreenDisappeared(connectScreenID) }
	}

	// MARK: Connect links (T462)

	/// Asks about a connect link once nothing else in this window is up. The link waits in the
	/// router until then.
	private func presentConnectLinkIfReady() {
		guard canAsk, !isShowingConnectLink, let link = router.connectLinkRequest else { return }
		router.connectLinkRequest = nil
		connectLink = link
		isShowingConnectLink = true
	}

	/// As `ContentView` does: Bluetooth copies the PIN, and the radio is picked from the list in
	/// this window; TCP connects to it, as a radio added here.
	private func confirmConnectLink(_ link: ConnectLink) {
		connectLink = nil
		switch link.address {
		case .bluetooth:
			if let pin = link.pin { ConnectLink.copyPIN(pin) }
		case .tcp:
			Task {
				connectError = await connectManually(
					link.displayAddress,
					transportType: .tcp,
					isSwitchingRadio: $isSwitchingRadio,
					accessoryManager: accessoryManager,
					router: router,
					windowRadio: windowRadio,
					selectWindowRadio: selectWindowRadio
				)
			}
		}
	}
}

/// A connected radio in the Connect window: its state, and Open, Disconnect and Remove.
private struct ConnectedRadioRow: View {
	@EnvironmentObject private var accessoryManager: AccessoryManager
	/// Remove asks through the Connect window's confirmation, which outlives this row.
	@Environment(\.askToRemoveRadio) private var askToRemoveRadio
	let device: Device
	let open: () -> Void

	/// Its node number once it has reported it and its connect is done: what Remove removes
	/// (D-18). Not while it connects (review V27-5).
	private var removableRadioNum: Int64? {
		guard let num = device.num ?? accessoryManager.knownNodeNums[device.id], accessoryManager.canRemoveRadio(num) else { return nil }
		return num
	}

	/// Connected, or connecting with the attempt it's on when it's retrying (T472).
	private func status(_ link: RadioLinkStatus) -> Text {
		if link.isConnected { return Text("Connected") }
		if case .retrying(let attempt, let maxAttempts) = link.state {
			return Text("Connecting… (attempt \(attempt) of \(maxAttempts))", comment: "A radio's row while its connect is retrying")
		}
		return Text("Connecting…")
	}

	var body: some View {
		let link = accessoryManager.linkStatus(of: device.id)
		// The store's name for one of the user's radios before its connect has its long name,
		// rather than its Bluetooth advertising name.
		let name = device.longName ?? accessoryManager.radioName(of: device.id) ?? device.name
		HStack(spacing: 12) {
			Image(systemName: link.isConnected ? "antenna.radiowaves.left.and.right.circle.fill" : "antenna.radiowaves.left.and.right")
				.font(.title2)
				.foregroundStyle(link.isConnected ? Color.green : Color.orange)
				.accessibilityHidden(true)
			VStack(alignment: .leading, spacing: 2) {
				Text(name)
					.font(.headline)
				HStack(spacing: 6) {
					TransportIcon(transportType: device.transportType)
					status(link)
						.font(.caption)
						.foregroundStyle(.secondary)
				}
				if let attention = link.attention {
					Label(attention.shortCaption, systemImage: attention.isLockdown ? "lock.fill" : "exclamationmark.triangle.fill")
						.font(.caption)
						.foregroundStyle(.orange)
				}
			}
			Spacer()
			// Borderless, so each is its own click target: in a list row, buttons of the default
			// style make the row one target, and a click on Open ran Disconnect too.
			Button("Open", action: open)
				.buttonStyle(.borderless)
				.accessibilityLabel(Text("Open \(name)"))
			Button("Disconnect", role: .destructive) {
				Task { await accessoryManager.disconnectRadio(device.id) }
			}
			.buttonStyle(.borderless)
			.accessibilityLabel(Text("Disconnect \(name)"))
			if let askToRemoveRadio, let radioNum = removableRadioNum {
				Button("Remove", role: .destructive) {
					askToRemoveRadio(RadioToRemove(nodeNum: radioNum, name: name))
				}
				.buttonStyle(.borderless)
				.accessibilityLabel(Text("Remove \(name)"))
			}
		}
		.padding(.vertical, 4)
	}
}

/// Menu bar commands for the radio windows (T311–T313): a Radios menu with Add Radio…, Disconnect
/// and Remove for the key window's radio (W-07, D-18), and the user's radios, connected or off,
/// each of which opens its window, or brings it back when it was closed (W-01, W-02).
struct RadioWindowCommands: Commands {
	@ObservedObject var accessoryManager: AccessoryManager
	@ObservedObject var tracker: RadioWindowTracker
	@Environment(\.openWindow) private var openWindow
	@FocusedValue(\.windowRadio) private var keyWindowRadio: RadioWindow?
	@FocusedValue(\.removeWindowRadio) private var removeKeyWindowRadio: RemoveWindowRadioAction?

	/// The key window's radio's name while it's connected: what Disconnect disconnects.
	private var keyRadioName: String? {
		guard let keyWindowRadio, keyWindowRadio.deviceId != nil else { return nil }
		let device = accessoryManager.session(for: keyWindowRadio)?.device
		return device.map { $0.longName ?? $0.name }
	}

	/// Brings the Connect window forward when it's open, else opens it: opening a window group by
	/// its id makes a new window each time. SwiftUI names each window's session after its group.
	private func showConnectWindow() {
		let open = UIApplication.shared.connectedScenes.first {
			$0.session.configuration.name == RadioWindows.mainWindowID && $0.activationState != .unattached
		}
		guard let open else {
			tracker.requestConnectWindow()
			openWindow(id: RadioWindows.mainWindowID)
			return
		}
		if #available(iOS 17.0, *) {
			UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: open.session))
		} else {
			UIApplication.shared.requestSceneSessionActivation(open.session, userActivity: nil, options: nil)
		}
	}

	/// A radio whose window is hidden (W-01), as the Window menu lists it.
	private struct HiddenRadioWindow: Identifiable {
		let id: UUID
		let title: String
	}

	/// The user's radios, connected, connecting or off, whose window isn't on screen, opened for
	/// the device they're on or another they're known by (W-03).
	private var hiddenRadioWindows: [HiddenRadioWindow] {
		let nodeNums = accessoryManager.radioNumsNow
		let connected = accessoryManager.connectedRadios.filter { !tracker.hasWindowShown(for: $0.id, nodeNums: nodeNums) }.map {
			HiddenRadioWindow(id: $0.id, title: $0.longName ?? $0.name)
		}
		let connecting = accessoryManager.connectingRadios.filter { !tracker.hasWindowShown(for: $0.id, nodeNums: nodeNums) }.map {
			HiddenRadioWindow(id: $0.id, title: connectingTitle($0))
		}
		let off = accessoryManager.offlineKnownRadios.filter { !tracker.hasWindowShown(for: $0.deviceId, nodeNums: nodeNums) }.map {
			HiddenRadioWindow(id: $0.deviceId, title: offTitle($0))
		}
		return connected + connecting + off
	}

	/// A connecting radio's menu item, by the store's name for it (T472).
	private func connectingTitle(_ device: Device) -> String {
		String.localizedStringWithFormat("%@ (Connecting…)".localized, accessoryManager.radioName(of: device.id) ?? device.name)
	}

	/// An off radio's menu item, with what it's doing, as its row says (T472).
	private func offTitle(_ radio: OfflineRadio) -> String {
		switch accessoryManager.status(of: radio) {
		case .notSeenYet: String.localizedStringWithFormat("%@ (Not Seen Yet)".localized, radio.name)
		case .couldNotConnect: String.localizedStringWithFormat("%@ (Couldn't Connect)".localized, radio.name)
		case .notConnected: String.localizedStringWithFormat("%@ (Not Connected)".localized, radio.name)
		}
	}

	/// Opens radio `deviceId`'s window, or brings to the front the one it has, also for another
	/// device it's known by (W-03).
	private func openRadioWindow(_ deviceId: UUID) {
		if let window = tracker.radioWindow(for: deviceId, manager: accessoryManager) {
			openWindow(id: RadioWindows.radioWindowID, value: window)
		}
	}

	var body: some Commands {
		// A hidden radio window comes back from the Window menu (W-01). macOS lists the windows on
		// screen itself.
		CommandGroup(after: .windowArrangement) {
			if RadioWindows.areEnabled, !hiddenRadioWindows.isEmpty {
				Divider()
				ForEach(hiddenRadioWindows) { radio in
					Button(radio.title) {
						openRadioWindow(radio.id)
					}
				}
			}
		}
		// File › New Window would only open another Connect window on the Mac, so it goes there;
		// the iPad keeps it, as the way to open a second window.
		CommandGroup(replacing: .newItem) {
			if !RadioWindows.areEnabled {
				Button("New Window") {
					openWindow(id: RadioWindows.mainWindowID)
				}
				.keyboardShortcut("n")
			}
		}
		CommandMenu("Radios") {
			if RadioWindows.areEnabled {
				// Adding a radio is in the Connect window (W-02).
				Button("Add Radio…") {
					showConnectWindow()
				}
				.keyboardShortcut("n", modifiers: [.command, .shift])
				Divider()
				Button(keyRadioName.map { String.localizedStringWithFormat("Disconnect %@".localized, $0) } ?? "Disconnect".localized) {
					// The device it's connected on, which can be another than its window's (W-03).
					guard let keyWindowRadio, keyWindowRadio.deviceId != nil,
						  let deviceId = accessoryManager.session(for: keyWindowRadio)?.device.id else { return }
					Task { await accessoryManager.disconnectRadio(deviceId) }
				}
				.disabled(keyRadioName == nil)
				Button(removeKeyWindowRadio.map { String.localizedStringWithFormat("Remove %@…".localized, $0.name) } ?? "Remove Radio…".localized) {
					removeKeyWindowRadio?.ask()
				}
				.disabled(removeKeyWindowRadio == nil)
				Divider()
				ForEach(accessoryManager.connectedRadios, id: \.id) { device in
					Button(device.longName ?? device.name) {
						openRadioWindow(device.id)
					}
				}
				ForEach(accessoryManager.connectingRadios, id: \.id) { device in
					Button(connectingTitle(device)) {
						openRadioWindow(device.id)
					}
				}
				ForEach(accessoryManager.offlineKnownRadios) { radio in
					Button(offTitle(radio)) {
						openRadioWindow(radio.deviceId)
					}
				}
			}
		}
	}
}

// MARK: - The key window's radio (W-07)

private struct WindowRadioFocusedKey: FocusedValueKey {
	typealias Value = RadioWindow
}

/// Radios › Remove for the key window's radio (D-18): its window asks first.
struct RemoveWindowRadioAction {
	let name: String
	let ask: () -> Void
}

private struct RemoveWindowRadioFocusedKey: FocusedValueKey {
	typealias Value = RemoveWindowRadioAction
}

extension FocusedValues {
	/// The radio of the key window, for menu bar commands.
	var windowRadio: RadioWindow? {
		get { self[WindowRadioFocusedKey.self] }
		set { self[WindowRadioFocusedKey.self] = newValue }
	}

	/// Removes the key window's radio, after asking; nil until it has reported its node number.
	var removeWindowRadio: RemoveWindowRadioAction? {
		get { self[RemoveWindowRadioFocusedKey.self] }
		set { self[RemoveWindowRadioFocusedKey.self] = newValue }
	}
}
