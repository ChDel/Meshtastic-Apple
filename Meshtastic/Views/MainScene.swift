import OSLog
import SwiftData
import SwiftUI
import TipKit

/// One main window. Owns that window's navigation. The database, the radio,
/// and the badge stay on `AppState` and are shared with every other window.
///
/// On the Mac with radio windows (feature 021, D-19) this is the Connect window, and each
/// radio has its own window (`RadioWindowRoot`). Elsewhere it shows the app for the radio
/// this window works with (`OneWindowRadioScope`); `ContentView` registers the router with
/// `AppState.windows`, which deep links and notification taps go through (T308).
struct MainScene: View {
	let persistenceController: PersistenceController
	@StateObject private var router = Router()
	@StateObject private var nodeFilters = NodeFilterParameters()
	@EnvironmentObject private var appState: AppState
	@EnvironmentObject private var accessoryManager: AccessoryManager
	@Environment(\.scenePhase) private var scenePhase
	@Environment(\.openWindow) private var openWindow
	#if os(visionOS) && DEBUG
	@Environment(\.openImmersiveSpace) private var openImmersiveSpace
	@Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
	/// `--meshtastic-open-showcase` (or `--meshtastic-open-cinema`) opens the space once per launch,
	/// not once per main window.
	private static var openedShowcaseForLaunchArgument = false
	#endif
	@State private var saveChannelLink: SaveChannelLinkData?
	@State private var pendingContact: PendingContact?
	@State private var tookLaunchNavigation = false
	/// Whether this window counts in `AppState.mainWindowCount`.
	@State private var countedAsMainWindow = false
	/// This window's scene, so a route from another window can bring it forward.
	@State private var sceneSession: UISceneSession?

	/// TipKit configuration must run once per process. This view stays mounted
	/// across node switches; the flag is a backstop if a window is recreated.
	private static var hasConfiguredTips = false

	var body: some View {
		sceneContent
			.background(SceneSessionReader(session: $sceneSession))
			.environmentObject(router)
			.environmentObject(nodeFilters)
			.onAppear {
				if !countedAsMainWindow {
					countedAsMainWindow = true
					appState.mainWindowCount += 1
					#if os(visionOS)
					CinemaScene.mainWindowAppeared()
					#endif
				}
				if !tookLaunchNavigation {
					tookLaunchNavigation = true
					if let launch = appState.takeLaunchNavigation() {
						router.navigationState = launch
					}
				}
				// A route from the visionOS volume can arrive before this window exists. `onChange`
				// does not replay the value it already holds.
				claimPendingRoute()
			}
			.onDisappear {
				guard countedAsMainWindow else { return }
				countedAsMainWindow = false
				appState.mainWindowCount -= 1
			}
			.onOpenURL { url in
				Logger.mesh.debug("URL received")
				dispatchIncomingURL(url, fromActivity: false)
			}
			.onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { userActivity in
				Logger.mesh.debug("Browsing web user activity received")
				saveChannelLink = nil
				if let url = userActivity.webpageURL {
					dispatchIncomingURL(url, fromActivity: true)
				}
			}
			.onChange(of: appState.pendingRoute?.id) { _, _ in
				claimPendingRoute()
			}
			.onChange(of: appState.mainWindowForwardRequest) { _, request in
				if request != nil { bringForward() }
			}
			.onChange(of: scenePhase) { _, phase in
				if phase == .active {
					claimPendingRoute()
				}
			}
			#if os(visionOS)
			.onChange(of: router.spatialMapRequest?.id) { _, _ in
				guard let request = router.claimSpatialMapRequest() else { return }
				if let nodeNum = request.nodeNum {
					appState.spatialMapFocus = SpatialMapFocusRequest(nodeNum: nodeNum)
				}
				openWindow(id: SpatialMapScene.id, value: SpatialMapSceneKey.shared)
			}
			#endif
			#if os(visionOS) && DEBUG
			// Simulator screenshots: open the showcase without a button. Here rather than in the
			// app's init, because opening an immersive space needs a view's environment.
			.task {
				guard !Self.openedShowcaseForLaunchArgument else { return }
				let arguments = CommandLine.arguments
				if arguments.contains("--meshtastic-open-showcase") {
					Self.openedShowcaseForLaunchArgument = true
					try? await Task.sleep(for: .seconds(3))
					await ShowcaseScene.open(openImmersiveSpace, dismissImmersiveSpace: dismissImmersiveSpace, appState: appState)
				} else if arguments.contains("--meshtastic-open-cinema") {
					Self.openedShowcaseForLaunchArgument = true
					try? await Task.sleep(for: .seconds(3))
					await CinemaScene.open(openImmersiveSpace, dismissImmersiveSpace: dismissImmersiveSpace, appState: appState)
				}
			}
			#endif
			.task {
				// Skip TipKit during marketing screenshot capture so tip popovers never
				// appear in the shots (unconfigured TipKit displays nothing).
				if !Self.hasConfiguredTips, !CommandLine.arguments.contains("--marketing-capture") {
					Self.hasConfiguredTips = true
					try? Tips.configure(
						[
							.datastoreLocation(.applicationDefault),
							.displayFrequency(.immediate)
						]
					)
				}
			}
	}

	@ViewBuilder
	private var sceneContent: some View {
		if appState.isDatabaseResetting {
			// Unmount the SwiftData-bound tree — including `.modelContainer` —
			// while a node switch clears the store. The modifier's bridge
			// observes save notifications process-wide and never rebinds; a
			// stale bridge traps on the next save (Datadog 324bff02). The
			// router stays on this view, above the gate, so the window keeps
			// its tab.
			DatabaseResettingPlaceholder(isUpgradingStore: appState.isUpgradingStore)
		} else {
			loadedContent
		}
	}

	private var loadedContent: some View {
		EventFirmwareTintScope {
			Group {
				if RadioWindows.areEnabled {
					// On the Mac this is the Connect window; each radio has its own (W-02).
					RadioListWindow()
						.modifier(RadioWindowOpener(tracker: appState.radioWindowTracker))
				} else {
					OneWindowRadioScope {
						ContentView(
							appState: appState,
							router: router
						)
					}
				}
			}
			.id(appState.databaseResetID)
			#if os(visionOS)
			.spatialFeaturesOrnament()
			#endif
			.sheet(item: $saveChannelLink) { link in
				SaveChannelQRCode(
					channelSetLink: link.data,
					addChannels: link.add,
					accessoryManager: accessoryManager
				)
				.trackScreen(.saveChannelQRCode)
				.presentationDetents([.large])
				#if !targetEnvironment(macCatalyst)
				.presentationDragIndicator(.visible)
				#endif
			}
			.contactImportSheet($pendingContact, accessoryManager: accessoryManager)
			.alert("Couldn't Import Map File", isPresented: Binding(
				get: { router.mapImportError != nil },
				set: { if !$0 { router.mapImportError = nil } }
			)) {
				Button("OK", role: .cancel) { router.mapImportError = nil }
			} message: {
				Text(router.mapImportError ?? "")
			}
		}
		.modelContainer(persistenceController.container)
		.environmentObject(appState)
		.environmentObject(accessoryManager)
		.environmentObject(router)
		.environmentObject(nodeFilters)
		.environmentObject(MeshtasticAPI.shared)
	}

	/// A route from a window of its own, the visionOS spatial map volume or immersive space. This
	/// window takes it only while it is active, and clears it so another window does not navigate
	/// too. Notification taps and Control Center controls go through `AppState.windows` instead,
	/// to the window of the radio they're about (T308).
	private func claimPendingRoute() {
		guard scenePhase == .active else { return }
		guard let route = appState.claimPendingRoute() else { return }
		if route.bringForward {
			bringForward()
		}
		// The window that claimed it is the one that came forward, so it navigates.
		if IncomingURL(route.url) == .route {
			router.route(url: route.url)
		} else {
			dispatchIncomingURL(route.url, fromActivity: false)
		}
	}

	/// Brings this window to the front, for a route or a request from another window.
	private func bringForward() {
		guard let sceneSession else { return }
		UIApplication.shared.requestSceneSessionActivation(sceneSession, userActivity: nil, options: nil) { error in
			Logger.services.error("🛣 [App] Couldn't bring the window forward: \(error.localizedDescription, privacy: .public)")
		}
	}

	/// Which handler an opened URL goes to, first match wins.
	enum IncomingURL: Equatable {
		case mapFile
		case contact
		case channel
		case route
		case ignored

		init(_ url: URL) {
			if url.isFileURL {
				self = .mapFile
			} else if ContactURLHandler.canHandle(url) {
				self = .contact
			} else if MeshtasticChannelURL.canHandle(url) {
				self = .channel
			} else if Router.isRoutable(url) {
				self = .route
			} else {
				self = .ignored
			}
		}
	}

	private func dispatchIncomingURL(_ url: URL, fromActivity: Bool) {
		switch IncomingURL(url) {
		case .mapFile:
			// "Open in Meshtastic" from the Share Sheet, Files or drag and drop: the window the
			// user was last in, which on the Mac is a radio's window rather than this one.
			(appState.windows.router(for: url, manager: accessoryManager) ?? router).importMapFile(url: url)
		case .contact:
			if let pending = ContactURLHandler.makePendingContact(from: url, accessoryManager: accessoryManager) {
				pendingContact = pending
			}
		case .channel:
			handleChannelLinkURL(url, fromActivity: fromActivity)
		case .route:
			// The window of the radio the link is about (W-05).
			appState.windows.route(url: url, manager: accessoryManager)
		case .ignored:
			break
		}
	}

	@discardableResult
	private func handleChannelLinkURL(_ url: URL, fromActivity: Bool) -> Bool {
		saveChannelLink = nil

		guard MeshtasticChannelURL.canHandle(url) else {
			return false
		}

		let channelLink: MeshtasticChannelURL
		do {
			channelLink = try MeshtasticChannelURL.parse(url.absoluteString)
		} catch {
			Logger.mesh.error("Could not parse channel URL: \(error.localizedDescription, privacy: .public)")
			return false
		}

		saveChannelLink = SaveChannelLinkData(data: channelLink.payload, add: channelLink.addChannels)
		Logger.services.debug("Add Channel \(channelLink.addChannels, privacy: .public)")

		let source = fromActivity ? "User Activity" : "Open URL"
		Logger.mesh.debug("User wants to open a Channel Settings URL (\(source, privacy: .public))")
		return true
	}
}

/// Reads the UIKit scene session of the window it is placed in.
private struct SceneSessionReader: UIViewRepresentable {
	@Binding var session: UISceneSession?

	func makeUIView(context: Context) -> ReaderView {
		let view = ReaderView()
		view.onWindow = { session = $0 }
		return view
	}

	func updateUIView(_ uiView: ReaderView, context: Context) {}

	final class ReaderView: UIView {
		var onWindow: ((UISceneSession?) -> Void)?

		override func didMoveToWindow() {
			super.didMoveToWindow()
			let session = window?.windowScene?.session
			DispatchQueue.main.async { [onWindow] in onWindow?(session) }
		}
	}
}
