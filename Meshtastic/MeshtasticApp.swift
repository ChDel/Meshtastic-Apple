// Copyright (C) 2022 Garth Vander Houwen

import SwiftUI
import SwiftData
import OSLog
import TipKit
import MeshtasticProtobufs
import WatchConnectivity
import DatadogCore
import DatadogCrashReporting
import DatadogRUM
import DatadogTrace
import DatadogLogs

@main
struct MeshtasticAppleApp: App {

#if os(iOS)
	@UIApplicationDelegateAdaptor(MeshtasticAppDelegate.self) private var appDelegate
#endif
	@StateObject var appState: AppState
	private let persistenceController: PersistenceController?
	private let accessoryManager: AccessoryManager
	@Environment(\.scenePhase) var scenePhase
	#if os(visionOS)
	@Environment(\.openWindow) private var openWindow
	/// The showcase's immersion: progressive by default, with mixed and full offered.
	@State private var showcaseImmersion: any ImmersionStyle = ProgressiveImmersionStyle.progressive(0.35...1.0, initialAmount: 0.7)
	@State private var cinemaImmersion: any ImmersionStyle = ProgressiveImmersionStyle.progressive(0.4...1.0, initialAmount: 1.0)
	#endif

	private static let isRunningTests = NSClassFromString("XCTestCase") != nil || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
	private static let isChirpyOTADemo: Bool = {
		#if DEBUG
		return CommandLine.arguments.contains("--chirpy-ota-demo")
		#else
		return false
		#endif
	}()
	private static var shouldInitializeAppServices: Bool {
		!isRunningTests && !isChirpyOTADemo
	}
	init() {

		let persistenceController: PersistenceController? = Self.shouldInitializeAppServices ? PersistenceController.shared : nil
#if DEBUG
		let performanceSeedConfiguration = PerformanceSeedData.configuration
		if let performanceSeedConfiguration {
			PerformanceSeedData.prepareDefaults(for: performanceSeedConfiguration)
		}
		let performanceSeedDisablesDiscovery = performanceSeedConfiguration?.disableDiscovery == true
#else
		let performanceSeedDisablesDiscovery = false
#endif

		let appState = AppState()
#if os(visionOS)
		SpatialLookout.migrateEighthTurns()
#endif

		if Self.shouldInitializeAppServices {
			// Initialize Datadog
			// RUM Client Tokens are NOT secret
			let appID = "79fe92a9-74c9-4c8f-ba63-6308384ecfa9"
			let clientToken = "pub4427bea20dbdb08a6af68034de22cd3b"
			var environment = "AppStore"

#if DEBUG
			environment = "Local"
#else
			if Bundle.main.isTestFlight {
				environment = "TestFlight"
			}
#endif

			Datadog.initialize(
				with: Datadog.Configuration(
					clientToken: clientToken,
					env: environment,
					site: .us5
				),
				trackingConsent: UserDefaults.usageDataAndCrashReporting ? .granted : .notGranted
			)
			DatadogCrashReporting.CrashReporting.enable()
			Logs.enable()
			Trace.enable(
				with: Trace.Configuration(
					sampleRate: 20, networkInfoEnabled: true
				)
			)

			var rumConfig = RUM.Configuration(
				applicationID: appID,
				swiftUIViewsPredicate: MeshtasticSwiftUIViewsPredicate(),
				swiftUIActionsPredicate: DefaultSwiftUIRUMActionsPredicate(isLegacyDetectionEnabled: true),
				trackBackgroundEvents: true
			)
			// Disable expensive continuous monitoring to reduce idle CPU (~15% savings)
			rumConfig.longTaskThreshold = nil  // Disables LongTaskObserver CFRunLoop hook
			rumConfig.vitalsUpdateFrequency = nil    // Disables VitalRefreshRateReader display link
			// Report main-thread hangs over 2s as RUM errors with stacks. Unlike the long-task
			// observer this is a lightweight watchdog thread, and without it hang reports are
			// invisible — users report them by word of mouth and Datadog shows nothing.
			rumConfig.appHangThreshold = 2
			RUM.enable(with: rumConfig)

		}

		accessoryManager = AccessoryManager.shared
		accessoryManager.appState = appState

		self._appState = StateObject(wrappedValue: appState)

		self.persistenceController = persistenceController
		if let persistenceController {
			appState.refreshBadgeOnMessageChanges(persistenceController)
		}
#if os(iOS)
		self.appDelegate.windows = appState.windows
#endif
		// Control Center controls open a screen the way a notification tap does: in the window
		// of the radio it's about, else the window the user was last in (T308, T462).
		MeshScreenOpener.handler = { url in
			appState.windows.route(url: url, manager: AccessoryManager.shared)
		}

#if DEBUG
		if let persistenceController, let performanceSeedConfiguration {
			PerformanceSeedData.seedIfNeeded(
				using: persistenceController,
				configuration: performanceSeedConfiguration,
				appState: appState
			)
		}
		// Independent of the node performance seed: seeds a sample Discovery session with beacons
		// when launched with --meshtastic-seed-beacons, without resetting the store or blocking a
		// live radio connection.
		if let persistenceController {
			PerformanceSeedData.seedDiscoveryBeaconsIfRequested(using: persistenceController)
		}
#endif

		if Self.shouldInitializeAppServices {
			if let persistenceController {
				// Older data is brought into the store after launch; see StoreUpgrade.
				StoreUpgrade.startIfNeeded(persistence: persistenceController, appState: appState)
				// One-time copy of the node number onto telemetry saved by earlier versions. Waits
				// for the upgrade, which it would otherwise stop for.
				Task {
					await StoreUpgrade.waitUntilFinished()
					TelemetryNodeNumBackfill.startIfNeeded(persistence: persistenceController, appState: appState)
				}
			}
			// Initialize map data manager
			MapDataManager.shared.initialize()

			// Initialize WatchConnectivity session
			_ = WatchSessionManager.shared
#if DEBUG
			// Show tips in development — but not during marketing screenshot capture, where TipKit
			// popovers would clutter the shots.
			if !CommandLine.arguments.contains("--marketing-capture") {
				try? Tips.resetDatastore()
			}
#endif
			let manager = accessoryManager
			// Not in a test host: a test's radios would set it for every other test.
			if !Self.isRunningTests {
				ShownRadio.followsConnections = true
				// Every one of the user's radios is remembered once, before anything reads which
				// are (T472). Not in a test host, whose store the tests share.
				manager.beginRememberedRadiosMigration()
			}
			// The launch work on the store waits for the upgrade, as connecting does (T462). On the
			// first launch with the app group the old store is recovered then, so the radios, rows
			// and backups below are only there once it's done, and the recovery and a merge would
			// otherwise write the same rows from two contexts. Without an upgrade it doesn't wait.
			Task { @MainActor in
				// The handshake gate is taken first, while it's free. A connect waiting for the
				// upgrade too would otherwise take it as the upgrade ends and recycle the ingest
				// actor under the merge (T462). With nothing to merge it's held for a few reads.
				await manager.handshakeGate.acquire()
				await StoreUpgrade.waitUntilFinished()
				// Not on a stand-in for the store, as `StoreUpgrade` (T463): the backup merge would mark
				// each backup merged into memory, and the key check would never look at the real store.
				// Before the first unlock the reopen runs the key check; the rest waits for a launch
				// that opens the store.
				let persistence = PersistenceController.shared
				guard !persistence.isUsingVolatileStore, !persistence.isProvisionalPendingFirstUnlock else {
					let reason = persistence.isUsingVolatileStore ? "it couldn't be opened" : "it's locked until the first unlock"
					Logger.data.warning("💾 [MultiRadio] Skipping the launch work on the store (backup merge, channel data, backfill): \(reason, privacy: .public)")
					manager.handshakeGate.release()
					return
				}
				// Before anything connects, and before anything here reads it: the radio the store's
				// rows from before feature 022 belong to (T193), the preferred radio. A connect moves
				// that only under the gate, and the upgrade's placeholder keeps the Connect screen's
				// switch away. Only while such rows wait for it, once the upgrade has brought them in:
				// the owner counts as one of the user's radios, and a preferred radio whose first
				// connect failed has none (T462).
				if !BackfillOwner.isRecorded() {
					let rowsWaiting = await MeshPackets.shared.hasRowsForBackfillOwner()
					BackfillOwner.recordAtLaunch(rowsWaiting: rowsWaiting)
				}
				// With nothing connected yet, the app shows the last radio's data, as `main` (D-21).
				if !Self.isRunningTests {
					manager.updateShownRadio()
				}
				// Each radio's node number, for a window whose radio isn't connected yet (review V11 W7).
				await manager.seedKnownNodeNums()
				await manager.refreshKnownRadios()
				// How each of the user's radios stands for auto-connect, for a log macOS keeps (T469),
				// once they've been remembered (T472).
				await manager.rememberedRadiosMigration?.value
				await manager.logUsersRadiosAtLaunch()
				await Self.mergeBackupsAndBackfill(manager: manager)
				// `main`'s archives whose channel one of several radios has go back into it, also
				// when a radio only a merged backup knows has it (T461). Under the gate, so a
				// connect's recycle can't land while it moves messages.
				await manager.restoreArchivedConversationsIfSeveralRadios()
				manager.handshakeGate.release()
			}
			if !UserDefaults.firstLaunch {
				// If this is first launch, we will show onboarding screens which
				// Step through the authorization process. Do not start discovery
				// unitl this workflow completes, otherwise the discovery process
			// may trigger permission dialogs too soon.
				if !performanceSeedDisablesDiscovery {
					accessoryManager.startDiscovery()
				}
			}
#if DEBUG
			// Automated perf/stress testing: connect straight to a TCP radio (or replay
			// server) with `-meshtastic-connect-tcp <host[:port]>`, skipping the Connect
			// tab entirely. DEBUG-only, like the other automation hooks above.
			let arguments = ProcessInfo.processInfo.arguments
			if let flagIndex = arguments.firstIndex(of: "-meshtastic-connect-tcp"),
			   arguments.indices.contains(flagIndex + 1),
			   let tcpTransport = accessoryManager.transportForType(.tcp),
			   let device = tcpTransport.device(forManualConnection: arguments[flagIndex + 1]) {
				let manager = accessoryManager
				Task {
					// Give startup (container, transports, discovery) a beat to settle.
					try? await Task.sleep(for: .seconds(2))
					Logger.services.info("🧪 [App] Auto-connecting to TCP device \(device.identifier, privacy: .public) (launch argument)")
					try? await manager.connect(to: device)
				}
			}
			// Simulator terrain: `--meshtastic-download-terrain minLon,minLat,maxLon,maxLat` downloads
			// a terrain-only region for the box, the same way the Offline Maps screen does.
			if let flagIndex = arguments.firstIndex(of: "--meshtastic-download-terrain"),
			   arguments.indices.contains(flagIndex + 1) {
				let parts = arguments[flagIndex + 1].split(separator: ",").compactMap { Double($0) }
				if parts.count == 4 {
					let bounds = GeoBounds(minLon: parts[0], minLat: parts[1], maxLon: parts[2], maxLat: parts[3])
					Task {
						try? await Task.sleep(for: .seconds(2))
						OfflineMapManager.shared.loadIfNeeded()
						OfflineMapManager.shared.startDownload(name: "Terrain", bounds: bounds, detail: .standard, includeBasemap: false, includeTerrain: true) { region in
							Logger.services.info("🧪 [App] Terrain download \(region != nil ? "finished" : "failed", privacy: .public) (launch argument)")
						}
					}
				}
			}
			// Simulator basemap: `--meshtastic-download-basemap minLon,minLat,maxLon,maxLat` downloads
			// a basemap with terrain for the box, replacing the region it overlaps.
			if let flagIndex = arguments.firstIndex(of: "--meshtastic-download-basemap"),
			   arguments.indices.contains(flagIndex + 1) {
				let parts = arguments[flagIndex + 1].split(separator: ",").compactMap { Double($0) }
				if parts.count == 4 {
					let bounds = GeoBounds(minLon: parts[0], minLat: parts[1], maxLon: parts[2], maxLat: parts[3])
					Task {
						try? await Task.sleep(for: .seconds(2))
						let manager = OfflineMapManager.shared
						manager.loadIfNeeded()
						let replacing = manager.overlappingRegion(with: bounds)
						manager.startDownload(name: "Basemap", bounds: bounds, detail: .standard, replacing: replacing) { region in
							Logger.services.info("🧪 [App] Basemap download \(region != nil ? "finished" : "failed", privacy: .public) (launch argument)")
						}
					}
				}
			}
			// Simulator map files: `--meshtastic-import-map-file <path>` imports a GeoJSON, KML or KMZ the
			// same way Open In does, so the layer can be looked at without going through Files.
			if let flagIndex = arguments.firstIndex(of: "--meshtastic-import-map-file"),
			   arguments.indices.contains(flagIndex + 1) {
				let url = URL(fileURLWithPath: arguments[flagIndex + 1])
				Task {
					try? await Task.sleep(for: .seconds(2))
					do {
						let metadata = try await MapDataManager.shared.processUploadedFile(from: url)
						Logger.services.info("🧪 [App] Imported map file with \(metadata.overlayCount, privacy: .public) overlays (launch argument)")
					} catch {
						Logger.services.error("🧪 [App] Map file import failed: \(error.localizedDescription, privacy: .public) (launch argument)")
					}
				}
			}
			#if os(visionOS)
			// Simulator screenshots: open the spatial map volume without tapping through the map.
			if arguments.contains("--meshtastic-open-spatial-map") {
				let openWindow = openWindow
				Task {
					try? await Task.sleep(for: .seconds(3))
					openWindow(id: SpatialMapScene.id, value: SpatialMapSceneKey.shared)
				}
			}
			#endif
#endif
		}
	}

	/// Feature 022 (D-09): brings each radio's old backup into the shared store, once. Called holding
	/// the handshake gate, taken before the store upgrade ends: a radio connecting meanwhile waits
	/// rather than timing out behind the ingest actor, and the actor isn't recycled mid-merge, so
	/// no packet write on another instance can race it (T462).
	///
	/// The merge drains the store's own backfill first. Without backups to merge, a store that
	/// already holds several radios and still has rows waiting is backfilled now too, attributed to
	/// the radio it belongs to, rather than only in background passes a Mac in front may never get
	/// (T162). A single-radio store isn't: the old rows only matter once another radio's data joins
	/// them, and the backfill runs then (T186), so a single-radio user's launch doesn't wait, as on
	/// `main`.
	@MainActor
	private static func mergeBackupsAndBackfill(manager: AccessoryManager) async {
		// Read under the gate, so it's the instance every packet goes through until the gate is
		// released: a connect's last step recycles it.
		let packets = MeshPackets.shared
		let mergesBackups = NodeBackupManager.shared.unmergedBackups.contains { ($0.mergeAttempts ?? 0) < NodeBackupManager.maxMergeAttempts }
		// Channel keys and rows from an earlier build first: they decide what each conversation
		// shows, and need no radio to attribute anything to. Never on a stand-in for the store: the
		// launch work skips one (T462, T463).
		await packets.upgradeChannelData()
		// Several radios first: a single-radio store isn't backfilled here, so its launch holds the
		// gate for no more than this.
		var backfills = false
		if !mergesBackups {
			let severalRadios = await packets.storedRadios().count > 1
			if severalRadios {
				backfills = await packets.hasPendingBackfill()
				if !backfills { backfills = await packets.hasPendingReceivedBy() }
			}
		}
		guard mergesBackups || backfills else { return }
		if mergesBackups {
			await NodeBackupManager.shared.mergePendingBackups(using: packets, ownRadio: BackfillOwner.current().nodeNum)
		} else {
			do {
				let filled = try await packets.drainMultiRadioBackfill(ownRadio: BackfillOwner.current().nodeNum)
				Logger.data.info("🧭 [MultiRadio] Backfilled \(filled) rows at launch")
			} catch {
				Logger.data.error("💥 [MultiRadio] Launch backfill failed: \(error.localizedDescription, privacy: .public)")
			}
		}
		// The merge and the backfill add radios, observations and tags: rewrite the nodes for the
		// shown radio, and show the radio for them, as a merged radio makes the store hold several
		// (D-21, T462).
		await packets.showRadio(ShownRadio.nodeNum)
		manager.updateShownRadio()
	}

	/// Runs the work the app owes at backgrounding — the main-context save, then the
	/// entity-cap eviction — under one background task assertion.
	///
	/// `beginBackgroundTask` is what asks iOS for time to finish work after the app leaves
	/// the screen. Both pieces need it: between them they are the app's heaviest SwiftData
	/// work and they start at the moment iOS begins charging for background CPU. The
	/// expiration handler fires shortly before the grant runs out and sets the flag the
	/// chunked eviction checks, so the pass ends at a committed boundary and whatever is
	/// left waits for the next background transition.
	///
	/// The save goes first and stays on the main actor: it is the one that must happen (it
	/// is flushing edits the user just made), while the eviction is housekeeping that can
	/// resume later.
	///
	/// On Mac Catalyst the assertion is a no-op the system accepts, so the same path runs
	/// everywhere without a platform branch here.
	private func startBackgroundMaintenance(_ persistenceController: PersistenceController) {
		// Numbered, because backgrounding twice in quick succession leaves two passes in
		// flight and each has its own grant. The handler quotes its own number so an older
		// pass expiring cannot stop a newer one.
		let generation = MeshPackets.beginMaintenance()
		var taskID = UIBackgroundTaskIdentifier.invalid
		taskID = UIApplication.shared.beginBackgroundTask(withName: "BackgroundMaintenance") {
			MeshPackets.expireMaintenance(generation)
			Logger.services.warning("🗄️ [Caps] Background time expired; eviction will stop at the next chunk")
		}
		Task { @MainActor in
			do {
				try persistenceController.container.mainContext.save()
				Logger.services.info("💾 [App] Saved SwiftData context when the app went to the background.")
			} catch {
				Logger.services.error("💥 [App] Failed to save context when the app goes to the background.")
			}
			await MeshPackets.shared.enforceEntityCapsAndSave()
			// The backfill attributes old rows to the radio the store belongs to, so it must
			// not run while a switch is swapping the store for another radio's.
			if !accessoryManager.isSwitchingDevices {
				await MeshPackets.shared.runMultiRadioMaintenance(ownRadio: BackfillOwner.current().nodeNum)
			}
			// Nothing to clear: the next pass takes a new number, which supersedes any
			// expiry recorded against this one.
			if taskID != .invalid {
				UIApplication.shared.endBackgroundTask(taskID)
			}
		}
	}

	/// The main window, so another window can open one when none is showing.
	static let mainWindowID = RadioWindows.mainWindowID

	var body: some Scene {
		// The one window; on the Mac, the Connect window, beside each radio's own (D-19).
		WindowGroup(id: Self.mainWindowID) {
			Group {
			if Self.isRunningTests {
				Color.clear
			} else if Self.isChirpyOTADemo {
				// Kept out of the release build's view type on purpose, not just behind a flag
				// that is false there: the automatic RUM view naming reflects over these
				// branches, and this type — which can never be on screen in release — was
				// being reported as the view for everything that happened at the app root.
				// See `trackScreen`.
				#if DEBUG
				FirmwareUpdateGameDemoHost()
				#endif
			} else if let persistenceController {
				// Stays mounted across a node switch so this window's router survives.
				// The SwiftData tree unmounts inside MainScene.
				// Given here as well as on the scene below: on some iOS 17 devices the scene's
				// objects never reach this view, and MainScene traps reading appState at launch.
				MainScene(persistenceController: persistenceController)
					.environmentObject(appState)
					.environmentObject(accessoryManager)
					.modifier(WindowLockdownScope())
					.environmentObject(MeshtasticAPI.shared)
			}
			}
			// The window's radio's lock-down state (T301).
			.modifier(WindowLockdownScope())
		}
		.onChange(of: scenePhase) { (_, newScenePhase) in
			// Also skipped in Chirpy OTA demo mode, where persistenceController is nil —
			// backgrounding the demo must not touch (or force-unwrap) SwiftData.
			guard Self.shouldInitializeAppServices, let persistenceController else { return }
			accessoryManager.isInBackground = (newScenePhase == .background)
			#if os(visionOS)
			// Grows the Spatial Map's terrain with the mesh while the app is open.
			SpatialTerrainKeeper.shared.setAppActive(newScenePhase == .active) { [appState] in
				appState.isDatabaseResetting ? nil : persistenceController.container
			}
			#endif
			switch newScenePhase {
			case .background:
				Logger.services.info("🎬 [App] Scene is in the background")
				accessoryManager.appDidEnterBackground()
				// Entity-cap evictions run now, while no view is mid-render on the
				// doomed entities. Foregrounded, the packet actor defers them.
				//
				// Held under a background task assertion: this is the app's heaviest
				// SwiftData work and it starts at the moment iOS begins charging for
				// background CPU. Without the assertion there is no time granted and no
				// warning before the process is killed for the budget, which reads as a
				// Background High CPU termination. The expiration handler stops the
				// eviction on a committed chunk boundary instead.
				MeshPackets.appIsActive = false
				startBackgroundMaintenance(persistenceController)
			case .inactive:
				Logger.services.info("🎬 [App] Scene is inactive")
			case .active:
				Logger.services.info("🎬 [App] Scene is active")
				MeshPackets.appIsActive = true
				accessoryManager.appDidBecomeActive()
				appState.refreshBadgeCount(context: persistenceController.container.mainContext)
				#if os(visionOS)
				// The cinema closed the main window and the app went to the background with the
				// space up: if the reopen asked for on the way there was ignored, nothing else
				// would open a window now.
				CinemaScene.reopenMainWindowAfterBackground(openWindow, appState: appState)
				#endif
			@unknown default:
				Logger.services.error("🍎 [App] Apple must have changed something")
			}
		}
		.environmentObject(appState)
		.environmentObject(accessoryManager)
		.environmentObject(MeshtasticAPI.shared)
		.commands {
			RadioWindowCommands(accessoryManager: accessoryManager, tracker: appState.radioWindowTracker)
		}

			// A radio's own window on the Mac (feature 022, D-19, T310): opened when the radio
			// connects, and from the Window menu.
			WindowGroup(id: RadioWindows.radioWindowID, for: RadioWindow.self) { $window in
				if Self.shouldInitializeAppServices, let persistenceController, !appState.isDatabaseResetting {
					EventFirmwareTintScope {
						RadioWindowRoot(window: window)
							.id(appState.databaseResetID)
					}
					.modelContainer(persistenceController.container)
					.environmentObject(appState)
					.environmentObject(accessoryManager)
					.environmentObject(MeshtasticAPI.shared)
				}
			}
			.handlesExternalEvents(matching: [])

			WindowGroup("Mesh Map", id: "meshmap-window") {
				// Gated on shouldInitializeAppServices (not just tests): in Chirpy OTA demo mode
				// persistenceController is nil, so building this scene would force-unwrap-crash.
				// Also gated on the database reset, for the same stale-bridge reason as the main
				// window: this scene's .modelContainer must unmount during a container swap.
				if Self.shouldInitializeAppServices, let persistenceController, !appState.isDatabaseResetting {
					EventFirmwareTintScope {
						MapWindow()
							.id(appState.databaseResetID)
					}
					.modelContainer(persistenceController.container)
					.environmentObject(appState)
					.environmentObject(accessoryManager)
					.modifier(WindowLockdownScope())
					.environmentObject(MeshtasticAPI.shared)
				}
			}
		.handlesExternalEvents(matching: [])
		.windowResizability(.contentMinSize)
		#if os(visionOS)
		.windowStyle(.plain)
		// Launching the app opens the main window, never this one.
		.defaultLaunchBehavior(.suppressed)
		#endif

		#if os(visionOS)
		// The mesh on a terrain model. Same gates as the Mesh Map window, and one constant key
		// so every entry point brings the same volume forward.
		WindowGroup("Spatial Map", id: SpatialMapScene.id, for: SpatialMapSceneKey.self) { _ in
			if Self.shouldInitializeAppServices, let persistenceController, !appState.isDatabaseResetting {
				EventFirmwareTintScope {
					SpatialMapWindow()
						.id(appState.databaseResetID)
				}
				.modelContainer(persistenceController.container)
				.environmentObject(appState)
				.environmentObject(accessoryManager)
				.modifier(WindowLockdownScope())
				.environmentObject(MeshtasticAPI.shared)
			}
		}
		.windowStyle(.volumetric)
		.defaultSize(width: SpatialVolumeFit.defaultSize.x, height: SpatialVolumeFit.defaultSize.y, depth: SpatialVolumeFit.defaultSize.z, in: .meters)
		.windowResizability(.contentSize)
		.volumeWorldAlignment(.gravityAligned)
		.restorationBehavior(.disabled)
		// visionOS launches into the last window that was closed. The volume is never the app's
		// first window: launching opens the main window, which opens the volume.
		.defaultLaunchBehavior(.suppressed)
		.handlesExternalEvents(matching: [])

		// The mesh as radios in a showcase. Same gates and environment as the spatial map volume.
		ImmersiveSpace(id: ShowcaseScene.id) {
			if Self.shouldInitializeAppServices, let persistenceController, !appState.isDatabaseResetting {
				EventFirmwareTintScope {
					ShowcaseSpace()
						.id(appState.databaseResetID)
				}
				.modelContainer(persistenceController.container)
				.environmentObject(appState)
				.environmentObject(accessoryManager)
				.modifier(WindowLockdownScope())
				.environmentObject(MeshtasticAPI.shared)
			}
		}
		.immersionStyle(selection: $showcaseImmersion, in: .mixed, .progressive(0.35...1.0, initialAmount: 0.7), .full)
		.immersiveEnvironmentBehavior(.coexist)

		// A 360° environment around the app's windows. Its whiteboard shows the team roster, from
		// the store when there is one; CinemaSpace leaves the board out during a database reset.
		ImmersiveSpace(id: CinemaScene.id) {
			CinemaSpace(container: Self.shouldInitializeAppServices ? persistenceController?.container : nil)
				.environmentObject(appState)
				.environmentObject(accessoryManager)
				.modifier(WindowLockdownScope())
		}
		.immersionStyle(selection: $cinemaImmersion, in: .progressive(0.4...1.0, initialAmount: 1.0), .full)
		#endif
	}
}
