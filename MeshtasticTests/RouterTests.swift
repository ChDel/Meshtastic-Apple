import Foundation
import Testing

@testable import Meshtastic

@Suite("Router")
struct RouterTests {

	// MARK: - Initialization

	@Test func defaultInitialState() async {
		let router = await Router()
		let state = await router.navigationState
		#expect(state.selectedTab == .connect)
		#expect(state.messages == nil)
		#expect(state.nodeListSelectedNodeNum == nil)
		#expect(state.map == nil)
		#expect(state.settings == nil)
	}

	@Test func customInitialState() async {
		let custom = NavigationState(selectedTab: .map, map: .waypoint(42))
		let router = await Router(navigationState: custom)
		let state = await router.navigationState
		#expect(state == custom)
	}

	@Test func popAllStacksKeepsTheTab() async {
		let router = await Router(navigationState: NavigationState(
			selectedTab: .settings,
			messages: .channels(),
			nodeListSelectedNodeNum: 5,
			map: .waypoint(9),
			settings: .lora
		))
		await router.popAllStacks()
		let state = await router.navigationState
		#expect(state.selectedTab == .settings)
		#expect(state.messages == nil)
		#expect(state.nodeListSelectedNodeNum == nil)
		#expect(state.map == nil)
		#expect(state.settings == nil)
	}

	@Test func poppingEverySceneKeepsEachTab() async {
		let messages = await Router(navigationState: NavigationState(
			selectedTab: .messages,
			messages: .directMessages()
		))
		let nodes = await Router(navigationState: NavigationState(
			selectedTab: .nodes,
			nodeListSelectedNodeNum: 3
		))
		let mapWindow = await Router(navigationState: NavigationState(
			selectedTab: .map,
			map: .waypoint(9)
		))
		let registry = await WindowRouters()
		await registry.register(.firstRadio, router: messages)
		await registry.register(RadioWindow(deviceId: UUID()), router: nodes)
		let mapToken = await registry.registerPopOnly(mapWindow)
		await registry.popAllStacks()
		#expect(await messages.selectedTab == .messages)
		#expect(await messages.messagesState == nil)
		#expect(await nodes.selectedTab == .nodes)
		#expect(await nodes.selectedNodeNum == nil)
		#expect(await mapWindow.selectedTab == .map)
		#expect(await mapWindow.navigationState.map == nil, "the Mesh Map window is popped too")
		await registry.unregisterPopOnly(mapToken)
		#expect(await registry.allRouters.count == 2)
	}

	@Test @MainActor func poppingEverySceneRunsTheRegisteredStacks() {
		let registry = WindowRouters()
		var popped = 0
		let token = registry.register(stack: { popped += 1 })

		registry.popAllStacks()
		#expect(popped == 1)

		registry.unregisterPopOnly(token)
		registry.popAllStacks()
		#expect(popped == 1)
	}

	// MARK: - Invalid URL Handling

	@Test func invalidSchemeIsIgnored() async throws {
		let router = await Router()
		let url = try #require(URL(string: "https:///messages"))
		await router.route(url: url)
		let tab = await router.navigationState.selectedTab
		#expect(tab == .connect)
	}

	@Test func unknownPathIsIgnored() async throws {
		let router = await Router()
		let url = try #require(URL(string: "meshtastic:///unknown"))
		await router.route(url: url)
		let state = await router.navigationState
		#expect(state == NavigationState(selectedTab: .connect))
	}

	// MARK: - Connect

	@Test func routeConnect() async throws {
		try await assertRoute(
			"meshtastic:///connect",
			NavigationState(selectedTab: .connect)
		)
	}

	// MARK: - Messages

	@Test func routeMessages() async throws {
		try await assertRoute(
			"meshtastic:///messages",
			NavigationState(selectedTab: .messages)
		)
	}

	@Test func routeMessagesWithChannelIdAndMessageId() async throws {
		try await assertRoute(
			"meshtastic:///messages?channelId=0&messageId=1122334455",
			NavigationState(
				selectedTab: .messages,
				messages: .channels(channelId: 0, messageId: 1122334455)
			)
		)
	}

	@Test func routeMessagesWithChannelIdOnly() async throws {
		try await assertRoute(
			"meshtastic:///messages?channelId=5",
			NavigationState(
				selectedTab: .messages,
				messages: .channels(channelId: 5, messageId: nil)
			)
		)
	}

	@Test func routeMessagesWithUserNumAndMessageId() async throws {
		try await assertRoute(
			"meshtastic:///messages?userNum=123456789&messageId=9876543210",
			NavigationState(
				selectedTab: .messages,
				messages: .directMessages(userNum: 123456789, messageId: 9876543210)
			)
		)
	}

	@Test func routeMessagesWithUserNumOnly() async throws {
		try await assertRoute(
			"meshtastic:///messages?userNum=42",
			NavigationState(
				selectedTab: .messages,
				messages: .directMessages(userNum: 42, messageId: nil)
			)
		)
	}

	@Test func routeMessagesWithOnlyMessageIdIgnoresIt() async throws {
		try await assertRoute(
			"meshtastic:///messages?messageId=999",
			NavigationState(selectedTab: .messages)
		)
	}

	@Test func routeMessagesWithNonNumericParamsIgnoresThem() async throws {
		try await assertRoute(
			"meshtastic:///messages?channelId=abc&messageId=xyz",
			NavigationState(selectedTab: .messages)
		)
	}

	// MARK: - Nodes

	@Test func routeNodes() async throws {
		try await assertRoute(
			"meshtastic:///nodes",
			NavigationState(selectedTab: .nodes)
		)
	}

	@Test func routeNodesWithNodeNum() async throws {
		try await assertRoute(
			"meshtastic:///nodes?nodenum=1234567890",
			NavigationState(selectedTab: .nodes, nodeListSelectedNodeNum: 1234567890)
		)
	}

	@Test func routeNodesWithNonNumericNodeNum() async throws {
		try await assertRoute(
			"meshtastic:///nodes?nodenum=abc",
			NavigationState(selectedTab: .nodes)
		)
	}

	// MARK: - Map

	@Test func routeMap() async throws {
		try await assertRoute(
			"meshtastic:///map",
			NavigationState(selectedTab: .map)
		)
	}

	@Test func routeMapWithWaypointId() async throws {
		try await assertRoute(
			"meshtastic:///map?waypointId=123456",
			NavigationState(selectedTab: .map, map: .waypoint(123456))
		)
	}

	@Test func routeMapWithNodeNum() async throws {
		try await assertRoute(
			"meshtastic:///map?nodenum=1234567890",
			NavigationState(selectedTab: .map, map: .selectedNode(1234567890))
		)
	}

	@Test func routeMapWithBothNodeNumAndWaypointIdPrefersNode() async throws {
		try await assertRoute(
			"meshtastic:///map?nodenum=111&waypointId=222",
			NavigationState(selectedTab: .map, map: .selectedNode(111))
		)
	}

	@Test func routeMapWithNonNumericParamsIgnoresThem() async throws {
		try await assertRoute(
			"meshtastic:///map?nodenum=abc&waypointId=xyz",
			NavigationState(selectedTab: .map)
		)
	}

	// MARK: - Spatial map

	@Test func spatialMapRequestParsesTheQuery() throws {
		func request(_ query: String) throws -> SpatialMapOpenRequest? {
			let components = try #require(URLComponents(string: "meshtastic:///map?\(query)"))
			return Router.spatialMapRequest(in: components)
		}
		#expect(try request("spatial=1&nodenum=5")?.nodeNum == 5)
		#expect(try request("spatial=true")?.nodeNum == nil)
		#expect(try request("spatial=1&nodenum=abc") != nil)
		#expect(try request("spatial=1&nodenum=abc")?.nodeNum == nil)
		#expect(try request("spatial=0&nodenum=5") == nil)
		#expect(try request("spatial=abc") == nil)
		#expect(try request("nodenum=5") == nil)
	}

	#if os(visionOS)
	@Test func routeMapSpatialAsksForTheVolumeAndKeepsTheTab() async throws {
		let router = await Router()
		let url = try #require(URL(string: "meshtastic:///map?spatial=1&nodenum=5"))
		await router.route(url: url)
		#expect(await router.spatialMapRequest?.nodeNum == 5)
		#expect(await router.selectedTab == .connect)
		#expect(await router.mapState == nil)
		#expect(await router.claimSpatialMapRequest()?.nodeNum == 5)
		#expect(await router.claimSpatialMapRequest() == nil)
	}
	#else
	@Test func routeMapSpatialFallsBackToTheMapTab() async throws {
		try await assertRoute(
			"meshtastic:///map?spatial=1&nodenum=5",
			NavigationState(selectedTab: .map, map: .selectedNode(5))
		)
		try await assertRoute(
			"meshtastic:///map?spatial=1",
			NavigationState(selectedTab: .map)
		)
	}
	#endif

	// MARK: - Settings

	@Test func routeSettings() async throws {
		try await assertRoute(
			"meshtastic:///settings",
			NavigationState(selectedTab: .settings)
		)
	}

	@Test(arguments: [
		("about", SettingsNavigationState.about),
		("appSettings", SettingsNavigationState.appSettings),
		("routes", SettingsNavigationState.routes),
		("routeRecorder", SettingsNavigationState.routeRecorder),
		("lora", SettingsNavigationState.lora),
		("channels", SettingsNavigationState.channels),
		("shareQRCode", SettingsNavigationState.shareQRCode),
		("user", SettingsNavigationState.user),
		("bluetooth", SettingsNavigationState.bluetooth),
		("device", SettingsNavigationState.device),
		("display", SettingsNavigationState.display),
		("network", SettingsNavigationState.network),
		("position", SettingsNavigationState.position),
		("power", SettingsNavigationState.power),
		("ambientLighting", SettingsNavigationState.ambientLighting),
		("audio", SettingsNavigationState.audio),
		("cannedMessages", SettingsNavigationState.cannedMessages),
		("detectionSensor", SettingsNavigationState.detectionSensor),
		("externalNotification", SettingsNavigationState.externalNotification),
		("mqtt", SettingsNavigationState.mqtt),
		("rangeTest", SettingsNavigationState.rangeTest),
		("paxCounter", SettingsNavigationState.paxCounter),
		("ringtone", SettingsNavigationState.ringtone),
		("serial", SettingsNavigationState.serial),
		("security", SettingsNavigationState.security),
		("storeAndForward", SettingsNavigationState.storeAndForward),
		("telemetry", SettingsNavigationState.telemetry),
		("debugLogs", SettingsNavigationState.debugLogs),
		("appFiles", SettingsNavigationState.appFiles),
		("firmwareUpdates", SettingsNavigationState.firmwareUpdates),
		("tak", SettingsNavigationState.tak)
	])
	func routeSettingsPage(path: String, expected: SettingsNavigationState) async throws {
		try await assertRoute(
			"meshtastic:///settings/\(path)",
			NavigationState(selectedTab: .settings, settings: expected)
		)
	}

	@Test func routeSettingsInvalidSetting() async throws {
		try await assertRoute(
			"meshtastic:///settings/invalidSetting",
			NavigationState(selectedTab: .settings)
		)
	}

	// MARK: - navigateToNodeDetail

	@Test func navigateToNodeDetail() async {
		let router = await Router()
		await router.navigateToNodeDetail(nodeNum: 9876543210)
		let state = await router.navigationState
		#expect(state.selectedTab == .nodes)
		#expect(state.nodeListSelectedNodeNum == 9876543210)
	}

	@Test func navigateToNodeDetailClearsExistingPath() async {
		let router = await Router()
		await router.navigateToNodeDetail(nodeNum: 111)
		await router.navigateToNodeDetail(nodeNum: 222)
		let state = await router.navigationState
		#expect(state.nodeListSelectedNodeNum == 222)
		let selected = await router.selectedNodeNum
		#expect(selected == 222)
	}

	// MARK: - popToRoot

	@Test func popToRootNodes() async {
		let router = await Router()
		await router.navigateToNodeDetail(nodeNum: 42)
		await router.popToRoot(tab: .nodes)
		let selected = await router.selectedNodeNum
		#expect(selected == nil)
		let state = await router.navigationState
		#expect(state.nodeListSelectedNodeNum == nil)
	}

	@Test func popToRootMessages() async {
		let router = await Router()
		let url = URL(string: "meshtastic:///messages?channelId=1")!
		await router.route(url: url)
		let msgBefore = await router.messagesState
		#expect(msgBefore != nil)
		await router.popToRoot(tab: .messages)
		let msgAfter = await router.messagesState
		#expect(msgAfter == nil)
	}

	@Test func popToRootMap() async {
		let router = await Router()
		let url = URL(string: "meshtastic:///map?nodenum=99")!
		await router.route(url: url)
		let mapBefore = await router.mapState
		#expect(mapBefore != nil)
		await router.popToRoot(tab: .map)
		let mapAfter = await router.mapState
		#expect(mapAfter == nil)
	}

	@Test func popToRootSettings() async {
		let router = await Router()
		let url = URL(string: "meshtastic:///settings/about")!
		await router.route(url: url)
		await router.popToRoot(tab: .settings)
		let pathCount = await router.settingsPath.count
		#expect(pathCount == 0)
		let state = await router.navigationState
		#expect(state.settings == nil)
	}

	// MARK: - Path Properties

	@Test func nodeSelectionDrivesNavigation() async {
		let router = await Router()
		await router.navigateToNodeDetail(nodeNum: 12345)
		let selected = await router.selectedNodeNum
		#expect(selected == 12345)
	}

	@Test func settingsPathDrivesNavigation() async throws {
		let router = await Router()
		let url = try #require(URL(string: "meshtastic:///settings/lora"))
		await router.route(url: url)
		let path = await router.settingsPath
		#expect(path == [.lora])
	}

	// MARK: - State Transitions

	@Test func routingToNewTabClearsPreviousState() async throws {
		let router = await Router()

		// First, route to messages with channel state
		let messagesURL = try #require(URL(string: "meshtastic:///messages?channelId=1&messageId=100"))
		await router.route(url: messagesURL)
		let messagesState = await router.navigationState
		#expect(messagesState.selectedTab == .messages)
		#expect(messagesState.messages != nil)

		// Then route to map — messages state should remain but tab changes
		let mapURL = try #require(URL(string: "meshtastic:///map?waypointId=42"))
		await router.route(url: mapURL)
		let mapState = await router.navigationState
		#expect(mapState.selectedTab == .map)
		#expect(mapState.map == .waypoint(42))
	}

	@Test func consecutiveRoutesUpdateState() async throws {
		let router = await Router()

		let nodesURL = try #require(URL(string: "meshtastic:///nodes?nodenum=111"))
		await router.route(url: nodesURL)
		let first = await router.navigationState
		#expect(first.selectedTab == .nodes)
		#expect(first.nodeListSelectedNodeNum == 111)

		let nodesURL2 = try #require(URL(string: "meshtastic:///nodes?nodenum=222"))
		await router.route(url: nodesURL2)
		let second = await router.navigationState
		#expect(second.selectedTab == .nodes)
		#expect(second.nodeListSelectedNodeNum == 222)
	}

	@Test func invalidSchemeDoesNotMutateExistingState() async throws {
		let initial = NavigationState(selectedTab: .map, map: .waypoint(99))
		let router = await Router(navigationState: initial)
		let badURL = try #require(URL(string: "https:///messages"))
		await router.route(url: badURL)
		let state = await router.navigationState
		#expect(state == initial)
	}

	// MARK: - Helpers

	private func assertRoute(
		_ urlString: String,
		_ destination: NavigationState
	) async throws {
		let router = await Router()
		let url = try #require(URL(string: urlString))
		await router.route(url: url)
		let state = await router.navigationState
		#expect(state == destination)
	}
}

// MARK: - One router per window (feature 022, D-19, T308)

@MainActor
@Suite("Window routers")
struct WindowRoutersTests {
	private let windowA = RadioWindow(deviceId: UUID())
	private let windowB = RadioWindow(deviceId: UUID())

	// The windows' radios, in the order they opened: A's then B's.
	private let radiosAB: [Int64?] = [0x0A, 0x0B]

	@Test("A direct message goes to the window of the radio that received it")
	func directMessageGoesToItsRadio() {
		#expect(WindowRouters.choose(windows: radiosAB, radio: 0x0B, channelRadios: nil, lastActive: 0) == 1)
		#expect(WindowRouters.choose(windows: radiosAB, radio: 0x0A, channelRadios: nil, lastActive: 1) == 0)
	}

	@Test("A channel message goes to the first window, in the order they opened, whose radio has the channel")
	func channelMessageGoesToTheFirstWindowWithIt() {
		let radiosBA: [Int64?] = [0x0B, 0x0A]
		#expect(WindowRouters.choose(windows: radiosBA, radio: 0x0A, channelRadios: [0x0A, 0x0B], lastActive: 1) == 0)
		#expect(WindowRouters.choose(windows: radiosBA, radio: 0x0A, channelRadios: [0x0A], lastActive: 0) == 1)
	}

	@Test("With no window for its radio, a link goes to the window last used, then the first")
	func fallsBackToTheLastWindow() {
		#expect(WindowRouters.choose(windows: radiosAB, radio: 0x0C, channelRadios: nil, lastActive: 1) == 1)
		#expect(WindowRouters.choose(windows: radiosAB, radio: nil, channelRadios: nil, lastActive: nil) == 0)
		#expect(WindowRouters.choose(windows: [], radio: 0x0A, channelRadios: nil, lastActive: nil) == nil)
	}

	@Test("Of several windows on the link's radio, the one the user was last in takes it (T462)")
	func sameRadioPrefersTheLastActive() {
		let radios: [Int64?] = [0x0B, 0x0A, 0x0A]
		#expect(WindowRouters.choose(windows: radios, radio: 0x0A, channelRadios: nil, lastActive: 2) == 2)
		#expect(WindowRouters.choose(windows: radios, radio: 0x0A, channelRadios: [0x0A, 0x0B], lastActive: 2) == 0, "a window of another radio that has the channel opened first (W-05)")
		#expect(WindowRouters.choose(windows: radios, radio: 0x0A, channelRadios: [0x0A], lastActive: 2) == 2)
		#expect(WindowRouters.choose(windows: radios, radio: 0x0A, channelRadios: nil, lastActive: 0) == 1, "the last active window shows another radio")
	}

	@Test("iPad windows on the same radio: links go to the window the user was last in, not the first to open (T462)")
	func sameRadioWindowsFollowTheLastActive() throws {
		let registry = WindowRouters()
		let manager = AccessoryManager(transports: [])
		manager.activeDeviceNum = 10
		let first = Router()
		let second = Router()
		registry.register(.firstRadio, router: first)
		registry.register(.firstRadio, router: second)

		// A window that just opened is the one the user is in.
		let message = try #require(URL(string: "meshtastic:///messages?userNum=123&radio=10"))
		registry.route(url: message, manager: manager)
		#expect(second.selectedTab == .messages)
		#expect(first.selectedTab != .messages)

		// A Control Center control names no radio.
		registry.activated(first)
		let settings = try #require(URL(string: "meshtastic:///settings/lora"))
		registry.route(url: settings, manager: manager)
		#expect(first.selectedTab == .settings)
		#expect(second.selectedTab == .messages)

		// The other window's view coming back after a store reset isn't taken for a new window.
		registry.unregister(router: second)
		registry.register(.firstRadio, router: second)
		#expect(registry.router(for: message, manager: manager) === first)
		let nodes = try #require(URL(string: "meshtastic:///nodes?nodenum=111"))
		registry.route(url: nodes, manager: manager)
		#expect(first.selectedTab == .nodes)
		#expect(second.selectedTab == .messages)

		// Closed: the window still open takes it.
		registry.unregister(router: first)
		#expect(registry.router(for: message, manager: manager) === second)
	}

	@Test("A notice about one radio picks one window: that radio's, else the one the user was last in (T462)")
	func noticeGoesToOneWindow() {
		let registry = WindowRouters()
		let manager = AccessoryManager(transports: [])
		let radioA = UUID()
		let radioB = UUID()
		manager.knownNodeNums[radioA] = 0x0A
		manager.knownNodeNums[radioB] = 0x0B
		let windowOfA = Router()
		let windowOfB = Router()
		registry.register(RadioWindow(deviceId: radioA), router: windowOfA)
		registry.register(RadioWindow(deviceId: radioB), router: windowOfB)
		#expect(registry.router(forRadio: 0x0A, manager: manager) === windowOfA)
		#expect(registry.router(forRadio: 0x0B, manager: manager) === windowOfB)
		registry.activated(windowOfA)
		#expect(registry.router(forRadio: 0x0C, manager: manager) === windowOfA, "no window of its radio")
		#expect(registry.router(forRadio: nil, manager: manager) === windowOfA)
	}

	@Test("A link about a radio with no window open opens its window, and goes there once it's open")
	func opensTheRadiosWindow() throws {
		let registry = WindowRouters()
		let manager = AccessoryManager(transports: [])
		let radioB = UUID()
		manager.knownNodeNums[radioB] = 456
		let shown = Router()
		registry.register(windowA, router: shown)
		var opened: [RadioWindow] = []
		registry.openWindowHandler = { opened.append($0) }
		let url = try #require(URL(string: "meshtastic:///messages?userNum=123&radio=456"))

		registry.route(url: url, manager: manager)
		#expect(opened == [RadioWindow(deviceId: radioB, nodeNum: 456)], "B's window opens (W-05)")
		#expect(opened.map(\.deviceId) == [radioB])
		#expect(shown.selectedTab != .messages, "A's window isn't moved")
		#expect(registry.pendingLinks[RadioWindow(deviceId: radioB, nodeNum: 456)] == url)

		// B's window, as it opens: the one it had, opened for another device it's known by (W-03).
		let bRouter = Router()
		registry.register(RadioWindow(deviceId: UUID(), nodeNum: 456), router: bRouter)
		#expect(bRouter.selectedTab == .messages)
		#expect(registry.pendingLinks.isEmpty)
	}

	@Test("On the Mac, a link about no radio with no window open opens a connected radio's window")
	func radiolessLinkOpensAWindow() throws {
		let registry = WindowRouters()
		let manager = AccessoryManager(transports: [])
		var opened: [RadioWindow] = []
		registry.openWindowHandler = { opened.append($0) }
		let url = try #require(URL(string: "meshtastic:///settings/debugLogs"))

		registry.route(url: url, manager: manager)
		#expect(opened.isEmpty, "nothing connected: no window to show it in")

		let device = Device(id: UUID(), name: "A", transportType: .tcp, identifier: "a.local:4403")
		manager.activeConnection = RadioSession(device: device, connection: ScriptedRadio(nodeNum: 0x1234))
		registry.route(url: url, manager: manager)
		#expect(opened == [RadioWindow(deviceId: device.id)])
		#expect(registry.pendingLinks[RadioWindow(deviceId: device.id)] == url)
	}

	@Test("Windows register and leave; with one open, every link uses its router")
	func registry() throws {
		let registry = WindowRouters()
		#expect(registry.allRouters.isEmpty)
		let first = Router()
		registry.register(.firstRadio, router: first)
		let url = try #require(URL(string: "meshtastic:///messages?userNum=123&radio=456"))
		#expect(registry.router(for: url, manager: AccessoryManager(transports: [])) === first)
		let second = Router()
		registry.register(windowB, router: second)
		#expect(registry.allRouters.count == 2)
		registry.unregister(router: first)
		#expect(registry.allRouters.map(ObjectIdentifier.init) == [ObjectIdentifier(second)])
	}

	@Test("A link with no window open waits for the first window, and goes there once")
	func linkWaitsForAWindow() throws {
		let registry = WindowRouters()
		let manager = AccessoryManager(transports: [])
		let url = try #require(URL(string: "meshtastic:///settings/lora"))

		registry.route(url: url, manager: manager)
		#expect(registry.heldLink == url)
		#expect(registry.router(for: url, manager: manager) == nil)

		let first = Router()
		registry.register(.firstRadio, router: first)
		#expect(first.selectedTab == .settings)
		#expect(registry.heldLink == nil)

		let second = Router()
		registry.register(windowB, router: second)
		#expect(second.selectedTab != .settings, "the link went to one window")
	}

	@Test("On the Mac, a connect link with no radio window open is asked about in the Connect window, once (T462)")
	func connectLinkGoesToTheConnectWindow() throws {
		let registry = WindowRouters()
		let manager = AccessoryManager(transports: [])
		var opened: [RadioWindow] = []
		registry.openWindowHandler = { opened.append($0) }
		let url = try #require(URL(string: "meshtastic://meshtastic/connections?address=t10.0.0.5"))

		// It came before the Connect window appeared: the Connect window takes it.
		registry.route(url: url, manager: manager)
		#expect(registry.heldLink == url)
		let connect = Router()
		let token = registry.registerConnectWindow(connect)
		#expect(connect.connectLinkRequest?.displayAddress == "10.0.0.5:4403")
		#expect(registry.heldLink == nil)

		// The next radio window to open doesn't ask again.
		let radioRouter = Router()
		registry.register(windowA, router: radioRouter)
		#expect(radioRouter.connectLinkRequest == nil)
		registry.unregister(router: radioRouter)

		// With the Connect window open, it goes there rather than opening a connected radio's window.
		connect.connectLinkRequest = nil
		let device = Device(id: UUID(), name: "A", transportType: .tcp, identifier: "a.local:4403")
		manager.activeConnection = RadioSession(device: device, connection: ScriptedRadio(nodeNum: 0x1234))
		registry.route(url: url, manager: manager)
		#expect(connect.connectLinkRequest?.displayAddress == "10.0.0.5:4403")
		#expect(opened.isEmpty)

		registry.unregisterConnectWindow(token)
		connect.connectLinkRequest = nil
		registry.route(url: url, manager: manager)
		#expect(connect.connectLinkRequest == nil, "a closed Connect window gets nothing")
		#expect(opened == [RadioWindow(deviceId: device.id)])
	}

	@Test("The Connect window takes only connect links, and only with no radio window open (T462)")
	func connectWindowTakesOnlyConnectLinks() throws {
		let registry = WindowRouters()
		let manager = AccessoryManager(transports: [])
		let connect = Router()
		registry.registerConnectWindow(connect)
		let settings = try #require(URL(string: "meshtastic:///settings/lora"))
		registry.route(url: settings, manager: manager)
		#expect(connect.selectedTab != .settings)
		#expect(registry.heldLink == settings, "it waits for a radio window")

		let radioRouter = Router()
		registry.register(windowA, router: radioRouter)
		#expect(radioRouter.selectedTab == .settings)
		let link = try #require(URL(string: "meshtastic:///connections?address=t10.0.0.5:4403"))
		registry.route(url: link, manager: manager)
		#expect(radioRouter.connectLinkRequest != nil, "with a radio window open, that window asks, as before")
		#expect(connect.connectLinkRequest == nil)
	}
}

// MARK: - Radio windows on the Mac (feature 022, D-19, T310)

@MainActor
@Suite("Radio window tracker")
struct RadioWindowTrackerTests {
	/// A window opened for a device whose radio isn't known.
	private func window(_ deviceId: UUID) -> RadioWindow { RadioWindow(deviceId: deviceId) }

	@Test("With every window closed, the Dock brings back the radio window closed last while its radio is connected, else the first connected one (W-16)")
	func reopensTheWindowClosedLast() {
		let tracker = RadioWindowTracker()
		let a = UUID(), b = UUID()
		#expect(tracker.windowToReopen(connected: []) == nil, "none connected: the Connect window")
		tracker.windowAppeared(window(a))
		tracker.windowAppeared(window(b))
		#expect(tracker.windowToReopen(connected: [a, b]) == nil, "a radio window is on screen")
		tracker.windowDisappeared(window(b))
		tracker.windowDisappeared(window(a))
		#expect(tracker.windowToReopen(connected: [b, a]) == window(a), "the one closed last")
		#expect(tracker.windowToReopen(connected: [b]) == window(b), "the one closed last isn't connected: the first that is")
	}

	@Test("A window that closed because its radio was removed isn't the one the Dock brings back")
	func removedWindowIsNotReopened() {
		let tracker = RadioWindowTracker()
		let a = UUID(), b = UUID()
		tracker.windowAppeared(window(a))
		tracker.windowAppeared(window(b))
		tracker.windowDisappeared(window(a))
		_ = tracker.closesLastWindow(window(b), connectWindows: 0)
		tracker.windowDisappeared(window(b))
		#expect(tracker.windowToReopen(connected: [b, a]) == window(a))
	}

	@Test("The Connect window is asked for once, by Radios › Add Radio… or for a radio choice (W-16, review V50-2)")
	func connectWindowRequestedOnce() {
		let tracker = RadioWindowTracker()
		#expect(tracker.takeConnectWindowRequest() == nil)
		tracker.requestConnectWindow()
		#expect(tracker.hasConnectWindowRequest)
		#expect(tracker.takeConnectWindowRequest() == .addRadio)
		#expect(tracker.takeConnectWindowRequest() == nil, "the next opening, from the Dock, isn't asked for")
		tracker.requestConnectWindow(.radioChoice)
		#expect(tracker.takeConnectWindowRequest() == .radioChoice)
		#expect(!tracker.hasConnectWindowRequest)
	}

	@Test("Removing the last open window's radio opens the window closed last while it's connected, whatever's on screen (review V50-1)")
	func reopenCandidateIgnoresTheClosingWindow() {
		let tracker = RadioWindowTracker()
		let a = UUID(), b = UUID(), c = UUID()
		tracker.windowAppeared(window(a))
		tracker.windowAppeared(window(b))
		tracker.windowDisappeared(window(a))
		// b's window, the last one open, is closing as b is removed.
		#expect(tracker.windowToReopen(connected: [c, a]) == nil, "b's window is still on screen")
		#expect(tracker.reopenCandidate(connected: [c, a]) == window(a), "the one closed last")
		#expect(tracker.reopenCandidate(connected: [c]) == window(c))
		#expect(tracker.reopenCandidate(connected: []) == nil, "none connected: the Connect window")
	}

	@Test("A radio's window opens once when it connects, and again only after the user disconnects it")
	func opensOnce() {
		let tracker = RadioWindowTracker()
		let a = UUID(), b = UUID()
		#expect(tracker.toOpen(connected: [a]) == [window(a)])
		#expect(tracker.toOpen(connected: [a]).isEmpty, "closing the window only hid it (W-01)")
		#expect(tracker.toOpen(connected: [a, b]) == [window(b)])
		// Dropped and back: its window is still open or hidden, so nothing opens.
		#expect(tracker.toOpen(connected: [b]).isEmpty)
		#expect(tracker.toOpen(connected: [a, b]).isEmpty)
		// Disconnected by the user (W-02): its window opens the next time it connects.
		tracker.forgetOnceGone(a, connected: [b])
		#expect(tracker.toOpen(connected: [a, b]) == [window(a)])
	}

	@Test("A radio the user disconnects is forgotten once it has gone, so its window doesn't open again while it disconnects")
	func forgetOnceGone() {
		let tracker = RadioWindowTracker()
		let a = UUID(), b = UUID(), c = UUID()
		#expect(tracker.toOpen(connected: [a, b]) == RadioWindowTracker.inOrder([window(a), window(b)]))
		// Told before its link closes (review V28-1); another radio connecting meanwhile.
		tracker.forgetOnceGone(a, connected: [a, b])
		#expect(tracker.toOpen(connected: [a, b, c]) == [window(c)], "not opened again while it's still connected")
		// Gone, then back: its window opens again.
		#expect(tracker.toOpen(connected: [b, c]).isEmpty)
		#expect(tracker.toOpen(connected: [a, b, c]) == [window(a)])
		// Told once it's gone already (a radio still connecting): forgotten straight away.
		tracker.forgetOnceGone(a, connected: [b, c])
		#expect(tracker.toOpen(connected: [a, b, c]) == [window(a)])
	}

	@Test("The last window closing because its radio was removed opens the Connect window, once when several close together (T393)")
	func lastWindowClosing() {
		let tracker = RadioWindowTracker()
		let a = window(UUID()), b = window(UUID())
		tracker.windowAppeared(a)
		tracker.windowAppeared(b)
		// Clear App Data with two radio windows: told one after the other, before either has gone.
		#expect(!tracker.closesLastWindow(a, connectWindows: 0), "B's window is still open")
		#expect(tracker.closesLastWindow(b, connectWindows: 0), "the last one told, with A's closing")
		tracker.windowDisappeared(a)
		tracker.windowDisappeared(b)

		// The Connect window is open: nothing more opens.
		tracker.windowAppeared(a)
		#expect(!tracker.closesLastWindow(a, connectWindows: 1))
		tracker.windowDisappeared(a)

		// A window closed by hand is hidden (W-01), so it doesn't count as open.
		tracker.windowAppeared(a)
		tracker.windowAppeared(b)
		tracker.windowDisappeared(b)
		#expect(tracker.closesLastWindow(a, connectWindows: 0))
		tracker.windowDisappeared(a)

		// A window that closed and opened again isn't still counted as closing.
		tracker.windowAppeared(a)
		tracker.windowAppeared(b)
		#expect(!tracker.closesLastWindow(a, connectWindows: 0))
		tracker.windowDisappeared(a)
		tracker.windowAppeared(a)
		#expect(!tracker.closesLastWindow(b, connectWindows: 0), "A's window is open again")
	}

	@Test("A store reset swapping a window's view keeps the window counted (review V33-1)")
	func viewSwapKeepsTheWindow() {
		let tracker = RadioWindowTracker()
		let a = window(UUID()), b = window(UUID())
		// A's view swapped under `.id(databaseResetID)`: the new one appears before the old one goes.
		tracker.windowAppeared(a)
		tracker.windowAppeared(a)
		tracker.windowDisappeared(a)
		#expect(tracker.shownWindows == [a])
		tracker.windowAppeared(b)
		#expect(!tracker.closesLastWindow(b, connectWindows: 0), "A's window is still open")
		tracker.windowDisappeared(b)

		// Clear App Data with two windows: both views swap, then both are told.
		tracker.windowAppeared(b)
		for window in [a, b] {
			tracker.windowAppeared(window)
			tracker.windowDisappeared(window)
		}
		#expect(!tracker.closesLastWindow(a, connectWindows: 0), "B's window is still open")
		#expect(tracker.closesLastWindow(b, connectWindows: 0), "one Connect window, from the last one told")
		tracker.windowDisappeared(a)
		tracker.windowDisappeared(b)
		#expect(tracker.shownWindows.isEmpty)

		// A closing window whose view swaps is still closing.
		tracker.windowAppeared(a)
		tracker.windowAppeared(b)
		#expect(!tracker.closesLastWindow(a, connectWindows: 0))
		tracker.windowAppeared(a)
		tracker.windowDisappeared(a)
		#expect(tracker.closesLastWindow(b, connectWindows: 0), "A's window is still closing")
	}

	@Test("A radio connecting on another device brings its window to the front rather than opening a second one (W-03)")
	func radioOnAnotherDeviceKeepsItsWindow() {
		let tracker = RadioWindowTracker()
		let serial = UUID(), ble = UUID(), other = UUID()
		var nodeNums: [UUID: Int64] = [serial: 0x0A]
		let radioWindow = RadioWindow(deviceId: serial, nodeNum: 0x0A)
		#expect(tracker.toOpen(connected: [serial], nodeNums: nodeNums) == [radioWindow])
		tracker.windowAppeared(radioWindow)

		// Unplugged, then connected over Bluetooth: its node number is known by the time it counts as connected.
		#expect(tracker.toOpen(connected: [], nodeNums: nodeNums).isEmpty)
		nodeNums[ble] = 0x0A
		let reopened = tracker.toOpen(connected: [ble], nodeNums: nodeNums)
		#expect(reopened.map(\.deviceId) == [serial], "its window, to the front")
		#expect(tracker.toOpen(connected: [ble], nodeNums: nodeNums).isEmpty)
		#expect(tracker.hasWindowShown(for: ble, nodeNums: nodeNums))

		// Another radio still gets its own.
		nodeNums[other] = 0x0B
		#expect(tracker.toOpen(connected: [ble, other], nodeNums: nodeNums) == [RadioWindow(deviceId: other, nodeNum: 0x0B)])

		// Its window closed by hand: Open makes one for the device it's on.
		tracker.windowDisappeared(radioWindow)
		#expect(!tracker.hasWindowShown(for: ble, nodeNums: nodeNums))
		#expect(tracker.window(for: ble, nodeNums: nodeNums)?.deviceId == ble)
	}

	@Test("Another radio plugged into a radio's old serial port gets a window of its own, and never that radio's (W-03)")
	func anotherRadioOnTheOldPortGetsItsOwnWindow() {
		let tracker = RadioWindowTracker()
		let serial = UUID(), ble = UUID()
		// R's window was opened over serial before its number was known, and learned it since.
		let rWindow = window(serial)
		tracker.windowAppeared(rWindow)
		tracker.windowKnowsRadio(rWindow, radio: 0x0A)
		#expect(tracker.toOpen(connected: [ble], nodeNums: [ble: 0x0A]) == [rWindow], "R over Bluetooth: its window, to the front")

		// Q on the same port.
		let opened = tracker.toOpen(connected: [ble, serial], nodeNums: [ble: 0x0A, serial: 0x0B])
		#expect(opened == [RadioWindow(deviceId: serial, nodeNum: 0x0B)])
		#expect(opened.first != rWindow, "a window of its own, not R's")
		#expect(tracker.window(for: serial, radio: 0x0B) != rWindow)
		#expect(tracker.window(for: ble, radio: 0x0A) == rWindow)
	}

	@Test("A window opened before its radio was known is that radio's once it is, and its value stays the same")
	func windowLearnsItsRadio() {
		let tracker = RadioWindowTracker()
		let device = UUID(), other = UUID()
		let opened = window(device)
		tracker.windowAppeared(opened)
		#expect(tracker.window(for: device, radio: nil) == opened, "not known yet: the one opened for its device")
		tracker.windowKnowsRadio(opened, radio: 0x0A)
		tracker.windowKnowsRadio(opened, radio: 0x0B)
		#expect(tracker.radio(of: opened) == 0x0A, "learned once, never changed")
		#expect(tracker.window(for: other, radio: 0x0A) == opened, "the same radio on another device")
		#expect(tracker.shownRadios == [0x0A])
		tracker.windowDisappeared(opened)
		#expect(tracker.lastClosed == RadioWindow(deviceId: device, nodeNum: 0x0A), "brought back by its radio")
	}

	@Test("A radio that reports a new node number after a firmware update keeps its window, and no second one opens (W-03)")
	func renumberedRadioKeepsItsWindow() {
		let tracker = RadioWindowTracker()
		let ble = UUID(), serial = UUID()
		let rWindow = RadioWindow(deviceId: ble, nodeNum: 0x0A)
		#expect(tracker.toOpen(connected: [ble], nodeNums: [ble: 0x0A]) == [rWindow])
		tracker.windowAppeared(rWindow, radio: 0x0A)

		// Released for the update, then back: at its MyInfo it reports 0x1A, before it counts as connected.
		#expect(tracker.toOpen(connected: [], nodeNums: [ble: 0x0A]).isEmpty)
		tracker.radioRenumbered(from: 0x0A, to: 0x1A)
		#expect(tracker.toOpen(connected: [ble], nodeNums: [ble: 0x1A]).isEmpty, "its window is there already")
		#expect(tracker.radio(of: rWindow) == 0x1A)
		#expect(tracker.window(for: serial, radio: 0x1A) == rWindow, "on any device it's known by")
		#expect(tracker.shownRadios == [0x1A])

		// Disconnected by the user before, so its window opens when it's back: the one it has.
		tracker.forgetOnceGone(ble, connected: [], nodeNums: [ble: 0x1A])
		tracker.radioRenumbered(from: 0x1A, to: 0x2A)
		#expect(tracker.toOpen(connected: [ble], nodeNums: [ble: 0x2A]) == [rWindow])
		tracker.windowDisappeared(rWindow)
		#expect(tracker.lastClosed == RadioWindow(deviceId: ble, nodeNum: 0x2A), "brought back by its new number")
	}

	@Test("A window restored with its radio's new number kept with it is that radio's window")
	func restoredWindowKeepsTheRenumberedRadio() {
		let tracker = RadioWindowTracker()
		let ble = UUID()
		let restored = RadioWindow(deviceId: ble, nodeNum: 0x0A)
		tracker.windowAppeared(restored, radio: 0x1A)
		#expect(tracker.radio(of: restored) == 0x1A)
		#expect(tracker.toOpen(connected: [ble], nodeNums: [ble: 0x1A]) == [restored], "to the front, not a second one")
	}

	@Test("Opening a device whose radio hasn't reported its number never brings another radio's window, opened for that device, to the front (W-03)")
	func openingAConnectingDeviceIsNotAnotherRadiosWindow() {
		let tracker = RadioWindowTracker()
		let serial = UUID()
		// R's window, opened over serial before its number was known; R is elsewhere and Q connects on the port.
		let rWindow = window(serial)
		tracker.windowAppeared(rWindow)
		tracker.windowKnowsRadio(rWindow, radio: 0x0A)
		#expect(tracker.window(for: serial, radio: nil) == nil, "a new one would be R's")
		#expect(tracker.hasWindowShown(for: serial, nodeNums: [:]), "nothing to open from the Window menu yet")
		#expect(tracker.toOpen(connected: [serial], nodeNums: [:]).isEmpty)
		#expect(tracker.toOpen(connected: [serial], nodeNums: [serial: 0x0B]) == [RadioWindow(deviceId: serial, nodeNum: 0x0B)], "Q's own, once it's known")
	}

	@Test("The user's Disconnect forgets every device the radio is known by, so its window opens again whichever way it comes back")
	func disconnectForgetsTheRadiosOtherDevices() {
		let tracker = RadioWindowTracker()
		let serial = UUID(), ble = UUID()
		let nodeNums: [UUID: Int64] = [serial: 0x0A, ble: 0x0A]
		#expect(tracker.toOpen(connected: [serial], nodeNums: nodeNums).count == 1)
		// Unplugged, then over Bluetooth, then disconnected by the user.
		#expect(tracker.toOpen(connected: [ble], nodeNums: nodeNums).count == 1, "no window of it on screen")
		tracker.forgetOnceGone(ble, connected: [ble], nodeNums: nodeNums)
		#expect(tracker.toOpen(connected: [], nodeNums: nodeNums).isEmpty)
		#expect(tracker.toOpen(connected: [serial], nodeNums: nodeNums).count == 1, "back over serial")
	}

	@Test("Removing a radio forgets it by number, not another radio on a device it was known by")
	func removalForgetsByRadio() {
		let tracker = RadioWindowTracker()
		let serial = UUID(), ble = UUID()
		_ = tracker.toOpen(connected: [ble, serial], nodeNums: [ble: 0x0A, serial: 0x0B])
		tracker.forget(radio: 0x0A, deviceIds: [ble, serial])
		#expect(tracker.toOpen(connected: [ble, serial], nodeNums: [ble: 0x0A, serial: 0x0B]).map(\.nodeNum) == [0x0A], "Q on the serial port stays opened")
	}

	@Test("The Dock brings back the window closed last while its radio is connected on another device (W-16, W-03)")
	func reopensTheWindowOfARadioOnAnotherDevice() {
		let tracker = RadioWindowTracker()
		let serial = UUID(), ble = UUID(), other = UUID()
		let nodeNums: [UUID: Int64] = [serial: 0x0A, ble: 0x0A, other: 0x0B]
		let rWindow = RadioWindow(deviceId: serial, nodeNum: 0x0A)
		let otherWindow = RadioWindow(deviceId: other, nodeNum: 0x0B)
		tracker.windowAppeared(otherWindow)
		tracker.windowAppeared(rWindow)
		tracker.windowDisappeared(otherWindow)
		tracker.windowDisappeared(rWindow)
		#expect(tracker.windowToReopen(connected: [other, ble], nodeNums: nodeNums)?.deviceId == serial)
		#expect(tracker.reopenCandidate(connected: [other, ble], nodeNums: nodeNums) == rWindow)
		#expect(tracker.windowToReopen(connected: [other], nodeNums: nodeNums) == otherWindow)
		#expect(tracker.windowToReopen(connected: [serial], nodeNums: [serial: 0x0B]) == RadioWindow(deviceId: serial, nodeNum: 0x0B), "another radio on its old port: that radio's window")
	}
}

// MARK: - A radio's window (W-03)

@Suite("A radio's window")
struct RadioWindowValueTests {
	@Test("A window is its radio's once it names it, whatever device it was opened for, else its device's")
	func sameWindow() {
		let serial = UUID(), ble = UUID()
		#expect(RadioWindow(deviceId: serial, nodeNum: 0x0A) == RadioWindow(deviceId: ble, nodeNum: 0x0A))
		#expect(Set([RadioWindow(deviceId: serial, nodeNum: 0x0A), RadioWindow(deviceId: ble, nodeNum: 0x0A)]).count == 1)
		#expect(RadioWindow(deviceId: serial, nodeNum: 0x0A) != RadioWindow(deviceId: serial, nodeNum: 0x0B), "another radio on the same port")
		#expect(RadioWindow(deviceId: serial) == RadioWindow(deviceId: serial))
		#expect(RadioWindow(deviceId: serial) != RadioWindow(deviceId: serial, nodeNum: 0x0A))
		#expect(RadioWindow.firstRadio == RadioWindow(deviceId: nil))
	}

	@Test("A radio's saved number follows its renumbers, also back to an old one, and other radios' numbers stay")
	func savedNumbersFollowRenumbers() throws {
		let name = "RadioRenumbers-\(UUID().uuidString)"
		let store = try #require(UserDefaults(suiteName: name))
		defer { store.removePersistentDomain(forName: name) }
		#expect(RadioRenumbers.current(0x0A, store: store) == 0x0A)
		RadioRenumbers.note(from: 0x0A, to: 0x1A, store: store)
		#expect(RadioRenumbers.current(0x0A, store: store) == 0x1A)
		#expect(RadioRenumbers.current(0x1A, store: store) == 0x1A)
		#expect(RadioRenumbers.current(0x0B, store: store) == 0x0B)
		// Back to its old number (a firmware downgrade), then up again.
		RadioRenumbers.note(from: 0x1A, to: 0x0A, store: store)
		#expect(RadioRenumbers.current(0x1A, store: store) == 0x0A)
		#expect(RadioRenumbers.current(0x0A, store: store) == 0x0A)
		RadioRenumbers.note(from: 0x0A, to: 0x1A, store: store)
		#expect(RadioRenumbers.current(0x0A, store: store) == 0x1A)
		#expect(RadioRenumbers.current(0x1A, store: store) == 0x1A)
	}

	@Test("A renumber record goes with its radio: when it's removed or forgotten, when a radio reports the old number again, and with Clear App Data")
	func renumberRecordsGoWithTheirRadio() throws {
		let name = "RadioRenumbers-\(UUID().uuidString)"
		let store = try #require(UserDefaults(suiteName: name))
		defer { store.removePersistentDomain(forName: name) }
		RadioRenumbers.note(from: 0x0A, to: 0x1A, store: store)
		RadioRenumbers.note(from: 0x1A, to: 0x2A, store: store)
		RadioRenumbers.note(from: 0x0B, to: 0x1B, store: store)
		#expect(RadioRenumbers.current(0x0A, store: store) == 0x2A)

		// Removed, by the number it reports now: no number leads to it any more.
		RadioRenumbers.forget(0x2A, store: store)
		#expect(RadioRenumbers.current(0x0A, store: store) == 0x0A, "back on older firmware, it's a radio of its own")
		#expect(RadioRenumbers.current(0x1A, store: store) == 0x1A)
		#expect(RadioRenumbers.current(0x0B, store: store) == 0x1B, "another radio's stays")

		// A radio reporting a number is that number.
		RadioRenumbers.reported(0x0B, store: store)
		#expect(RadioRenumbers.current(0x0B, store: store) == 0x0B)

		RadioRenumbers.note(from: 0x0C, to: 0x1C, store: store)
		RadioRenumbers.forgetAll(store: store)
		#expect(RadioRenumbers.current(0x0C, store: store) == 0x0C)
	}

	@Test("A window restored from a build without the node number decodes with none, and one with it keeps it")
	func decodesOlderWindows() throws {
		let deviceId = UUID()
		let old = Data("{\"deviceId\":\"\(deviceId.uuidString)\"}".utf8)
		let decoded = try JSONDecoder().decode(RadioWindow.self, from: old)
		#expect(decoded.deviceId == deviceId)
		#expect(decoded.nodeNum == nil)
		let named = RadioWindow(deviceId: deviceId, nodeNum: 0x0A)
		let roundTrip = try JSONDecoder().decode(RadioWindow.self, from: JSONEncoder().encode(named))
		#expect(roundTrip.deviceId == deviceId)
		#expect(roundTrip.nodeNum == 0x0A)
		let firstRadio = try JSONDecoder().decode(RadioWindow.self, from: JSONEncoder().encode(RadioWindow.firstRadio))
		#expect(firstRadio.deviceId == nil && firstRadio.nodeNum == nil)
	}

	@Test("Removing a radio closes its windows by number, else by device, and not another radio's on the same device")
	func removalClosesTheRadiosWindows() {
		let serial = UUID(), ble = UUID()
		let removingR = RadioRemoval(nodeNum: 0x0A, deviceIds: [ble])
		#expect(removingR.closes(RadioWindow(deviceId: serial, nodeNum: 0x0A)), "R's window opened over serial")
		#expect(!removingR.closes(RadioWindow(deviceId: ble, nodeNum: 0x0B)))
		let removingQ = RadioRemoval(nodeNum: 0x0B, deviceIds: [serial])
		#expect(!removingQ.closes(RadioWindow(deviceId: serial, nodeNum: 0x0A)), "Q on R's old port: R's window stays")
		#expect(removingQ.closes(RadioWindow(deviceId: serial)), "a window that never learned its radio: by device")
		#expect(!removingQ.closes(.firstRadio))
	}
}

// MARK: - A radio on several devices (W-03)

@Suite("A radio known on several devices")
struct RadioDeviceIdsTests {
	private let serial = UUID(), ble = UUID(), tcp = UUID(), other = UUID()
	private var nodeNums: [UUID: Int64] { [serial: 0x0A, ble: 0x0A, tcp: 0x0A, other: 0x0B] }

	private func current(of deviceId: UUID, radio: Int64? = nil, connected: [UUID], connecting: [UUID] = [], first: UUID? = nil, nodeNums: [UUID: Int64]? = nil) -> UUID? {
		RadioDeviceIds.current(for: RadioWindow(deviceId: deviceId, nodeNum: radio), connected: connected, connecting: connecting, first: first, nodeNums: nodeNums ?? self.nodeNums)
	}

	@Test("A window opened for one device finds its radio on whichever device it's on now, by node number")
	func currentDevice() {
		#expect(current(of: serial, connected: [other, ble]) == ble)
		#expect(current(of: serial, connected: [ble, serial]) == serial, "its own device first")
		#expect(current(of: serial, connected: [ble], connecting: [serial]) == ble, "connected before connecting: a second link that will be refused")
		#expect(current(of: serial, connected: [other], connecting: [tcp]) == tcp)
		#expect(current(of: serial, connected: [other], first: ble) == ble, "off: the device whose state is the manager's, when it's this radio")
		#expect(current(of: serial, connected: [other], first: other) == serial, "another radio's")
		#expect(current(of: serial, connected: [other]) == serial)
		let unknown = UUID()
		#expect(current(of: unknown, connected: [ble, other]) == unknown, "no node number known for it yet")
	}

	@Test("A window that knows its radio never finds another radio on its device, as on a serial port another radio was plugged into (W-03)")
	func currentDeviceByTheWindowsRadio() {
		// R's window, opened over serial; R is on Bluetooth now and Q is on the port.
		var nums: [UUID: Int64] = [serial: 0x0B, ble: 0x0A]
		#expect(current(of: serial, radio: 0x0A, connected: [serial, ble], nodeNums: nums) == ble)
		#expect(current(of: serial, radio: 0x0A, connected: [serial], nodeNums: nums) == ble, "R off: its own other device, never Q's")
		nums[ble] = nil
		#expect(current(of: serial, radio: 0x0A, connected: [serial], nodeNums: nums) == nil, "no device known by R: none")
		// A device connecting whose radio hasn't reported its number isn't R's.
		#expect(current(of: serial, radio: 0x0A, connected: [], connecting: [serial], nodeNums: [ble: 0x0A]) == ble)
		#expect(current(of: serial, radio: 0x0A, connected: [], nodeNums: [ble: 0x0A]) == serial, "its own device, no radio's now and not connected")
	}

	private func target(listed: UUID, preferring preferred: [UUID] = [], connectable: Set<UUID>, byAddress: Set<UUID> = []) -> UUID? {
		RadioDeviceIds.connectTarget(for: 0x0A, preferring: [listed] + preferred, connectable: connectable, byAddress: byAddress, nodeNums: nodeNums)
	}

	@Test("A radio that's off connects through whichever of its devices can be connected now, the one it's listed by first")
	func connectTargetOfARadioThatsOff() {
		#expect(target(listed: serial, preferring: [ble], connectable: [serial, ble, tcp]) == serial, "its window's own device")
		#expect(target(listed: serial, preferring: [ble], connectable: [ble, tcp]) == ble, "unplugged: the one it last connected on")
		#expect(target(listed: serial, connectable: [tcp, other]) == tcp, "another it's known by")
		#expect(target(listed: serial, connectable: [other]) == nil, "never another radio's")
	}

	@Test("A serial port the radio is known by is its connect target only where it's the device the radio is listed by")
	func connectTargetSkipsAnotherSerialPort() {
		#expect(target(listed: ble, connectable: [serial], byAddress: [serial]) == nil, "another radio may be plugged in there now")
		#expect(target(listed: ble, preferring: [serial], connectable: [serial, tcp], byAddress: [serial]) == tcp)
		#expect(target(listed: serial, connectable: [serial, ble], byAddress: [serial]) == serial, "its own listed device")
	}
}
