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
