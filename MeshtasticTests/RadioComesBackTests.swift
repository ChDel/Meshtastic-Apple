//
//  RadioComesBackTests.swift
//  MeshtasticTests
//
//  Feature 022, review V45: a radio that dropped comes back as `main`'s radio does, when discovery
//  sees it, and discovery goes on while it waits.
//

import Foundation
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

		// The first radio drops, not by the user; the other stays connected.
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

	@Test("While Automatically Connect is off, a radio waiting to come back reads as off, with Connect, and its wait goes on; on again, it reads as coming back (T470)")
	func waitReadsOffWhileAutomaticConnectIsOff() {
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
		manager.scheduleAdditionalRadioReconnect(dropped)
		#expect(manager.isBeingBroughtBack(row))
		#expect(manager.isComingBack(dropped.id))
		#expect(manager.radiosComingBack == [num])

		// Off and on again with no suspension between: no other test runs meanwhile to see it off.
		UserDefaults.autoconnectOnDiscovery = false
		let rowReadsBack = manager.isBeingBroughtBack(row)
		let radioReadsBack = manager.isBeingBroughtBack(num)
		let windowReadsBack = manager.isComingBack(dropped.id)
		let shownAsBack = manager.radiosComingBack
		UserDefaults.autoconnectOnDiscovery = true
		#expect(!rowReadsBack, "its row reads Not connected, with Connect")
		#expect(!radioReadsBack)
		#expect(!windowReadsBack)
		#expect(shownAsBack.isEmpty)
		#expect(manager.additionalRadioReconnects[dropped.id] != nil, "its wait goes on")
		#expect(manager.isBeingBroughtBack(row), "on again, it reads as coming back")
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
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
}
