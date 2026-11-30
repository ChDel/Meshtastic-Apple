/*
 Copyright (c) Garth Vander Houwen 2021
 */

import SwiftUI
import SwiftData
import UIKit

struct ContentView: View {
	@ObservedObject var appState: AppState
	@EnvironmentObject var accessoryManager: AccessoryManager
	/// The radio this window works with (feature 022, D-19).
	@Environment(\.windowRadio) private var windowRadio
	@EnvironmentObject var lockdown: LockdownCoordinator
	// Observe (not just hold) the router so a *programmatic* `selectedTab` change re-renders
	// ContentView and the TabView re-reads its selection binding immediately. As plain @State this
	// view never subscribed to the router's objectWillChange, so a programmatic tab switch only took
	// effect on the next incidental re-render (e.g. an unread-count change) — instant on a busy live
	// mesh, but a 20–60s stall in a quiet/seeded session.
	@ObservedObject var router: Router
	/// Which radio's data the app shows (D-21), for a Mac window whose radio is off (D-22).
	@ObservedObject private var shownRadio = ShownRadio.shared
	@State var isShowingDeviceOnboardingFlow: Bool = false
	@State private var isShowingEventFirmwareInfo: Bool = false
	/// The radio setup flow, up while this holds a node. Real @State for the same reason as
	/// the gates below: a computed presentation binding does not converge on iOS 17.
	@State private var radioSetupRequest: RadioSetupRequest?
	/// With several radios, the radio the setup flow was asked for on its own, until it's on
	/// screen (T462).
	@State private var unshownRadioSetup: Int64?

	/// True when the connected device's lockdown state requires the user to act
	/// (provision a passphrase, unlock, or wait out a backoff). The sheet is
	/// non-dismissable; it only closes when the coordinator transitions to a
	/// non-blocking state (.none, .unlocked, .lockNowAcknowledged).
	private var isLockdownGateActive: Bool { lockdown.isBlockingSession }

	/// Plain view-state mirror of `isLockdownGateActive`, kept in sync from the
	/// coordinator via `.onChange`. Presenting the lockdown `fullScreenCover`
	/// through a *computed* `Binding` — getter reading the `lockdown`
	/// `@EnvironmentObject`, setter a no-op — produced a presentation binding that
	/// could never converge, which iOS 17's SwiftUI resolved by re-entering the
	/// attribute graph until it tripped `_assertionFailure` at first layout (a
	/// launch crash unique to iOS 17; iOS 18+ tolerated it). Driving the cover
	/// from real `@State` breaks that cycle. `LockdownSheet` has no dismiss
	/// affordance, so this stays non-dismissable — only the coordinator leaving a
	/// blocking state clears it.
	@State private var isShowingLockdownGate: Bool = false
	@State private var isShowingFirmwareGate: Bool = false
	/// The Choose Radios sheet is up, until it has closed (W-15).
	@State private var isChoosingServiceRadios = false
	/// A full-screen gate, onboarding or the Choose Radios sheet is up, until it has closed.
	///
	/// This view presents one thing at a time, and one asked for while another is up can be lost
	/// (T359). So with several radios they take turns: the gates first, then the Choose Radios
	/// sheet, then another radio's attention alert or passphrase sheet, then the radio setup flow
	/// (T462). Each comes up once what it waits for has closed. With one radio only the gates and
	/// onboarding are used, as before.
	@State private var isGateUp = false
	/// Whether this window presents nothing, a sheet the app opened further in included, while
	/// something of its own waits to be asked for (review V13 R13-1).
	@State private var isWindowFree = true
	@State private var windowProbe = WindowPresentationProbe()
	/// Another radio's passphrase sheet and prompt, asked for when the window is free (review V14
	/// P3).
	@State private var otherRadio = OtherRadioPresentation()
	@Environment(\.scenePhase) private var scenePhase
	@Environment(\.selectWindowRadio) private var selectWindowRadio
	/// A telemetry request a routing error answered. Shown here so it reaches the person after
	/// they leave the node, since the error can take minutes to come back.
	@State private var telemetryRequestFailure: TelemetryRequestLog.Failure?
	@State private var isShowingTelemetryRequestFailure = false
	/// The connect link being asked about. Held in the router until onboarding is done, then
	/// copied here so the alert has real @State to bind to.
	@State private var connectLink: ConnectLink?
	@State private var isShowingConnectLink = false

	init(appState: AppState, router: Router) {
		self.appState = appState
		self.router = router
	}

	/// With several radios, the one window's own sheets, gates and prompts take turns, and wait
	/// for the window to be free (T359, review V13 R13-1). With one radio, and in the Mac's radio
	/// windows, they're as before.
	private var takesTurns: Bool {
		!RadioWindows.areEnabled && (accessoryManager.hasSeveralRadios || accessoryManager.connectedRadioCount > 1)
	}

	/// Something waits to be asked for once the window is free, so the window is checked
	/// meanwhile (`checkTurns`): the Choose Radios sheet, another radio's prompt or passphrase
	/// sheet, a gate held back for them, or the radio setup flow (T462).
	private var watchesWindow: Bool {
		takesTurns && (!accessoryManager.servicesNeedingRadio().isEmpty
			|| accessoryManager.radioAttentionPrompt != nil || accessoryManager.radioUnlockRequest != nil
			|| (isLockdownGateActive && !isShowingLockdownGate)
			|| (accessoryManager.firmwareUpdateRequired(for: windowRadio) && !isShowingFirmwareGate) || isRadioSetupDue)
	}

	/// Whether the window is free, and what waited for it now that it is (review V13 R13-1, V14 P3).
	private func checkTurns() {
		let presenting = windowProbe.isPresenting
		if isWindowFree == presenting { isWindowFree = !presenting }
		updateGates()
		var next = otherRadio
		next.update(
			unlockPending: accessoryManager.radioUnlockRequest != nil,
			promptPending: accessoryManager.radioAttentionPrompt != nil,
			windowPresenting: presenting,
			gateUp: isGateUp || isShowingGate,
			now: .now
		)
		if next != otherRadio { otherRadio = next }
		// Last, once nothing else is up or waiting (T462).
		if isRadioSetupDue { presentRadioSetupIfNeeded() }
	}

	/// One of the gates, onboarding or the Choose Radios sheet is asked for (T359).
	private var isShowingGate: Bool {
		isShowingDeviceOnboardingFlow || isShowingLockdownGate || isShowingFirmwareGate || isChoosingServiceRadios
	}

	/// Another radio's prompt or passphrase sheet is up or waiting (T359).
	private var isAskingAboutAnotherRadio: Bool {
		!RadioWindows.areEnabled && (accessoryManager.radioAttentionPrompt != nil || accessoryManager.radioUnlockRequest != nil)
	}

	/// Shows or hides the full-screen gates from the window radio's state. With several radios
	/// they wait while the Choose Radios sheet or another radio's prompt is up, or the window shows
	/// anything else, and come up once it has closed; a gate that's up stays up (T359, review V14
	/// P3).
	private func updateGates() {
		let waits = isChoosingServiceRadios || isAskingAboutAnotherRadio || (takesTurns && windowProbe.isPresenting)
		isShowingLockdownGate = isLockdownGateActive && (isShowingLockdownGate || !waits)
		isShowingFirmwareGate = accessoryManager.firmwareUpdateRequired(for: windowRadio) && (isShowingFirmwareGate || !waits)
	}

	/// After a gate, onboarding or the Choose Radios sheet has closed: whether another is up.
	private func gateClosed() {
		isGateUp = isShowingDeviceOnboardingFlow || isShowingLockdownGate || isShowingFirmwareGate || isChoosingServiceRadios
	}

	var body: some View {
		gatedContent
			.background(WindowPresentationProbeView(probe: windowProbe))
			.task(id: watchesWindow) {
				guard watchesWindow else {
					isWindowFree = true
					if otherRadio != OtherRadioPresentation() { otherRadio = OtherRadioPresentation() }
					return
				}
				while !Task.isCancelled {
					checkTurns()
					try? await Task.sleep(for: .milliseconds(500))
				}
			}
			// On the Mac the Connect window asks (W-15). It waits for the window to be free, and
			// before its turn for the gates and for another radio's prompt (T359, review V13 R13-1).
			.modifier(ServiceRadioChoiceGateIfOneWindow(
				waits: !isWindowFree || (!isChoosingServiceRadios && (isGateUp || isShowingGate || isAskingAboutAnotherRadio)),
				isUp: $isChoosingServiceRadios,
				onClose: {
					updateGates()
					isGateUp = isShowingDeviceOnboardingFlow || isShowingLockdownGate || isShowingFirmwareGate
				}
			))
			.onChange(of: isShowingGate) { _, showing in
				if showing { isGateUp = true }
			}
			// This window's router, which links and notification taps about its radio go to (T308).
			.onAppear { appState.windows.register(windowRadio, router: router) }
			.onDisappear { appState.windows.unregister(router: router) }
			.onChange(of: windowRadio) { _, window in appState.windows.register(window, router: router) }
			.onChange(of: scenePhase) { _, phase in
				// The window, not its radio: several iPad windows can show the same radio (T462).
				if phase == .active { appState.windows.activated(router) }
			}
			// Every toggle in the app uses the accent color, not the system green. A toggle
			// style rather than .tint, which would also turn destructive buttons blue.
			.toggleStyle(SwitchToggleStyle(tint: .accentColor))
			.sheet(
				isPresented: $isShowingDeviceOnboardingFlow,
				onDismiss: {
					UserDefaults.firstLaunch = false
					accessoryManager.startDiscovery()
					gateClosed()
				}, content: {
					DeviceOnboarding()
				}
			)
			.hostedSheet(item: $radioSetupRequest) { request in
				radioSetupSheet(for: request)
			}
			.environment(\.openRadioSetup) { nodeNum in
				openRadioSetup(nodeNum: nodeNum)
			}
			// The covers get their environment objects by hand. On Mac Catalyst the cover's
			// content can be built without them, and the first @EnvironmentObject read trapped
			// in the firmware gate's header on every launch with an old-firmware radio (#2846).
			.fullScreenCover(isPresented: $isShowingLockdownGate, onDismiss: gateClosed) {
				LockdownSheet()
					.trackScreen(.lockdown)
					.environmentObject(accessoryManager)
					.environmentObject(lockdown)
			}
			.fullScreenCover(isPresented: $isShowingFirmwareGate, onDismiss: gateClosed) {
				FirmwareUpdateGate()
					.environmentObject(accessoryManager)
					.environmentObject(MeshtasticAPI.shared)
			}
			// A locked radio the window isn't showing enters its passphrase here, without the window
			// switching to it (feature 022, T188).
			// On the Mac each radio's own window shows its sheets instead (D-19). It waits for the
			// gates, the Choose Radios sheet and a free window (T359, review V14 P3).
			.sheet(item: RadioWindows.areEnabled || !otherRadio.showsUnlockSheet ? .constant(nil) : $accessoryManager.radioUnlockRequest, onDismiss: updateGates) { request in
				RadioUnlockSheet(request: request)
			}
			// A radio this window doesn't show needs the user (feature 022, T073). Unlock opens its
			// passphrase sheet above; Update shows it in the window, which shows the update screen
			// (T324).
			.alert(item: RadioWindows.areEnabled || !otherRadio.showsPrompt ? .constant(nil) : $accessoryManager.radioAttentionPrompt) { prompt in
				Alert(
					title: Text(prompt.attention.title(radioName: prompt.radioName)),
					message: Text(prompt.attention.message),
					primaryButton: .default(Text(prompt.attention.actionTitle)) {
						if prompt.attention.isLockdown {
							accessoryManager.radioUnlockRequest = RadioUnlockRequest(id: prompt.id, radioName: prompt.radioName)
						} else {
							selectWindowRadio(prompt.id)
						}
					},
					secondaryButton: .cancel(Text("Later"))
				)
			}
			.onAppear {
				// Trust the first-launch flag only when this process can actually read it. Launched
				// in the background before the phone's first unlock (Bluetooth state restoration
				// after a reboot), UserDefaults is still encrypted and `firstLaunch` returns its
				// default `true` — which re-ran the whole setup wizard on an installed app (#2243).
				// A pre-unlock launch can never be a genuine first launch: a fresh install has no
				// restoration session to be relaunched for.
				// On the Mac the Connect window runs it (D-19).
				if UserDefaults.firstLaunch && UIApplication.shared.isProtectedDataAvailable && !RadioWindows.areEnabled {
					isShowingDeviceOnboardingFlow = true
				}
				presentConnectLinkIfReady()
				// Present the gate if the device is already in a blocking state when
				// this view appears.
				updateGates()
				// A window that opens on a radio already connected (T462).
				presentRadioSetupIfNeeded()
			}
			.onChange(of: isLockdownGateActive) { _, _ in
				// Follow the coordinator's blocking state. The gate never closes from
				// user interaction (fullScreenCover has no interactive dismiss and
				// LockdownSheet exposes no dismiss control), so this is the only path
				// that shows or hides it.
				updateGates()
			}
			.onChange(of: accessoryManager.firmwareUpdateRequired(for: windowRadio)) { _, _ in
				// Same rule as the lockdown gate: only the manager's state opens or closes it.
				updateGates()
			}
			.onChange(of: accessoryManager.radioAttentionPrompt == nil) { _, answered in
				// A gate that waited for another radio's prompt, a moment after the alert has gone.
				guard answered else { return }
				Task { @MainActor in
					try? await Task.sleep(for: .milliseconds(600))
					updateGates()
				}
			}
			.onChange(of: UserDefaults.showDeviceOnboarding) {_, newValue in
				isShowingDeviceOnboardingFlow = newValue
			}
			// The radio setup flow waits on the LoRa config, the subscription and every gate,
			// so each of them gets a chance to open it.
			.onChange(of: accessoryManager.loRaRegionCode(for: windowRadio)) { _, _ in presentRadioSetupIfNeeded() }
			.onChange(of: accessoryManager.nodeNum(for: windowRadio)) { _, _ in presentRadioSetupIfNeeded() }
			.onChange(of: accessoryManager.state) { _, _ in presentRadioSetupIfNeeded() }
			// The window's radio finishing its connect, which `state` follows only for the first
			// radio, and the Choose Radios sheet closing (T462).
			.onChange(of: windowRadioHasConnected) { _, _ in presentRadioSetupIfNeeded() }
			.onChange(of: isChoosingServiceRadios) { _, _ in presentRadioSetupIfNeeded() }
			.onChange(of: isShowingDeviceOnboardingFlow) { _, _ in presentRadioSetupIfNeeded() }
			.onChange(of: isShowingLockdownGate) { _, _ in presentRadioSetupIfNeeded() }
			.onChange(of: isShowingFirmwareGate) { _, _ in presentRadioSetupIfNeeded() }
			.onChange(of: appState.isDatabaseResetting) { _, _ in presentRadioSetupIfNeeded() }
			.onReceive(TelemetryRequestTracker.shared.$failure) { failure in
				guard let failure, showsTelemetryRequestFailure(failure) else { return }
				telemetryRequestFailure = failure
				isShowingTelemetryRequestFailure = true
			}
			.hostedAlert("Telemetry Request Failed", isPresented: $isShowingTelemetryRequestFailure) {
				Button("OK", role: .cancel) {
					TelemetryRequestTracker.shared.failure = nil
				}
			} message: {
				if let failure = telemetryRequestFailure {
					Text("The request for \(failure.kind.name) from \(failure.nodeName) failed: \(failure.reason)")
				}
			}
			.onChange(of: router.connectLinkRequest?.id) { _, _ in presentConnectLinkIfReady() }
			.onChange(of: isShowingDeviceOnboardingFlow) { _, _ in presentConnectLinkIfReady() }
			// A link that came in while another was being asked about.
			.onChange(of: isShowingConnectLink) { _, showing in if !showing { presentConnectLinkIfReady() } }
			.hostedAlert("Connect to this device?", isPresented: $isShowingConnectLink, presenting: connectLink) { link in
				Button("Connect") { confirmConnectLink(link) }
				Button("Cancel", role: .cancel) { connectLink = nil }
			} message: { link in
				Text(Self.connectLinkMessage(link))
			}
			.task {
#if DEBUG
				MarketingCapture.simulateEventFirmwareIfNeeded(accessoryManager)
				// No-op unless launched with --marketing-capture (see MarketingCapture / PerformanceSeedData).
				await MarketingCapture.runIfNeeded(router: router, accessoryManager: accessoryManager)
				// No-op unless launched with `-switch-stress N` (node-switch crash harness).
				await SwitchStress.runIfNeeded(accessoryManager: accessoryManager, appState: appState, router: router)
#endif
			}
	}

	// MARK: - Tab Content

	/// While a node switch is clearing/swapping the SwiftData container, the tab tree AND every
	/// @Query holder above it (the event-editions query lived on ContentView itself) are replaced
	/// by this SwiftData-free placeholder, so zero @Query subscriptions exist during the swap.
	/// Stale subscriptions process store-change notifications posted by ANY SwiftData save in the
	/// process (TipKit runs its own store, saving on background queues) against the swapped-out
	/// container — the switch-nodes SIGTRAP, Datadog 324bff02-6b22-11f1. The flag is flipped
	/// inside a no-animation transaction after presented dialogs settle (see the switch flow):
	/// animated List removal goes through UICollectionView batch updates, which assert when the
	/// data churns mid-flight (the SIGABRT half of the switch crashes); non-animated replacement
	/// reloads instead.
	@ViewBuilder
	private var gatedContent: some View {
		if appState.isDatabaseResetting {
			DatabaseResettingPlaceholder(isUpgradingStore: appState.isUpgradingStore)
		} else {
			ActiveContent(appState: appState, router: router, isOnboarding: isShowingDeviceOnboardingFlow || radioSetupRequest != nil) {
				tabContent
			}
		}
	}

	/// Owns every SwiftData dependency of the main UI (the event-editions @Query and the
	/// presentation environment built from it) so that unmounting it during a database reset
	/// removes ALL query subscriptions, not just the ones inside the tabs.
	private struct ActiveContent<Content: View>: View {
		@ObservedObject var appState: AppState
		@ObservedObject var router: Router
		@EnvironmentObject var accessoryManager: AccessoryManager
		/// The radio this window works with (feature 022, D-19).
		@Environment(\.windowRadio) private var windowRadio
		/// True while the first-launch device-onboarding sheet or the radio setup flow is
		/// up. The event sheet must not auto-present over them — two sheets presented from
		/// different levels of the tree fight, and the event sheet ends up on top.
		let isOnboarding: Bool
		@Query private var eventFirmwareEditions: [EventFirmwareEntity]
		@State private var isShowingEventFirmwareInfo: Bool = false
		/// The post-event upgrade sheet auto-presents once per connect. ActiveContent is
		/// remounted for every node switch (databaseResetID), so plain @State is exactly
		/// "once per connected session".
		@State private var hasAutoPresentedEventEnded: Bool = false
		private let content: Content

		init(
			appState: AppState,
			router: Router,
			isOnboarding: Bool,
			@ViewBuilder content: () -> Content
		) {
			self.appState = appState
			self.router = router
			self.isOnboarding = isOnboarding
			self.content = content()
		}

		/// Once the event's end date has passed, surface the info sheet (with its
		/// post-event update call to action) automatically on connect — parity with
		/// Android's post-event upgrade prompt; hasEnded() is false without a valid
		/// end date, so live/undated editions never nag. Held back while the
		/// onboarding sheet is up, and retried when it closes.
		private func autoPresentEndedEventIfNeeded() {
			guard !isOnboarding, !hasAutoPresentedEventEnded,
				  let presentation = eventPresentation,
				  presentation.info.hasEnded() else { return }
			hasAutoPresentedEventEnded = true
			isShowingEventFirmwareInfo = true
		}

		private var eventPresentation: EventFirmwarePresentation? {
			EventFirmwarePresentation.resolve(
				isConnected: accessoryManager.isConnected(windowRadio),
				edition: accessoryManager.firmwareEdition(for: windowRadio),
				metadata: eventFirmwareEditions,
				deviceFirmwareVersion: accessoryManager.firmwareVersion(for: windowRadio)
			)
		}

		var body: some View {
			content
				.environment(\.eventFirmwarePresentation, eventPresentation)
				.environment(\.openEventFirmwareInfo) {
					isShowingEventFirmwareInfo = true
				}
				.sheet(isPresented: $isShowingEventFirmwareInfo) {
					if let eventPresentation {
						EventFirmwareInfoView(
							edition: eventPresentation.edition,
							info: eventPresentation.info,
							deviceFirmwareVersion: eventPresentation.deviceFirmwareVersion,
							onUpdateFirmware: {
								// Route to the verified firmware-update flow (Settings →
								// Firmware Updates); the sheet dismissed itself first.
								router.selectedTab = .settings
								router.settingsPath = [.firmwareUpdates]
							}
						)
					}
				}
				.onChange(of: eventPresentation?.edition) { _, edition in
					guard edition != nil else {
						isShowingEventFirmwareInfo = false
						return
					}
					autoPresentEndedEventIfNeeded()
				}
				.onChange(of: isOnboarding) { _, onboarding in
					// Onboarding just finished — show the sheet we held back. Without this
					// a first launch that connects during setup never gets the prompt.
					if !onboarding { autoPresentEndedEventIfNeeded() }
				}
		}
	}

	/// False in a Mac window whose radio is off while another radio's data is shown: its Messages,
	/// Nodes and Map show the radio as off instead (D-22).
	private var showsRadioData: Bool {
		accessoryManager.showsRadioData(in: windowRadio, shown: shownRadio.radio)
	}

	private var radioOff: some View {
		RadioOffPlaceholder(name: windowRadio.deviceId.flatMap { accessoryManager.radioName(of: $0) }) {
			router.selectedTab = .connect
		}
	}

	@ViewBuilder
	private var tabContent: some View {
		if #available(iOS 18.0, macCatalyst 18.0, *) {
			TabView(selection: tabSelection) {
				Tab("Messages", systemImage: "message", value: NavigationState.Tab.messages) {
					if showsRadioData {
						Messages(
							router: router,
							unreadChannelMessages: $appState.unreadChannelMessages,
							unreadDirectMessages: $appState.unreadDirectMessages
						)
						.trackScreen(NavigationState.Tab.messages.screenName)
					} else {
						radioOff
					}
				}
				.badge(showsRadioData ? appState.totalUnreadMessages : 0)

				Tab("Nodes", image: "custom.mesh.radio", value: NavigationState.Tab.nodes) {
					if showsRadioData {
						NodeList()
							.trackScreen(NavigationState.Tab.nodes.screenName)
					} else {
						radioOff
					}
				}

				Tab("Map", systemImage: "map", value: NavigationState.Tab.map) {
					if showsRadioData {
						MeshMapMK(router: router)
							.trackScreen(NavigationState.Tab.map.screenName)
					} else {
						radioOff
					}
				}

				Tab("Settings", systemImage: "gear", value: NavigationState.Tab.settings) {
					Settings()
						.trackScreen(NavigationState.Tab.settings.screenName)
				}

				Tab("Connect", systemImage: "link", value: NavigationState.Tab.connect) {
					Connect(
						router: router
					)
					.trackScreen(NavigationState.Tab.connect.screenName)
				}
			}
			#if targetEnvironment(macCatalyst)
			.background(TabToolbarReset())
			#endif
		} else {
			// iOS 17 gets the legacy TabView, which differs from iOS 18's `Tab` in two
			// ways that matter here. Its selection is bound straight to the stored
			// @Published value rather than the side-effecting `tabSelection` (so no
			// tap-to-pop on 17), and each tab's content is built lazily instead of all
			// five roots — and their @Query subscriptions — being constructed during
			// first layout. `Tab`'s @ViewBuilder closure gives iOS 18+ that laziness
			// for free. Datadog issue bb11da86 is an attribute-graph trap at first
			// layout seen only on iOS 17; shrinking what that pass has to build is the
			// mitigation, and it also cuts the tab-switch cost on 17.
			TabView(selection: $router.selectedTab) {
				ForEach(LegacyTab.allCases) { tab in
					LegacyTabContent(tab: tab, isActive: router.selectedTab == tab.value) {
						legacyContent(for: tab)
					}
					.tabItem { tab.label }
					.tag(tab.value)
					.badge(tab == .messages && showsRadioData ? appState.totalUnreadMessages : 0)
				}
			}
		}
	}

	/// Tabs for the iOS 17 legacy `TabView`, mirroring the iOS 18 `Tab` list.
	private enum LegacyTab: String, CaseIterable, Identifiable {
		case messages, nodes, map, settings, connect

		var id: String { rawValue }

		var value: NavigationState.Tab {
			switch self {
			case .messages: return .messages
			case .nodes: return .nodes
			case .map: return .map
			case .settings: return .settings
			case .connect: return .connect
			}
		}

		@ViewBuilder
		var label: some View {
			switch self {
			case .messages: Label("Messages", systemImage: "message")
			case .nodes: Label("Nodes", image: "custom.mesh.radio")
			case .map: Label("Map", systemImage: "map")
			case .settings: Label("Settings", systemImage: "gear")
			case .connect: Label("Connect", systemImage: "link")
			}
		}
	}

	@ViewBuilder
	private func legacyContent(for tab: LegacyTab) -> some View {
		if !showsRadioData, tab == .messages || tab == .nodes || tab == .map {
			radioOff
		} else {
			legacyTabView(for: tab)
		}
	}

	@ViewBuilder
	private func legacyTabView(for tab: LegacyTab) -> some View {
		switch tab {
		case .messages:
			Messages(
				router: router,
				unreadChannelMessages: $appState.unreadChannelMessages,
				unreadDirectMessages: $appState.unreadDirectMessages
			)
			.trackScreen(tab.value.screenName)
		case .nodes: NodeList().trackScreen(tab.value.screenName)
		case .map: MeshMapMK(router: router).trackScreen(tab.value.screenName)
		case .settings: Settings().trackScreen(tab.value.screenName)
		case .connect: Connect(router: router).trackScreen(tab.value.screenName)
		}
	}
}

// MARK: - Connect links and radio setup

extension ContentView {
	// MARK: - Connect links

	/// Asks about a connect link once the first-launch flow, which also asks for Bluetooth, is
	/// closed. A link that came in during it waits in the router until then.
	private func presentConnectLinkIfReady() {
		guard !isShowingDeviceOnboardingFlow, !isShowingConnectLink, let link = router.connectLinkRequest else { return }
		router.connectLinkRequest = nil
		connectLink = link
		isShowingConnectLink = true
	}

	static func connectLinkMessage(_ link: ConnectLink) -> String {
		switch link.address {
		case .bluetooth(let mac):
			if let pin = link.pin {
				return String(localized: "Bluetooth radio \(mac)\nPIN \(pin)\n\nThe PIN is copied when you connect. Choose the radio on Connect, then paste the PIN when iOS asks to pair.", comment: "Connect link prompt for a Bluetooth radio with a pairing PIN; the first value is its Bluetooth address")
			}
			return String(localized: "Bluetooth radio \(mac)\n\nChoose the radio on Connect.", comment: "Connect link prompt for a Bluetooth radio without a PIN; the value is its Bluetooth address")
		case .tcp:
			return String(localized: "Network radio \(link.displayAddress)", comment: "Connect link prompt for a radio reached over the network; the value is host:port")
		}
	}

	/// Bluetooth: iOS doesn't let the app pick a radio by its hardware address, so the PIN is copied
	/// and Connect opens for the person to choose it. TCP: Connect connects to it.
	private func confirmConnectLink(_ link: ConnectLink) {
		connectLink = nil
		router.selectedTab = .connect
		switch link.address {
		case .bluetooth:
			if let pin = link.pin { ConnectLink.copyPIN(pin) }
		case .tcp:
			router.pendingTCPConnection = link.displayAddress
		}
	}

	// MARK: - Radio setup

	/// Whether the window's radio is connected and its connect has finished. For the first radio
	/// that's `state == .subscribed`; another radio's node number and region arrive before then.
	private var windowRadioHasConnected: Bool {
		guard let nodeNum = accessoryManager.nodeNum(for: windowRadio) else { return false }
		return accessoryManager.linkState(ofRadio: nodeNum).subscribed
	}

	/// Opens the radio setup flow on its own, once per radio, when the connected radio has no
	/// LoRa region and nothing else is in the way. The radio is marked as offered before the
	/// flow opens, so one the user closes, or the app loses, never comes back by itself; the
	/// Set Up Radio rows on Connect and Settings open it any time. With several radios it takes
	/// its turn instead (`offerRadioSetupInTurn`).
	private func presentRadioSetupIfNeeded() {
		// The window's radio (feature 022): each window offers its own radio's setup. With several
		// radios it waits for the Choose Radios sheet, which connecting another radio can bring up
		// (T462).
		guard radioSetupRequest == nil, !isChoosingServiceRadios, let nodeNum = accessoryManager.nodeNum(for: windowRadio) else { return }
		guard radioSetupTrigger(nodeNum: nodeNum).shouldPresent else { return }
		if takesTurns {
			offerRadioSetupInTurn(nodeNum: nodeNum)
			return
		}
		UserDefaults.markRadioSetupOffered(nodeNum: nodeNum)
		radioSetupRequest = RadioSetupRequest(nodeNum: nodeNum)
	}

	/// When the flow opens on its own for `nodeNum`, the window's radio. With several radios a
	/// gate waiting its turn counts as up (T359, T462).
	private func radioSetupTrigger(nodeNum: Int64) -> RadioSetupTrigger {
		RadioSetupTrigger(
			nodeNum: nodeNum,
			regionCode: accessoryManager.loRaRegionCode(for: windowRadio),
			offered: UserDefaults.radioSetupOfferedNodeNumSet,
			isSubscribed: windowRadioHasConnected,
			isFirstLaunchFlowShowing: isShowingDeviceOnboardingFlow,
			isLockdownBlocking: isShowingLockdownGate || (takesTurns && isLockdownGateActive),
			isFirmwareGateActive: isShowingFirmwareGate || (takesTurns && accessoryManager.firmwareUpdateRequired(for: windowRadio)),
			isDatabaseResetting: appState.isDatabaseResetting)
	}

	/// With several radios, the flow is due to open on its own, and waits its turn: `checkTurns`
	/// keeps asking until it's up (T462).
	private var isRadioSetupDue: Bool {
		guard takesTurns, radioSetupRequest == nil, !isChoosingServiceRadios,
			  let nodeNum = accessoryManager.nodeNum(for: windowRadio) else { return false }
		return radioSetupTrigger(nodeNum: nodeNum).shouldPresent
	}

	/// With several radios the flow comes last (T359, T462): after the gates, the Choose Radios
	/// sheet, another radio's prompt or passphrase sheet, and anything else the window shows.
	private var radioSetupWaitsItsTurn: Bool {
		!accessoryManager.servicesNeedingRadio().isEmpty || isAskingAboutAnotherRadio
			|| isGateUp || isShowingGate || windowProbe.isPresenting
	}

	/// With several radios (T462): the flow opens once the window is free. One that doesn't come
	/// up, because something else came up first, stops counting as offered, so it's asked for
	/// again once the way is clear.
	private func offerRadioSetupInTurn(nodeNum: Int64) {
		guard !radioSetupWaitsItsTurn else { return }
		UserDefaults.markRadioSetupOffered(nodeNum: nodeNum)
		unshownRadioSetup = nodeNum
		radioSetupRequest = RadioSetupRequest(nodeNum: nodeNum)
		Task { @MainActor in
			try? await Task.sleep(for: .seconds(2))
			guard unshownRadioSetup == nodeNum, radioSetupRequest?.nodeNum == nodeNum else { return }
			unshownRadioSetup = nil
			radioSetupRequest = nil
			UserDefaults.radioSetupOfferedNodeNums.removeAll { Int64($0) == nodeNum }
		}
	}

	/// The flow, as the sheet shows it.
	private func radioSetupSheet(for request: RadioSetupRequest) -> some View {
		RadioSetupFlow(nodeNum: request.nodeNum)
			.environmentObject(accessoryManager)
			.onAppear { radioSetupAppeared(nodeNum: request.nodeNum) }
	}

	/// The flow is on screen (T462).
	private func radioSetupAppeared(nodeNum: Int64) {
		if unshownRadioSetup == nodeNum { unshownRadioSetup = nil }
	}

	/// Opens the flow from a row on Connect or Settings. The gates win: a locked-down or
	/// outdated radio cannot be set up until they clear.
	private func openRadioSetup(nodeNum: Int64) {
		guard !isShowingLockdownGate, !isShowingFirmwareGate, !isShowingDeviceOnboardingFlow else { return }
		radioSetupRequest = RadioSetupRequest(nodeNum: nodeNum)
	}

	// MARK: - Telemetry requests

	/// With several radios, or a window per radio on the Mac, one window tells of a failed
	/// telemetry request: the one of the radio it went out through, chosen as for a direct
	/// message's link, else the window the user was last in (T462). With one radio every window
	/// does, as before.
	private func showsTelemetryRequestFailure(_ failure: TelemetryRequestLog.Failure) -> Bool {
		guard RadioWindows.areEnabled || accessoryManager.hasSeveralRadios else { return true }
		return appState.windows.router(forRadio: failure.radio, manager: accessoryManager) === router
	}

	// MARK: - Tab Reselection

	/// A custom binding that intercepts tab selection so that tapping the
	/// already-active tab pops its navigation stack back to root.
	///
	/// **iOS 18+ only.** Its setter writes back into the `Router` its getter reads,
	/// which the modern `Tab(value:)` API handles but iOS 17's legacy `TabView`
	/// does not: during first layout iOS 17 re-drives the selection, the write
	/// republishes, the body invalidates, and SwiftUI re-enters the attribute graph
	/// until it trips `_assertionFailure` — a launch crash seen only on iOS 17
	/// (Datadog issue bb11da86, 100% iOS 17, all at ApplicationLaunch). Same family
	/// as the lockdown-gate binding fixed above. iOS 17 binds `Router.selectedTab`
	/// directly instead and forgoes tap-to-pop.
	private var tabSelection: Binding<NavigationState.Tab> {
		Binding(
			get: { router.selectedTab },
			set: { newTab in
				if newTab == router.selectedTab {
					router.popToRoot(tab: newTab)
				}
				router.selectedTab = newTab
			}
		)
	}
}

// MARK: - Radio off (D-22)

/// A Mac window's Messages, Nodes and Map while its radio is off and another radio's data is
/// shown: the radio as off, with Connect, rather than the other radio's data (D-22).
private struct RadioOffPlaceholder: View {
	let name: String?
	let connect: () -> Void

	var body: some View {
		ContentUnavailableView {
			Label("Not connected", systemImage: "antenna.radiowaves.left.and.right.slash")
		} description: {
			if let name {
				Text("\(name) isn't connected. Its nodes, messages and map show here once it connects.")
			} else {
				Text("This radio isn't connected. Its nodes, messages and map show here once it connects.")
			}
		} actions: {
			Button("Connect", action: connect)
		}
	}
}

// MARK: - Reset Placeholder

/// SwiftData-free stand-in shown while a node switch clears/swaps the container. Shared by
/// the WindowGroup-root gate in MeshtasticAppleApp (which unmounts the `.modelContainer`
/// modifier itself — its SwiftData↔SwiftUI bridge observes save notifications process-wide
/// and does NOT rebind when the container underneath it is swapped; a restore-time save then
/// traps in the stale bridge, the "silent" half of Datadog 324bff02) and by ContentView's
/// inner gate (defense in depth).
struct DatabaseResettingPlaceholder: View {
	var isUpgradingStore = false

	var body: some View {
		VStack(spacing: 16) {
			ProgressView()
				.controlSize(.large)
			if isUpgradingStore {
				Text("Updating Your Data")
					.font(.title3)
				Text("Bringing in messages and nodes from an earlier version…")
					.font(.callout)
					.foregroundColor(.gray)
			} else {
				Text("Switching Radios")
					.font(.title3)
				Text("Backing up and restoring the node database…")
					.font(.callout)
					.foregroundColor(.gray)
			}
		}
		.multilineTextAlignment(.center)
		.padding(.horizontal)
		.frame(maxWidth: .infinity, maxHeight: .infinity)
	}
}

/// Defers a legacy-`TabView` tab's content until the tab is first selected, then
/// keeps it alive so its state survives further tab switches.
///
/// The iOS 17 `TabView { A; B; C }` form constructs every tab's root immediately,
/// which on this app means five view trees and their `@Query` subscriptions all
/// come up during first layout. iOS 18's `Tab(value:) { }` takes a closure and is
/// lazy already, so this exists only for the iOS 17 path.
private struct LegacyTabContent<Content: View>: View {
	let tab: AnyHashable
	let isActive: Bool
	@ViewBuilder let content: () -> Content
	/// Latched on first activation — never reset, so a tab keeps its navigation
	/// state once visited, matching the eager behaviour from the second visit on.
	@State private var hasActivated = false

	var body: some View {
		Group {
			if hasActivated {
				content()
			} else {
				Color(.systemBackground)
			}
		}
		.onAppear { if isActive { hasActivated = true } }
		.onChange(of: isActive) { _, active in
			if active { hasActivated = true }
		}
	}
}

/// The services' required radio choice in the one window; on the Mac the Connect window has it.
private struct ServiceRadioChoiceGateIfOneWindow: ViewModifier {
	var waits: Bool
	@Binding var isUp: Bool
	var onClose: () -> Void

	func body(content: Content) -> some View {
		if RadioWindows.areEnabled {
			content
		} else {
			content.modifier(ServiceRadioChoiceGate(waits: waits, isUp: $isUp, onClose: onClose))
		}
	}
}
#if targetEnvironment(macCatalyst)
/// On the Mac the tabs live in the window's toolbar, which the first tab view puts there. A node
/// switch rebuilds the tab view, and the new one keeps the toolbar it finds instead of installing
/// its own, so the tabs stop responding (#2776). Removing the toolbar along with the old tab view
/// lets the new one install a working one. Only on removal: a full-screen cover such as the lockdown
/// gate also takes the tab view out of the window, and it comes back expecting its toolbar.
private struct TabToolbarReset: UIViewRepresentable {
	func makeUIView(context: Context) -> ResetView { ResetView() }

	func updateUIView(_ uiView: ResetView, context: Context) {}

	static func dismantleUIView(_ uiView: ResetView, coordinator: ()) {
		uiView.scene?.titlebar?.toolbar = nil
	}

	final class ResetView: UIView {
		/// The scene whose toolbar the tab view put up, kept while a cover has it out of the window.
		weak var scene: UIWindowScene?

		override func didMoveToWindow() {
			super.didMoveToWindow()
			if let windowScene = window?.windowScene { scene = windowScene }
		}
	}
}
#endif
