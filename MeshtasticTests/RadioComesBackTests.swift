//
//  RadioComesBackTests.swift
//  MeshtasticTests
//
//  Feature 022, review V45: a radio that dropped comes back as `main`'s radio does, when discovery
//  sees it, and discovery goes on while it waits.
//

import Foundation
import SwiftData
import Testing
@testable import Meshtastic

/// Set once a task has ended.
@MainActor
private final class Ended {
	private(set) var isSet = false
	func set() { isSet = true }
}

@MainActor
@Suite("A radio coming back after a drop", .serialized, .timeLimit(.minutes(1)))
struct RadioComesBackTests {
	/// The first radio connected, and another alongside it. Radios other tests left remembered in
	/// the shared store aren't waited for.
	private func connectTwoRadios() async throws -> (manager: AccessoryManager, second: Device) {
		let firstNum = ConnectFlowSupport.uniqueNodeNum()
		let second = ConnectFlowSupport.device()
		let transport = ScriptedTransport(radio: ScriptedRadio(nodeNum: firstNum), radiosByIdentifier: [
			second.identifier: ScriptedRadio(nodeNum: firstNum &+ 0x100)
		])
		let manager = ConnectFlowSupport.makeManager(transport)
		try await manager.connect(to: ConnectFlowSupport.device())
		try await manager.connectAdditionalRadio(second)
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		manager.additionalRadioReconnects.removeAll()
		// Their ends run before the test goes on.
		try await Task.sleep(for: .milliseconds(50))
		return (manager, second)
	}

	private func cleanUp(_ manager: AccessoryManager, second: Device) async throws {
		manager.isSwitchingDevices = true
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		manager.stopDiscovery()
		await manager.disconnectAdditionalRadio(second.id, byUser: true)
		try await manager.disconnect()
	}

	@Test("A radio alongside that dropped connects when discovery sees it, not before")
	func connectsWhenSeen() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		defer { saved.restore() }
		let (manager, second) = try await connectTwoRadios()
		await manager.disconnectAdditionalRadio(second.id)
		manager.scheduleAdditionalRadioReconnect(second)
		try await Task.sleep(for: .milliseconds(300))
		#expect(manager.additionalRadios[second.id] == nil, "not seen: not connected")
		#expect(manager.connectAttempts[second.id] == nil, "nor tried")

		manager.radioSeen(second.id)
		try await ConnectFlowSupport.waitUntil { manager.additionalRadios[second.id] != nil && manager.connectAttempts[second.id] == nil }
		#expect(manager.additionalRadios[second.id] != nil)
		#expect(manager.additionalRadioReconnects[second.id] == nil, "its wait is over")
		try await cleanUp(manager, second: second)
	}

	@Test("A radio's wait ends when the radio connects as the first radio another way, rather than staying suspended")
	func waitEndsWhenConnectedAsFirst() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		defer { saved.restore() }
		let radio = ConnectFlowSupport.device()
		let manager = ConnectFlowSupport.makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: ConnectFlowSupport.uniqueNodeNum())))
		manager.scheduleAdditionalRadioReconnect(radio)
		let wait = try #require(manager.additionalRadioReconnects[radio.id])
		let ended = Ended()
		Task { await wait.value; ended.set() }

		// The user connects it, as the first radio, not through its wait.
		try await manager.connect(to: radio)
		try await ConnectFlowSupport.waitUntil { ended.isSet }
		#expect(ended.isSet, "its wait ended")
		#expect(manager.radioSightings[radio.id] == nil)
		try await manager.disconnect()
	}

	@Test("A new wait for a radio ends an earlier one left without its entry")
	func newWaitEndsAnOrphan() async throws {
		let manager = AccessoryManager(transports: [])
		let radio = ConnectFlowSupport.device()
		manager.scheduleAdditionalRadioReconnect(radio)
		let old = try #require(manager.additionalRadioReconnects[radio.id])
		manager.additionalRadioReconnects.removeValue(forKey: radio.id)
		let ended = Ended()
		Task { await old.value; ended.set() }

		manager.scheduleAdditionalRadioReconnect(radio)
		try await ConnectFlowSupport.waitUntil { ended.isSet }
		#expect(ended.isSet, "the earlier wait ended")
		#expect(manager.additionalRadioReconnects[radio.id] != nil, "the new one goes on")
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		manager.stopDiscovery()
	}

	@Test("After a launch the one window shows the radio that connected first until the one used last is back, then that one")
	func windowWaitsForTheRadioUsedLast() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		defer { saved.restore() }
		let (manager, second) = try await connectTwoRadios()
		// The radio used last is on its way back; the first radio is connected.
		await manager.disconnectAdditionalRadio(second.id)
		manager.scheduleAdditionalRadioReconnect(second)
		#expect(manager.oneWindowRadio(stored: nil, waitingFor: second.id) == .firstRadio, "the radio that connected, meanwhile")
		#expect(manager.oneWindowRadio(stored: second.id, waitingFor: second.id) == .firstRadio, "also when it was picked")
		#expect(manager.oneWindowRadio(stored: second.id, waitingFor: nil) == RadioWindow(deviceId: second.id), "a pick since: the picked radio, coming back")

		manager.radioSeen(second.id)
		try await ConnectFlowSupport.waitUntil { manager.additionalRadios[second.id] != nil && manager.connectAttempts[second.id] == nil }
		#expect(manager.oneWindowRadio(stored: second.id, waitingFor: second.id) == RadioWindow(deviceId: second.id), "back: shown")

		// One the user disconnected isn't coming back: it's shown off, as before (W-02).
		await manager.disconnectAdditionalRadio(second.id, byUser: true)
		#expect(!manager.isComingBack(second.id))
		#expect(manager.oneWindowRadio(stored: second.id, waitingFor: second.id) == RadioWindow(deviceId: second.id))
		try await cleanUp(manager, second: second)
	}

	@Test("While the window waits for the radio used last, the first radio dropping keeps its place in the window (D-19)")
	func waitKeepsTheDroppedFirstRadio() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		defer { saved.restore() }
		let (manager, alongside) = try await connectTwoRadios()
		// The radio used last is away and waited for.
		let away = ConnectFlowSupport.device()
		manager.scheduleAdditionalRadioReconnect(away)
		#expect(manager.oneWindowRadio(stored: nil, waitingFor: away.id) == .firstRadio)

		// The first radio drops, not by the user, to come back; the other stays connected.
		manager.isSwitchingDevices = false
		try await manager.closeConnection()
		#expect(manager.activeConnection == nil)
		#expect(manager.additionalRadios[alongside.id] != nil)
		#expect(manager.oneWindowRadio(stored: nil, waitingFor: away.id) == .firstRadio, "shown reconnecting, not replaced by the other")
		try await cleanUp(manager, second: alongside)
	}

	@Test("Discovery goes on while a radio waits to come back, and stops once it's back")
	func scanningWhileWaiting() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		defer { saved.restore() }
		let (manager, second) = try await connectTwoRadios()
		await manager.disconnectAdditionalRadio(second.id)
		manager.isSwitchingDevices = false
		manager.scheduleAdditionalRadioReconnect(second)
		#expect(manager.discoveryTask != nil, "started for it")
		manager.stopDiscoveryWhenUnneeded()
		#expect(manager.discoveryTask != nil, "it still waits")

		manager.radioSeen(second.id)
		try await ConnectFlowSupport.waitUntil { manager.additionalRadioReconnects[second.id] == nil && manager.connectAttempts[second.id] == nil }
		#expect(manager.additionalRadios[second.id] != nil)
		#expect(manager.discoveryTask == nil, "nothing waits any more")
		try await cleanUp(manager, second: second)
	}

	@Test("An off radio's row says what's happening: not seen yet while it waits, why its last connect failed, not connected once seen or when nothing brings it back, as with Automatically Connect off (T470, T472)")
	func offRadioRowSaysWhatsHappening() {
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer { UserDefaults.autoconnectOnDiscovery = autoconnect }
		UserDefaults.autoconnectOnDiscovery = true
		let manager = AccessoryManager(transports: [])
		manager.isSwitchingDevices = true
		let num = Int64(ConnectFlowSupport.uniqueNodeNum())
		var dropped = ConnectFlowSupport.device()
		dropped.num = num
		manager.knownNodeNums[dropped.id] = num
		let row = OfflineRadio(deviceId: dropped.id, nodeNum: num, name: "Dropped")
		#expect(manager.status(of: row) == .notConnected, "nothing brings it back: Not connected, with Connect")

		manager.scheduleAdditionalRadioReconnect(dropped)
		#expect(manager.status(of: row) == .notSeenYet, "waiting, and discovery doesn't see it: no Reconnecting…")
		#expect(manager.isComingBack(dropped.id))
		#expect(manager.radiosComingBack == [num])
		manager.devices = [dropped]
		#expect(manager.status(of: row) == .notConnected, "seen: its wait connects it")
		manager.devices = []
		manager.radioConnectErrors[dropped.id] = AccessoryError.connectionFailed("Out of range")
		#expect(manager.status(of: row) == .couldNotConnect(AccessoryError.connectionFailed("Out of range").localizedDescription))
		manager.radioConnectErrors[dropped.id] = nil

		// Off and on again with no suspension between: no other test runs meanwhile to see it off.
		UserDefaults.autoconnectOnDiscovery = false
		let statusWhileOff = manager.status(of: row)
		let radioReadsBack = manager.isBeingBroughtBack(num)
		let windowReadsBack = manager.isComingBack(dropped.id)
		let shownAsBack = manager.radiosComingBack
		UserDefaults.autoconnectOnDiscovery = true
		#expect(statusWhileOff == .notConnected, "its row reads Not connected, with Connect")
		#expect(!radioReadsBack)
		#expect(!windowReadsBack)
		#expect(shownAsBack.isEmpty)
		#expect(manager.additionalRadioReconnects[dropped.id] != nil, "its wait goes on")
		#expect(manager.status(of: row) == .notSeenYet, "on again, it waits to be seen")

		// A connect that's running lists it as connecting, from before it reaches the radio.
		manager.connectAttempts[dropped.id] = ConnectAttempt(device: dropped, isFirst: false)
		#expect(manager.connectingRadios.map(\.id) == [dropped.id])
		// The first radio between tries keeps its session with its attempt while its link is down:
		// still listed as connecting, with the try it's on.
		let firstAttempt = ConnectAttempt(device: dropped, isFirst: true)
		firstAttempt.session = RadioSession(device: dropped, connection: ScriptedRadio(nodeNum: UInt32(num)))
		manager.connectAttempts[dropped.id] = firstAttempt
		manager.updateState(.retrying(attempt: 2, maxAttempts: 2))
		#expect(manager.connectingRadios.map(\.id) == [dropped.id])
		#expect(manager.linkStatus(of: dropped.id).state == .retrying(attempt: 2, maxAttempts: 2))
		manager.connectAttempts[dropped.id] = nil
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
	}

	@Test("A connect of a radio clears why it last failed on every device it's known by, so its row doesn't read an older failure (T472)")
	func connectClearsTheRadiosOlderFailures() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		defer { saved.restore() }
		let num = ConnectFlowSupport.uniqueNodeNum()
		let manager = ConnectFlowSupport.makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: num)))
		let device = ConnectFlowSupport.device()
		// Its Bluetooth peripheral, say, where its last connect failed.
		let other = UUID()
		manager.knownNodeNums[device.id] = Int64(num)
		manager.knownNodeNums[other] = Int64(num)
		manager.radioConnectErrors[other] = AccessoryError.connectionFailed("Out of range")

		try await manager.connect(to: device)
		#expect(manager.radioConnectErrors[other] == nil)
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await manager.disconnect()
	}

	@Test("A radio that connects on one device ends its wait on another device it's known by at once, rather than at that device's next sighting, which kept discovery on (T472)")
	func connectingEndsTheRadiosOtherWaits() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		defer { saved.restore() }
		let num = ConnectFlowSupport.uniqueNodeNum()
		let manager = ConnectFlowSupport.makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: num)))
		let device = ConnectFlowSupport.device()
		var other = ConnectFlowSupport.device()
		other.num = Int64(num)
		manager.knownNodeNums[device.id] = Int64(num)
		manager.knownNodeNums[other.id] = Int64(num)
		manager.scheduleAdditionalRadioReconnect(other)
		#expect(manager.additionalRadioReconnects[other.id] != nil)

		try await manager.connect(to: device)
		#expect(manager.additionalRadioReconnects[other.id] == nil, "its wait on the other device ended")
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await manager.disconnect()
	}

	@Test("Connect reaches an off radio discovery doesn't list by its Bluetooth peripheral id, not by a serial port or TCP address (T472)")
	func connectReachesAnUnseenBluetoothRadio() {
		let manager = AccessoryManager(transports: [])
		let num = Int64(ConnectFlowSupport.uniqueNodeNum())
		let peripheral = UUID()
		manager.knownNodeNums[peripheral] = num
		manager.radioLastDeviceIds[num] = peripheral
		let row = OfflineRadio(deviceId: peripheral, nodeNum: num, name: "Unseen")
		#expect(manager.connectTarget(for: row) == nil, "discovery doesn't list it")

		manager.radioLastTransports[num] = .ble
		let target = manager.bluetoothTarget(for: row)
		#expect(target?.id == peripheral)
		#expect(target?.transportType == .ble)
		#expect(target?.identifier == peripheral.uuidString, "the id CoreBluetooth resolves without a scan")
		manager.radioLastTransports[num] = .serial
		#expect(manager.bluetoothTarget(for: row) == nil)
		manager.radioLastTransports[num] = .tcp
		#expect(manager.bluetoothTarget(for: row) == nil)
	}

	@Test("Automatically Connect turned on again connects a waiting radio that discovery lists, without waiting for its next sighting (T470)")
	func turningAutomaticConnectOnResumesTheWait() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let (manager, second) = try await connectTwoRadios()
		await manager.disconnectAdditionalRadio(second.id)
		manager.scheduleAdditionalRadioReconnect(second)
		try await Task.sleep(for: .milliseconds(100))
		// Listed while its wait was parked until a sighting, as when the setting was off.
		manager.devices = [second]
		try await Task.sleep(for: .milliseconds(200))
		#expect(manager.additionalRadios[second.id] == nil, "parked")

		manager.automaticConnectChanged()
		try await ConnectFlowSupport.waitUntil { manager.additionalRadios[second.id] != nil && manager.connectAttempts[second.id] == nil }
		#expect(manager.additionalRadios[second.id] != nil, "connected")
		try await cleanUp(manager, second: second)
	}

	@Test("A radio connected by hand while it waits to come back ends its wait, as one connected as the first radio does (T470)")
	func connectingByHandEndsTheWait() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		defer { saved.restore() }
		let (manager, second) = try await connectTwoRadios()
		await manager.disconnectAdditionalRadio(second.id)
		// Its wait is parked: discovery doesn't list it.
		manager.scheduleAdditionalRadioReconnect(second)

		try await manager.connectAdditionalRadio(second)
		#expect(manager.additionalRadios[second.id] != nil)
		#expect(manager.additionalRadioReconnects[second.id] == nil, "nothing is left waiting for a radio that's connected")
		#expect(manager.radioSightings[second.id] == nil)
		try await cleanUp(manager, second: second)
	}

	@Test("A wait parked while Automatically Connect was off, for a radio discovery lists, joins the first radio once that one has connected (T471)")
	func parkedWaitJoinsTheFirstRadio() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		defer { saved.restore() }
		let (manager, second) = try await connectTwoRadios()
		await manager.disconnectAdditionalRadio(second.id)
		manager.scheduleAdditionalRadioReconnect(second)
		try await Task.sleep(for: .milliseconds(100))
		// Listed while its wait was parked, as a serial or Bonjour TCP radio, reported found once.
		manager.devices = [second]
		try await Task.sleep(for: .milliseconds(200))
		#expect(manager.additionalRadios[second.id] == nil, "parked")

		// What the first radio's connect runs as it ends.
		await manager.reconnectRememberedRadios()
		try await ConnectFlowSupport.waitUntil { manager.additionalRadios[second.id] != nil && manager.connectAttempts[second.id] == nil }
		#expect(manager.additionalRadios[second.id] != nil, "it joined")
		try await cleanUp(manager, second: second)
	}

	// MARK: - The preferred radio at launch (T471)

	/// A row for one of the user's radios, last connected on `deviceId` over `transport`, and
	/// remembered to come back (`autoConnect`) or not.
	private func insertRadio(_ radioNum: Int64, on deviceId: UUID, transport: TransportType, remembered: Bool = true) throws -> MyInfoEntity {
		let context = PersistenceController.shared.context
		let row = MyInfoEntity()
		row.myNodeNum = radioNum
		row.peripheralId = deviceId.uuidString
		row.transport = transport.rawValue
		row.lastConnected = .now
		row.autoConnect = remembered
		context.insert(row)
		try context.save()
		return row
	}

	/// Radios A and B, remembered in the store with A the preferred radio, each answering on its own
	/// scripted device, which discovery lists or not.
	private struct RememberedRadios {
		let manager: AccessoryManager
		let transport: ScriptedTransport
		let devices: [Device]
		let nums: [Int64]
	}

	private func twoRememberedRadios(listed: [Bool]) async throws -> RememberedRadios {
		let firstNum = ConnectFlowSupport.uniqueNodeNum()
		let nums = [Int64(firstNum), Int64(firstNum &+ 0x100)]
		let devices = [ConnectFlowSupport.device(), ConnectFlowSupport.device()]
		let transport = ScriptedTransport(radio: ScriptedRadio(nodeNum: firstNum), radiosByIdentifier: [
			devices[1].identifier: ScriptedRadio(nodeNum: firstNum &+ 0x100)
		])
		let manager = ConnectFlowSupport.makeManager(transport)
		for index in 0..<2 {
			_ = try insertRadio(nums[index], on: devices[index].id, transport: .tcp)
		}
		PreferredRadio.set(Device(id: devices[0].id, name: "A", transportType: .tcp, identifier: devices[0].identifier, num: nums[0]))
		// As at launch: each radio's number by its device, discovery runs, and nothing connects
		// during a switch.
		await manager.seedKnownNodeNums()
		manager.devices = zip(devices, listed).filter(\.1).map(\.0)
		manager.isSwitchingDevices = false
		return RememberedRadios(manager: manager, transport: transport, devices: devices, nums: nums)
	}

	/// Polls `condition` for up to `seconds`, five by default: a radio that has to join another
	/// waits for the retry pause first.
	private func waitLonger(seconds: Int = 5, _ condition: () -> Bool) async throws {
		for _ in 0..<(seconds * 100) where !condition() {
			try await Task.sleep(for: .milliseconds(10))
		}
	}

	/// Ends the test's radios, and leaves them off for other tests' launches in the shared store.
	private func cleanUp(_ manager: AccessoryManager, nums: [Int64]) async throws {
		manager.isSwitchingDevices = true
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		manager.stopDiscovery()
		for deviceId in Array(manager.additionalRadios.keys) {
			await manager.disconnectAdditionalRadio(deviceId, byUser: true)
		}
		try await manager.disconnect()
		for num in nums {
			await MeshPackets.shared.setRadioAutoConnect(nodeNum: num, false)
		}
	}

	@Test("With several radios every remembered radio waits for discovery, the preferred one too, and all seen connect, whichever first; the others join it (T472)")
	func everyRememberedRadioComesBack() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let radios = try await twoRememberedRadios(listed: [true, true])
		let (manager, devices, nums) = (radios.manager, radios.devices, radios.nums)

		await manager.awaitRememberedRadios()
		#expect(manager.reconnectsEveryRadio)
		#expect(!manager.awaitsFirstRadio, "discovery doesn't connect the preferred radio on its own")
		try await waitLonger { devices.allSatisfy { manager.isRadioConnected($0.id) } && manager.connectAttempts.isEmpty }
		#expect(manager.connectedRadioCount == 2, "both connected, the preferred radio and the other")
		#expect(devices.allSatisfy { manager.connectedRadios.map(\.id).contains($0.id) })
		try await cleanUp(manager, nums: nums)
	}

	@Test("With several radios, the preferred radio not being seen doesn't hold the others back; it reads Not seen yet, with Connect (T472)")
	func othersComeBackWithoutThePreferredRadio() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let radios = try await twoRememberedRadios(listed: [false, true])
		let (manager, devices, nums) = (radios.manager, radios.devices, radios.nums)

		await manager.awaitRememberedRadios()
		try await waitLonger { manager.activeConnection?.device.id == devices[1].id && manager.connectAttempts.isEmpty }
		#expect(manager.activeConnection?.device.id == devices[1].id, "B connected as the first radio")
		#expect(manager.additionalRadioReconnects[devices[0].id] != nil, "A, the preferred radio, waits to be seen as B did")
		let row = try #require(manager.offlineRadio(devices[0].id))
		#expect(manager.status(of: row) == .notSeenYet)
		#expect(row.nodeNum == nums[0])
		try await cleanUp(manager, nums: nums)
	}

	@Test("A radio in range whose connect as the first radio keeps failing doesn't keep the others from connecting: one that was to join it takes the first place (T472)")
	func failingRadioDoesntStarveTheOthers() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let radios = try await twoRememberedRadios(listed: [true, false])
		let (manager, devices, nums) = (radios.manager, radios.devices, radios.nums)
		radios.transport.failConnects(to: devices[0], with: AccessoryError.connectionFailed("No answer"))

		// A, seen, connects as the first radio, and fails; B, seen meanwhile, waits to join it.
		await manager.awaitRememberedRadios()
		try await waitLonger { manager.connectAttempts[devices[0].id] != nil }
		manager.devices.append(devices[1])
		manager.radioSeen(devices[1].id)
		try await waitLonger { manager.connectAttempts[devices[1].id] != nil }
		#expect(manager.connectAttempts[devices[1].id]?.isFirst == false, "B joins A's connect")

		try await waitLonger(seconds: 15) { manager.activeConnection?.device.id == devices[1].id && manager.connectAttempts[devices[1].id] == nil }
		#expect(manager.activeConnection?.device.id == devices[1].id, "B took the first place once A's connect failed")
		#expect(manager.additionalRadioReconnects[devices[0].id] != nil, "A goes on waiting")
		try await cleanUp(manager, nums: nums)
	}
}

// MARK: - Every device a radio connected on (T473)

@MainActor
extension RadioComesBackTests {

	/// A radio reachable over Bluetooth and over a serial port (another radio there with `onPort`),
	/// and `other` over TCP, each device on a transport of its kind.
	private struct ThreeWays {
		let manager: AccessoryManager
		let ble: Device
		let serial: Device
		let tcp: Device
		let serialTransport: ScriptedTransport
	}

	private func threeWays(_ radio: ScriptedRadio, onPort: ScriptedRadio? = nil, other: ScriptedRadio? = nil) -> ThreeWays {
		let bleId = UUID()
		let ble = Device(id: bleId, name: "Radio", transportType: .ble, identifier: bleId.uuidString)
		let serial = Device(id: UUID(), name: "usbmodem", transportType: .serial, identifier: "/dev/cu.usbmodem-\(UUID().uuidString)")
		let serialTransport = ScriptedTransport(radio: onPort ?? radio, type: .serial)
		let manager = ConnectFlowSupport.makeManager(
			ScriptedTransport(radio: other ?? radio),
			ScriptedTransport(radio: radio, type: .ble),
			serialTransport
		)
		return ThreeWays(manager: manager, ble: ble, serial: serial, tcp: ConnectFlowSupport.device(), serialTransport: serialTransport)
	}

	/// Radio `radioNum` as the bug left it (T473): connected over Bluetooth, then over USB, which the
	/// store and the preferred radio keep, and remembered to come back. Its row has the hardware id
	/// its scripted radio reports, as after a real connect, so another radio on its port isn't taken
	/// for it renumbered.
	private func rememberLastOverUSB(_ radioNum: Int64, _ ways: ThreeWays) throws {
		let row = try insertRadio(radioNum, on: ways.serial.id, transport: .serial)
		row.deviceId = withUnsafeBytes(of: UInt32(radioNum).bigEndian) { Data($0) } + Data(repeating: 0xD0, count: 12)
		try PersistenceController.shared.context.save()
		RadioDevices.note(ways.ble, for: radioNum, store: ways.manager.radioDevicesStore)
		RadioDevices.note(ways.serial, for: radioNum, store: ways.manager.radioDevicesStore)
		PreferredRadio.set(Device(id: ways.serial.id, name: "usbmodem", transportType: .serial, identifier: ways.serial.identifier, num: radioNum))
	}

	/// Radio `radioNum`, last connected over USB, waits to come back on its serial port and over
	/// Bluetooth, and discovery lists the port, with whatever is plugged into it now.
	private func waitWithThePortListed(_ radioNum: Int64, _ ways: ThreeWays) async throws {
		try rememberLastOverUSB(radioNum, ways)
		let manager = ways.manager
		await manager.seedKnownNodeNums()
		manager.isSwitchingDevices = false
		manager.scheduleAdditionalRadioReconnect(ways.serial, radio: radioNum)
		#expect(manager.additionalRadioReconnects[ways.ble.id] != nil, "it waits over Bluetooth too")
		manager.devices = [ways.serial]
		manager.radioSeen(ways.serial.id)
	}

	private func endRadios(_ manager: AccessoryManager, nums: [Int64]) async throws {
		manager.isSwitchingDevices = true
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		manager.stopDiscovery()
		for deviceId in Array(manager.additionalRadios.keys) {
			await manager.disconnectAdditionalRadio(deviceId)
		}
		try await manager.disconnect()
		for num in nums {
			await MeshPackets.shared.setRadioAutoConnect(nodeNum: num, false)
		}
	}

	private func storedRow(_ radioNum: Int64) throws -> MyInfoEntity? {
		try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum })).first
	}

	@Test("With several radios, one connected over Bluetooth, then over USB, comes back over Bluetooth once the cable is out: it waits on every device it has connected on (T473)")
	func radioComesBackOverBluetoothAfterUSB() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let firstNum = ConnectFlowSupport.uniqueNodeNum()
		let radioNum = Int64(firstNum &+ 0x100)
		let ways = threeWays(ScriptedRadio(nodeNum: firstNum &+ 0x100), other: ScriptedRadio(nodeNum: firstNum))
		let manager = ways.manager
		try await manager.connect(to: ways.tcp)
		try await manager.connectAdditionalRadio(ways.ble)
		await manager.disconnectAdditionalRadio(ways.ble.id)
		try await manager.connectAdditionalRadio(ways.serial)
		// Radios other tests left remembered in the shared store aren't waited for.
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		manager.additionalRadioReconnects.removeAll()
		#expect(RadioDevices.devices(of: radioNum, store: manager.radioDevicesStore).map(\.id) == [ways.serial.id, ways.ble.id], "both remembered, the last first")
		let session = try #require(manager.additionalRadios[ways.serial.id])

		// The cable is out, and discovery sees the radio over Bluetooth.
		manager.isSwitchingDevices = false
		await manager.didReceiveAdditional(.disconnected(shouldReconnect: true), session: session)
		#expect(manager.additionalRadioReconnects[ways.serial.id] != nil)
		#expect(manager.additionalRadioReconnects[ways.ble.id] != nil, "it waits over Bluetooth too")
		manager.devices = [ways.ble]
		manager.radioSeen(ways.ble.id)
		try await ConnectFlowSupport.waitUntil { manager.additionalRadios[ways.ble.id] != nil && manager.connectAttempts.isEmpty }
		#expect(manager.connectedSession(forRadio: radioNum)?.device.id == ways.ble.id, "back over Bluetooth")
		#expect(manager.additionalRadioReconnects[ways.serial.id] == nil, "its wait on the port is over")
		try await endRadios(manager, nums: [Int64(firstNum), radioNum])
	}

	@Test("After a relaunch, with several radios, one last connected over USB comes back over the Bluetooth it connected on before (T473)")
	func radioComesBackOverBluetoothAfterARelaunch() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = ConnectFlowSupport.uniqueNodeNum()
		let radioNum = Int64(num)
		let ways = threeWays(ScriptedRadio(nodeNum: num))
		let manager = ways.manager
		try rememberLastOverUSB(radioNum, ways)
		// Another of the user's radios, which the user disconnected.
		let otherNum = Int64(num &+ 0x100)
		_ = try insertRadio(otherNum, on: UUID(), transport: .tcp, remembered: false)

		// The launch: the store has its serial port only; discovery lists its Bluetooth peripheral.
		await manager.seedKnownNodeNums()
		#expect(manager.knownNodeNums[ways.ble.id] == radioNum)
		manager.isSwitchingDevices = false
		manager.devices = [ways.ble]
		await manager.awaitRememberedRadios()
		#expect(manager.reconnectsEveryRadio)
		try await waitLonger { manager.activeConnection?.device.id == ways.ble.id && manager.connectAttempts.isEmpty }
		#expect(manager.activeConnection?.device.id == ways.ble.id, "back over Bluetooth")
		#expect(manager.additionalRadioReconnects[ways.serial.id] == nil, "its wait on the port is over")
		try await endRadios(manager, nums: [radioNum])
	}

	@Test("With one radio, one connected over Bluetooth, then over USB, comes back over Bluetooth through discovery's auto-connect once the cable is out, unlike main (T473)")
	func onlyRadioComesBackOverBluetoothAfterUSB() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = ConnectFlowSupport.uniqueNodeNum()
		let radioNum = Int64(num)
		let ways = threeWays(ScriptedRadio(nodeNum: num))
		let manager = ways.manager
		try await manager.connect(to: ways.ble)
		try await manager.closeConnection()
		try await manager.connect(to: ways.serial)
		#expect(PreferredRadio.peripheralId == ways.serial.id.uuidString, "the preferred device is the port, as on main")

		// The cable is out: discovery lists the radio over Bluetooth, and connects it.
		try await manager.closeConnection()
		manager.updateState(.discovering)
		manager.knownRadios = [StoredRadio(nodeNum: radioNum, name: "Only")]
		#expect(manager.awaitsFirstRadio)
		#expect(manager.isPreferredRadiosDevice(ways.ble.id), "its Bluetooth peripheral is the preferred radio's too")
		manager.isSwitchingDevices = false
		manager.devices = [ways.ble]
		manager.preferredAutoConnectDecided()
		try await ConnectFlowSupport.waitUntil { manager.activeConnection?.device.id == ways.ble.id && manager.connectAttempts.isEmpty }
		#expect(manager.activeConnection?.device.id == ways.ble.id, "back over Bluetooth")
		try await endRadios(manager, nums: [radioNum])
	}

	@Test("After a relaunch, with one radio, one last connected over USB comes back over the Bluetooth it connected on before (T473)")
	func onlyRadioComesBackOverBluetoothAfterARelaunch() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = ConnectFlowSupport.uniqueNodeNum()
		let radioNum = Int64(num)
		let ways = threeWays(ScriptedRadio(nodeNum: num))
		let manager = ways.manager
		try rememberLastOverUSB(radioNum, ways)

		await manager.seedKnownNodeNums()
		manager.knownRadios = [StoredRadio(nodeNum: radioNum, name: "Only")]
		manager.isSwitchingDevices = false
		manager.devices = [ways.ble]
		manager.preferredAutoConnectDecided()
		try await ConnectFlowSupport.waitUntil { manager.activeConnection?.device.id == ways.ble.id && manager.connectAttempts.isEmpty }
		#expect(manager.activeConnection?.device.id == ways.ble.id, "back over Bluetooth")
		try await endRadios(manager, nums: [radioNum])
	}

	@Test("Another of the user's radios plugged into a radio's old serial port connects there as itself, and the radio goes on waiting over Bluetooth (T473, W-03)")
	func usersRadioOnAnotherRadiosPortConnectsAsItself() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = ConnectFlowSupport.uniqueNodeNum()
		let radioNum = Int64(num)
		let otherNum = Int64(num &+ 0x100)
		let ways = threeWays(ScriptedRadio(nodeNum: num), onPort: ScriptedRadio(nodeNum: num &+ 0x100))
		let manager = ways.manager
		// The other radio is one of the user's: connected with this version, as the store says, which
		// is where the user's radios are read from (`knownRadios`, reloaded as discovery starts).
		_ = try insertRadio(otherNum, on: UUID(), transport: .ble)
		try await waitWithThePortListed(radioNum, ways)

		try await ConnectFlowSupport.waitUntil { manager.activeConnection?.device.id == ways.serial.id && manager.connectAttempts.isEmpty }
		#expect(manager.activeConnection?.nodeNum == otherNum, "the radio there connects as itself")
		#expect(!manager.isRadioConnected(nodeNum: radioNum))
		#expect(manager.additionalRadioReconnects[ways.ble.id] != nil, "the radio goes on waiting over Bluetooth")
		#expect(RadioDevices.radio(of: ways.serial.id, store: manager.radioDevicesStore) == otherNum, "the port is the other radio's now")
		let row = OfflineRadio(deviceId: ways.serial.id, nodeNum: radioNum, name: "Radio")
		#expect(manager.status(of: row) == .notSeenYet, "the port listed isn't a sighting of it")
		#expect(manager.connectTarget(for: row) == nil)

		// Discovery sees it over Bluetooth: it joins the other radio.
		manager.devices.append(ways.ble)
		manager.radioSeen(ways.ble.id)
		try await ConnectFlowSupport.waitUntil { manager.additionalRadios[ways.ble.id] != nil && manager.connectAttempts.isEmpty }
		#expect(manager.connectedSession(forRadio: radioNum)?.device.id == ways.ble.id)
		try await endRadios(manager, nums: [radioNum, otherNum])
	}

	@Test("A radio the user disconnected, plugged into another radio's old serial port, stays off with its Disconnect recorded, and nothing is recorded for it; the other radio's wait over Bluetooth isn't held (T473)")
	func disconnectedRadioOnAnotherRadiosPortStaysOff() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = ConnectFlowSupport.uniqueNodeNum()
		let radioNum = Int64(num)
		let otherNum = Int64(num &+ 0x100)
		let ways = threeWays(ScriptedRadio(nodeNum: num), onPort: ScriptedRadio(nodeNum: num &+ 0x100))
		let manager = ways.manager
		// The other radio is one of the user's, connected over Bluetooth before and disconnected by
		// the user.
		let otherBle = UUID()
		_ = try insertRadio(otherNum, on: otherBle, transport: .ble, remembered: false)
		UserDefaults.standard.noteRadio(otherNum, disconnectedByUser: true)
		try await waitWithThePortListed(radioNum, ways)

		try await waitLonger { manager.devicesLeftUntilLost.contains(ways.serial.id) && manager.connectAttempts.isEmpty }
		#expect(manager.devicesLeftUntilLost.contains(ways.serial.id), "left alone until it's unplugged")
		#expect(manager.activeConnection == nil && !manager.isRadioConnected(nodeNum: otherNum), "not connected")
		#expect(UserDefaults.standard.radiosDisconnectedByUser.contains(otherNum), "its Disconnect still recorded")
		#expect(try storedRow(otherNum)?.autoConnect == false)
		#expect(RadioDevices.devices(of: otherNum, store: manager.radioDevicesStore) == [RadioDevices.Entry(id: otherBle, kind: .ble)], "only its own device from before: the port isn't recorded for it")
		#expect(RadioDevices.radio(of: ways.serial.id, store: manager.radioDevicesStore) == radioNum)
		#expect(PreferredRadio.peripheralId == ways.serial.id.uuidString && PreferredRadio.nodeNum == radioNum)
		#expect(manager.lastConnectionError == nil && manager.radioConnectErrors[ways.serial.id] == nil, "no failure shown for it")
		#expect(!manager.isRadioConnecting(radioNum, onDeviceOtherThan: ways.ble.id), "the wait over Bluetooth isn't held")

		manager.devices.append(ways.ble)
		manager.radioSeen(ways.ble.id)
		try await waitLonger { manager.activeConnection?.device.id == ways.ble.id && manager.connectAttempts.isEmpty }
		#expect(manager.activeConnection?.device.id == ways.ble.id, "the radio comes back over Bluetooth")
		try await endRadios(manager, nums: [radioNum])
	}

	@Test("A stranger's radio on a remembered serial port isn't connected on its own, with several radios or one: nothing is recorded, and the port is left alone (T473)", arguments: [true, false])
	func strangerOnARememberedPortIsLeftAlone(severalRadios: Bool) async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = ConnectFlowSupport.uniqueNodeNum()
		let radioNum = Int64(num)
		let strangerNum = Int64(num &+ 0x100)
		let ways = threeWays(ScriptedRadio(nodeNum: num), onPort: ScriptedRadio(nodeNum: num &+ 0x100))
		let manager = ways.manager
		if severalRadios {
			manager.knownRadios = [StoredRadio(nodeNum: radioNum, name: "Radio"), StoredRadio(nodeNum: radioNum &+ 0x200, name: "Another")]
			try await waitWithThePortListed(radioNum, ways)
		} else {
			// With one radio, discovery's auto-connect of the preferred radio, on its port.
			try rememberLastOverUSB(radioNum, ways)
			await manager.seedKnownNodeNums()
			manager.knownRadios = [StoredRadio(nodeNum: radioNum, name: "Only")]
			manager.isSwitchingDevices = false
			manager.devices = [ways.serial]
			manager.preferredAutoConnectDecided()
		}

		try await waitLonger { manager.devicesLeftUntilLost.contains(ways.serial.id) && manager.connectAttempts.isEmpty }
		#expect(manager.devicesLeftUntilLost.contains(ways.serial.id), "left alone until it's unplugged")
		#expect(manager.activeConnection == nil && !manager.isRadioConnected(nodeNum: strangerNum), "not connected")
		#expect(try storedRow(strangerNum) == nil, "nothing stored for it")
		#expect(RadioDevices.devices(of: strangerNum, store: manager.radioDevicesStore).isEmpty)
		#expect(PreferredRadio.peripheralId == ways.serial.id.uuidString && PreferredRadio.nodeNum == radioNum, "not the preferred radio")
		#expect(manager.lastConnectionError == nil)
		await MeshPackets.shared.flushDebouncedSaves()
		let strangerNodes = try ModelContext(PersistenceController.shared.container).fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == strangerNum }))
		#expect(strangerNodes.isEmpty, "its own NodeInfo, sent right after its MyInfo, stored nothing")
		let tries = ways.serialTransport.connectAttempts
		if !severalRadios {
			manager.knownRadios = [StoredRadio(nodeNum: radioNum, name: "Only")]
			#expect(manager.preferredRadioDeviceFound() == nil, "not the device discovery's auto-connect connects")
			manager.preferredAutoConnectDecided()
		}
		// Past the wait's pause after a try.
		manager.radioSeen(ways.serial.id)
		try await Task.sleep(for: AccessoryManager.reconnectRetryPause + .milliseconds(700))
		#expect(ways.serialTransport.connectAttempts == tries, "not tried again while it stays plugged in")
		try await endRadios(manager, nums: [radioNum])
	}

	@Test("A serial port where no radio answers isn't tried again while it stays listed, and is once it's lost and found again (T473)")
	func portThatNeverAnswersWaitsUntilItsReplugged() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = ConnectFlowSupport.uniqueNodeNum()
		let radioNum = Int64(num)
		let ways = threeWays(ScriptedRadio(nodeNum: num))
		let manager = ways.manager
		// Something that isn't a radio is plugged into the port.
		ways.serialTransport.failConnects(with: AccessoryError.connectionFailed("No answer"))
		try await waitWithThePortListed(radioNum, ways)

		try await waitLonger(seconds: 15) { manager.devicesLeftUntilLost.contains(ways.serial.id) && manager.connectAttempts.isEmpty }
		#expect(manager.devicesLeftUntilLost.contains(ways.serial.id))
		#expect(!manager.isRadioConnecting(radioNum, onDeviceOtherThan: ways.ble.id), "the wait over Bluetooth isn't held")
		let tries = ways.serialTransport.connectAttempts
		#expect(tries > 0)
		// Past the wait's pause after its own failure.
		manager.radioSeen(ways.serial.id)
		try await Task.sleep(for: AccessoryManager.reconnectFailurePause + .seconds(1))
		#expect(ways.serialTransport.connectAttempts == tries, "not tried again while it stays listed")

		// Unplugged and plugged back in.
		manager.discoveryLost(ways.serial.id)
		#expect(!manager.devicesLeftUntilLost.contains(ways.serial.id))
		manager.devices = [ways.serial]
		manager.radioSeen(ways.serial.id)
		try await waitLonger(seconds: 15) { ways.serialTransport.connectAttempts > tries }
		#expect(ways.serialTransport.connectAttempts > tries, "tried again")
		try await endRadios(manager, nums: [radioNum])
	}

	/// Radio `radioNum` waits on its serial port, listed as plug-in `identity`, where nothing answers:
	/// the port is left alone.
	private func portLeftAlone(_ radioNum: Int64, _ ways: ThreeWays, identity: String) async throws {
		ways.serialTransport.failConnects(with: AccessoryError.connectionFailed("No answer"))
		try rememberLastOverUSB(radioNum, ways)
		let manager = ways.manager
		await manager.seedKnownNodeNums()
		manager.isSwitchingDevices = false
		manager.scheduleAdditionalRadioReconnect(ways.serial, radio: radioNum)
		var plugged = ways.serial
		plugged.plugIdentity = identity
		manager.devices = [plugged]
		manager.radioSeen(ways.serial.id)
		try await waitLonger(seconds: 15) { manager.devicesLeftUntilLost.contains(ways.serial.id) && manager.connectAttempts.isEmpty }
		#expect(manager.isLeftAlone(ways.serial.id), "left alone")
	}

	@Test("A port left alone, unplugged and plugged in again while discovery wasn't running, is tried again once it's reported with its new identity: the radio connects over USB (T473)")
	func replugWhileNotScanningIsNoticed() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = ConnectFlowSupport.uniqueNodeNum()
		let radioNum = Int64(num)
		let ways = threeWays(ScriptedRadio(nodeNum: num))
		let manager = ways.manager
		try await portLeftAlone(radioNum, ways, identity: "4294970001 GADGET")

		// Discovery stops; meanwhile the gadget is unplugged and the radio plugged in, unseen.
		manager.stopDiscovery()
		ways.serialTransport.failConnects(with: nil)
		// Discovery runs again, and reports the port with its new plug-in's identity.
		var replugged = ways.serial
		replugged.plugIdentity = "4294970002 RADIO"
		manager.noteReported(replugged)
		#expect(!manager.devicesLeftUntilLost.contains(ways.serial.id), "tried on its own again")
		manager.devices = [replugged]
		manager.radioSeen(ways.serial.id)
		try await waitLonger(seconds: 15) { manager.activeConnection?.device.id == ways.serial.id && manager.connectAttempts.isEmpty }
		#expect(manager.connectedSession(forRadio: radioNum)?.device.id == ways.serial.id, "connected over USB")
		try await endRadios(manager, nums: [radioNum])
	}

	@Test("A port left alone that discovery reports again with the same identity, as when it only started again, stays left alone (T473)")
	func sameIdentityAfterARestartStaysLeftAlone() async throws {
		let saved = ConnectFlowSupport.SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = ConnectFlowSupport.uniqueNodeNum()
		let radioNum = Int64(num)
		let ways = threeWays(ScriptedRadio(nodeNum: num))
		let manager = ways.manager
		try await portLeftAlone(radioNum, ways, identity: "4294970001 GADGET")
		let tries = ways.serialTransport.connectAttempts

		// Discovery stops and starts again, and reports the port as it was.
		manager.stopDiscovery()
		var again = ways.serial
		again.plugIdentity = "4294970001 GADGET"
		manager.noteReported(again)
		manager.devices = [again]
		#expect(manager.isLeftAlone(ways.serial.id), "still left alone")
		// Past the wait's pause after its own failure.
		manager.radioSeen(ways.serial.id)
		try await Task.sleep(for: AccessoryManager.reconnectFailurePause + .seconds(1))
		#expect(ways.serialTransport.connectAttempts == tries, "not tried again")
		try await endRadios(manager, nums: [radioNum])
	}

	@Test("A device a store from main kept without its transport counts as Bluetooth only when it looks like a CoreBluetooth id; either way it's known as its radio's (T473)")
	func mainStoreDevicesWithoutATransport() async throws {
		let manager = AccessoryManager(transports: [])
		let bleNum = Int64(ConnectFlowSupport.uniqueNodeNum())
		let otherNum = bleNum &+ 0x100
		let bleId = UUID()
		var bytes = UUID().uuid
		bytes.6 = (bytes.6 & 0x0F) | 0x10
		let hashedId = UUID(uuid: bytes)
		#expect(RadioDevices.looksLikeBluetoothId(bleId))
		#expect(!RadioDevices.looksLikeBluetoothId(hashedId))
		let context = PersistenceController.shared.context
		for (num, id) in [(bleNum, bleId), (otherNum, hashedId)] {
			let row = MyInfoEntity()
			row.myNodeNum = num
			row.peripheralId = id.uuidString
			context.insert(row)
		}
		try context.save()

		await manager.seedKnownNodeNums()
		#expect(RadioDevices.devices(of: bleNum, store: manager.radioDevicesStore) == [RadioDevices.Entry(id: bleId, kind: .ble)])
		#expect(RadioDevices.devices(of: otherNum, store: manager.radioDevicesStore) == [RadioDevices.Entry(id: hashedId, kind: .unknown)])
		#expect(manager.knownNodeNums[bleId] == bleNum)
		#expect(manager.knownNodeNums[hashedId] == otherNum, "still known as its radio's")
		#expect(manager.bluetoothTarget(for: OfflineRadio(deviceId: bleId, nodeNum: bleNum, name: "Bluetooth"))?.id == bleId)
		#expect(manager.bluetoothTarget(for: OfflineRadio(deviceId: hashedId, nodeNum: otherNum, name: "Hashed")) == nil, "no Bluetooth Connect that can't work")
	}

	@Test("A device is one radio's, the last that reported its number on it; what the store knew from before only fills in (T473)")
	func radioDevicesBelongToOneRadio() {
		let store = MemoryRadioDevicesStore()
		let ble = RadioDevices.Entry(id: UUID(), kind: .ble)
		let port = RadioDevices.Entry(id: UUID(), kind: .serial)
		RadioDevices.note(ble, for: 1, store: store)
		RadioDevices.note(port, for: 1, store: store)
		#expect(RadioDevices.devices(of: 1, store: store) == [port, ble], "every one, the last first")
		RadioDevices.note(port, for: 2, store: store)
		#expect(RadioDevices.devices(of: 1, store: store) == [ble], "another radio on the port takes it over")
		RadioDevices.seed(port, for: 1, store: store)
		#expect(RadioDevices.radio(of: port.id, store: store) == 2)
		RadioDevices.renumber(from: 1, to: 3, store: store)
		#expect(RadioDevices.devices(of: 3, store: store) == [ble], "a renumbered radio keeps its devices")
	}
}
