//
//  MultiRadioConnectFlowTests.swift
//  MeshtasticTests
//
//  Feature 022, D-17: a second radio runs the same connect steps as the first one (T071), and
//  the window switches between connected radios without reconnecting (T072). Scripted radios as in
//  `ConnectFlowCharacterizationTests`.
//

import Combine
import Foundation
import MeshtasticProtobufs
import SwiftData
import SwiftUI
import Testing
@testable import Meshtastic

@MainActor
@Suite("Connect flow with several radios", .serialized, .timeLimit(.minutes(1)))
struct MultiRadioConnectFlowTests {

	private typealias SavedDefaults = ConnectFlowSupport.SavedDefaults
	private func makeManager(_ transport: ScriptedTransport) -> AccessoryManager { ConnectFlowSupport.makeManager(transport) }
	private func uniqueNodeNum() -> UInt32 { ConnectFlowSupport.uniqueNodeNum() }
	private func waitUntil(_ condition: () async -> Bool) async throws { try await ConnectFlowSupport.waitUntil(condition) }
	private func device() -> Device { ConnectFlowSupport.device() }

	// MARK: - Every radio the same (D-17, T071)

	@Test("A radio connected alongside gets the same requests as the first one, and stays second")
	func secondRadioRunsTheSameSteps() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let firstNum = uniqueNodeNum()
		let secondNum = firstNum &+ 0x100
		let firstRadio = ScriptedRadio(nodeNum: firstNum, dumpNodes: [firstNum &+ 1])
		let secondRadio = ScriptedRadio(nodeNum: secondNum, dumpNodes: [secondNum &+ 1], timezone: "", cannedMessages: true)
		let secondDevice = device()
		let transport = ScriptedTransport(radio: firstRadio, radiosByIdentifier: [secondDevice.identifier: secondRadio])
		let manager = makeManager(transport)
		let firstDevice = device()

		try await manager.connect(to: firstDevice)
		try await manager.connectAdditionalRadio(secondDevice)

		// The step requests, in order. The second radio's blank timezone adds a reply between them.
		func steps(_ items: [SentItem]) -> [SentItem] {
			Array(items.filter { [.heartbeat, .wantConfig(69420), .wantConfig(69421), .setTime].contains($0) }.prefix(5))
		}
		let expectedSteps: [SentItem] = [.heartbeat, .wantConfig(69420), .heartbeat, .wantConfig(69421), .setTime]
		#expect(steps(await firstRadio.sent.map(describe)) == expectedSteps)
		#expect(steps(await secondRadio.sent.map(describe)) == expectedSteps, "the same steps as the first radio")
		try await waitUntil { await secondRadio.sent.map(describe).contains(.cannedMessagesRequest) }
		#expect(await secondRadio.sent.map(describe).contains(.cannedMessagesRequest), "its own module config is handled like the first radio's, on its own connection")
		#expect(!(await firstRadio.sent.map(describe).contains(.cannedMessagesRequest)))
		try await waitUntil {
			await secondRadio.sent.map(describe).contains { if case .setTimezone = $0 { return true } else { return false } }
		}
		#expect(await secondRadio.sent.map(describe).contains { if case .setTimezone = $0 { return true } else { return false } })

		// The app-wide state stays with the first radio.
		#expect(manager.activeConnection?.device.id == firstDevice.id)
		#expect(manager.activeDeviceNum == Int64(firstNum))
		#expect(UserDefaults.preferredPeripheralId == firstDevice.id.uuidString)
		#expect(UserDefaults.preferredPeripheralNum == Int(firstNum))
		#expect(manager.state == .subscribed)

		// The second radio is connected, with its own session state, and remembered.
		let second = try #require(manager.additionalRadios[secondDevice.id])
		#expect(second.nodeNum == Int64(secondNum))
		#expect(second.device.connectionState == .connected)
		#expect(second.device.longName == "Scripted Radio")
		#expect(second.device.firmwareVersion == "2.7.15.567b8ea")
		#expect(second.eventTask != nil)
		#expect(manager.connectAttempts.isEmpty)
		let secondRadioNum = Int64(secondNum)
		let myInfo = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == secondRadioNum })).first
		#expect(myInfo?.peripheralId == secondDevice.id.uuidString)
		#expect(myInfo?.autoConnect == true)
		#expect(myInfo?.channels.count == 1)

		await manager.disconnectAdditionalRadio(secondDevice.id, byUser: true)
		#expect(manager.additionalRadios.isEmpty)
		#expect(second.eventTask == nil, "torn down like the first radio's")
		#expect(await secondRadio.disconnects == 1)
		#expect(manager.activeConnection?.device.id == firstDevice.id)
		try await manager.disconnect()
	}

	@Test("Adding a radio keeps the other connected, and the one window shows the new radio")
	func addRadioKeepsTheOther() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let firstNum = uniqueNodeNum()
		let first = ScriptedRadio(nodeNum: firstNum)
		let second = ScriptedRadio(nodeNum: firstNum &+ 0x300)
		let secondDevice = device()
		let manager = makeManager(ScriptedTransport(radio: first, radiosByIdentifier: [secondDevice.identifier: second]))
		let firstDevice = device()
		try await manager.connect(to: firstDevice)

		try await manager.addRadio(secondDevice)

		#expect(manager.additionalRadios[secondDevice.id] != nil)
		#expect(manager.activeConnection?.device.id == firstDevice.id, "the other stays connected, and nothing moves")
		#expect(await first.disconnects == 0)
		// The window, set to show it (`selectWindowRadio`), shows it.
		#expect(manager.oneWindowRadio(stored: secondDevice.id) == RadioWindow(deviceId: secondDevice.id))
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await manager.disconnect()
	}

	@Test("The one window shows the radio picked while it's around, else the radio the app connects first")
	func oneWindowRadioChoice() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager

		#expect(manager.oneWindowRadio(stored: nil) == .firstRadio, "one radio's users never pick: as before")
		#expect(manager.oneWindowRadio(stored: radios.firstDevice.id) == .firstRadio)
		#expect(manager.oneWindowRadio(stored: radios.secondDevice.id) == RadioWindow(deviceId: radios.secondDevice.id))
		#expect(manager.oneWindowRadio(stored: UUID()) == .firstRadio, "a radio that's gone")

		// Dropped, and being brought back: the window keeps it.
		manager.scheduleAdditionalRadioReconnect(radios.secondDevice)
		manager.additionalRadios.removeValue(forKey: radios.secondDevice.id)
		#expect(manager.oneWindowRadio(stored: radios.secondDevice.id) == RadioWindow(deviceId: radios.secondDevice.id))
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		manager.additionalRadioReconnects.removeAll()
		#expect(manager.oneWindowRadio(stored: radios.secondDevice.id) == RadioWindow(deviceId: radios.secondDevice.id), "off and not coming back, it stays until the user picks another (W-02)")
		manager.knownNodeNums.removeValue(forKey: radios.secondDevice.id)
		#expect(manager.oneWindowRadio(stored: radios.secondDevice.id) == .firstRadio, "removed")
		try await manager.disconnect()
	}

	@Test("A radio connected alongside that fails to connect throws, and leaves the first radio alone")
	func secondRadioFailureIsItsOwn() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let transport = ScriptedTransport(radio: ScriptedRadio(nodeNum: uniqueNodeNum()), failure: AccessoryError.connectionFailed("Refused"))
		let manager = makeManager(transport)
		let first = ScriptedRadio(nodeNum: uniqueNodeNum())
		manager.activeConnection = RadioSession(device: device(), connection: first)
		let refusing = device()

		await #expect(throws: (any Error).self) {
			try await manager.connectAdditionalRadio(refusing)
		}
		#expect(transport.connectAttempts == 2, "retried like the first radio's connect")
		#expect(manager.additionalRadios.isEmpty)
		#expect(manager.connectAttempts.isEmpty)
		#expect(manager.activeConnection != nil)
		#expect(await first.disconnects == 0)
		#expect(manager.lastConnectionError == nil, "the first radio's error state is untouched")

		// Its window reads why it failed, until the user disconnects it (T300).
		let status = manager.linkStatus(of: refusing.id)
		#expect(status.lastError != nil)
		#expect(status.state == .idle)
		#expect(!status.canDisconnect)
		await manager.disconnectAdditionalRadio(refusing.id, byUser: true)
		#expect(manager.linkStatus(of: refusing.id).lastError == nil)
	}

	@Test("A radio alongside whose pairing is lost isn't tried again on its own, and the first radio's reconnect is untouched (T462)")
	func lostPairingAlongsideIsItsOwn() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let transport = ScriptedTransport(radio: ScriptedRadio(nodeNum: uniqueNodeNum()), failure: AccessoryError.bondLost)
		let manager = makeManager(transport)
		manager.activeConnection = RadioSession(device: device(), connection: ScriptedRadio(nodeNum: uniqueNodeNum()))
		let unpaired = device()
		// Waiting to come back, as after a drop.
		manager.scheduleAdditionalRadioReconnect(unpaired)
		#expect(manager.additionalRadioReconnects[unpaired.id] != nil)

		await #expect(throws: (any Error).self) {
			try await manager.connectAdditionalRadio(unpaired)
		}

		#expect(transport.connectAttempts == 1, "not retried")
		#expect(manager.additionalRadioReconnects[unpaired.id] == nil, "its wait to come back ends")
		manager.scheduleAdditionalRadioReconnect(unpaired)
		#expect(manager.additionalRadioReconnects[unpaired.id] == nil, "and doesn't start again")
		#expect(manager.shouldAutomaticallyConnectToPreferredPeripheralAfterError)
		#expect(!manager.autoReconnectSuspendedForSession)
		#expect(manager.lastConnectionError == nil)
		#expect(manager.activeConnection != nil)
		// Its own window shows why.
		if case AccessoryError.bondLost = manager.linkStatus(of: unpaired.id).lastError ?? AccessoryError.timeout {
		} else {
			Issue.record("its error is \(String(describing: manager.linkStatus(of: unpaired.id).lastError)), expected bondLost")
		}
	}

	@Test("With several radios, a radio connecting as the first radio that loses its pairing isn't tried again on its own, and the session's reconnect stays on for the others (T462, T472)")
	func lostPairingAsFirstIsItsOwn() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let transport = ScriptedTransport(radio: ScriptedRadio(nodeNum: uniqueNodeNum()), failure: AccessoryError.bondLost)
		let manager = makeManager(transport)
		manager.knownRadios = [StoredRadio(nodeNum: 0x0A0A, name: "A"), StoredRadio(nodeNum: 0x0B0B, name: "B")]
		// The preferred radio, dropped with no radio left to join.
		let kept = device()
		PreferredRadio.set(kept)
		allowDiscovery(manager)

		await manager.connectAsFirst(kept)
		#expect(transport.connectAttempts == 1)
		#expect(manager.reconnectSuspendedRadios.contains(kept.id))
		#expect(!manager.autoReconnectSuspendedForSession, "the next radio in the first place still comes back after a drop")
		#expect(manager.shouldAutomaticallyConnectToPreferredPeripheralAfterError)

		manager.connectToPreferredDevice(device: kept)
		try await waitUntil { transport.connectAttempts > 1 }
		#expect(transport.connectAttempts == 1, "nothing connects it on its own")
		endDiscovery(manager)
	}

	@Test("A window's radio finds its own session and number; the default window follows the first radio")
	func windowRadioLookups() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let first = RadioWindow(deviceId: radios.firstDevice.id)
		let second = RadioWindow(deviceId: radios.secondDevice.id)

		#expect(EnvironmentValues().windowRadio == .firstRadio)
		#expect(manager.session(for: .firstRadio) === manager.activeConnection)
		#expect(manager.nodeNum(for: .firstRadio) == manager.activeDeviceNum)
		#expect(manager.session(for: first) === manager.activeConnection)
		#expect(manager.session(for: second) === manager.additionalRadios[radios.secondDevice.id])
		#expect(manager.nodeNum(for: first) == Int64(radios.firstNum))
		#expect(manager.nodeNum(for: second) == Int64(radios.secondNum))
		#expect(manager.isConnected(second))
		#expect(!manager.isConnecting(second))
		#expect(manager.isConnecting(.firstRadio) == manager.isConnecting)
		#expect(manager.linkStatus(for: second).state == .subscribed)
		#expect(manager.radioNodeNum(for: .firstRadio) == PreferredRadio.nodeNum)
		#expect(manager.radioNodeNum(for: second) == Int64(radios.secondNum))
		#expect(manager.radioPeripheralId(for: .firstRadio) == PreferredRadio.peripheralId)
		#expect(manager.radioPeripheralId(for: second) == radios.secondDevice.id.uuidString)
		#expect(manager.firmwareVersion(for: second) == manager.additionalRadios[radios.secondDevice.id]?.device.firmwareVersion)
		#expect(manager.firmwareVersion(for: second) != nil)
		#expect(manager.lastConfigRefresh(for: .firstRadio) == manager.lastConfigRefresh)
		#expect(manager.lastConfigRefresh(for: second) != nil, "its own config's arrival")
		#expect(manager.isVersionSupported(forVersion: "2.5.0", for: second))
		#expect(!manager.isVersionSupported(forVersion: "9.0.0", for: second), "its own firmware, 2.7.15")

		// Connected and connecting count as the manager's flags do.
		#expect(RadioLinkStatus(state: .retrievingDatabase(nodeCount: 3), canDisconnect: true).isConnected)
		#expect(RadioLinkStatus(state: .retrying(attempt: 2, maxAttempts: 3), canDisconnect: true).isConnecting)
		#expect(!RadioLinkStatus(state: .idle, canDisconnect: false).isConnected)

		#expect(manager.sendingRadio(for: .firstRadio) == nil, "the one window sends as before")
		#expect(manager.sendingRadio(for: second) == Int64(radios.secondNum))
		#expect(manager.otherConnectedRadios(than: second).map(\.id) == [radios.firstDevice.id], "B's Settings names A, not B")
		#expect(manager.otherConnectedRadios(than: .firstRadio).map(\.id) == [radios.secondDevice.id])

		let gone = RadioWindow(deviceId: UUID())
		#expect(manager.session(for: gone) == nil)
		#expect(manager.sendingRadio(for: gone) != nil, "a window's send never falls back to another radio")
		#expect(manager.nodeNum(for: gone) == nil)
		#expect(!manager.isConnected(gone))
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await manager.disconnect()
	}

	@Test("Disconnecting a radio, the first or another, says so, so its window learns it was the user")
	func disconnectRadioSaysSo() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		var disconnected: [UUID] = []
		let subscription = manager.radioDisconnectedByUser.sink { disconnected.append($0) }
		defer { subscription.cancel() }

		await manager.disconnectRadio(radios.secondDevice.id)
		#expect(disconnected == [radios.secondDevice.id])
		#expect(manager.additionalRadios[radios.secondDevice.id] == nil)

		await manager.disconnectRadio(radios.firstDevice.id)
		#expect(disconnected == [radios.secondDevice.id, radios.firstDevice.id])
		#expect(manager.activeConnection == nil)
	}

	@Test("With the first radio's place empty after a drop, a radio the user connects takes it, and one coming back afterwards joins it (T472)")
	func connectTakesTheEmptyFirstPlace() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let firstNum = uniqueNodeNum()
		let first = ScriptedRadio(nodeNum: firstNum)
		let second = ScriptedRadio(nodeNum: firstNum &+ 0x400)
		let third = ScriptedRadio(nodeNum: firstNum &+ 0x500)
		let secondDevice = device(), thirdDevice = device()
		let manager = makeManager(ScriptedTransport(radio: first, radiosByIdentifier: [secondDevice.identifier: second, thirdDevice.identifier: third]))
		let firstDevice = device()
		try await manager.connect(to: firstDevice)
		try await manager.connectAdditionalRadio(secondDevice)
		// The first radio drops; the second stays (D-19).
		try await manager.closeConnection()
		#expect(manager.activeConnection == nil)
		allowDiscovery(manager)
		#expect(manager.firstPlaceIsEmpty)

		// Added now, the third takes the empty first place rather than joining the second ...
		try await manager.addRadio(thirdDevice)
		#expect(manager.activeConnection?.device.id == thirdDevice.id)
		#expect(manager.additionalRadios[secondDevice.id] != nil, "the second stays as it is")

		// ... and a radio alongside that drops comes back alongside it.
		await manager.disconnectAdditionalRadio(secondDevice.id)
		manager.scheduleAdditionalRadioReconnect(secondDevice)
		manager.radioSeen(secondDevice.id)
		try await waitUntil { manager.additionalRadios[secondDevice.id] != nil && manager.connectAttempts[secondDevice.id] == nil }
		#expect(manager.additionalRadios[secondDevice.id] != nil, "connected, its connect finished")
		endDiscovery(manager)
		await manager.disconnectRadio(secondDevice.id)
		await manager.disconnectRadio(thirdDevice.id)
		await MeshPackets.shared.setRadioAutoConnect(nodeNum: Int64(firstNum), false)
	}

	/// Lets a test's manager start discovery, as the app's does, and stops it afterwards.
	private func allowDiscovery(_ manager: AccessoryManager) {
		manager.isSwitchingDevices = false
	}

	private func endDiscovery(_ manager: AccessoryManager) {
		manager.isSwitchingDevices = true
		manager.stopDiscovery()
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
	}

	@Test("After Disconnect on the first radio, the radio kept connected comes back as the first radio when it drops, once it's seen")
	func keptRadioComesBackAsFirst() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		try await disconnectFirstRadio(accessoryManager: manager)
		// B drops, not by the user: no radio is left for it to join.
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		#expect(manager.connectedRadioCount == 0)
		allowDiscovery(manager)

		// Not seen by discovery: its loop doesn't connect it blind.
		manager.scheduleAdditionalRadioReconnect(radios.secondDevice)
		try await Task.sleep(for: .milliseconds(300))
		#expect(manager.activeConnection == nil)
		#expect(manager.additionalRadioReconnects[radios.secondDevice.id] != nil, "still waiting for it")

		// Seen: back as the first radio.
		manager.radioSeen(radios.secondDevice.id)
		try await waitUntil { manager.activeConnection?.device.id == radios.secondDevice.id && manager.connectAttempts[radios.secondDevice.id] == nil }
		#expect(manager.activeConnection?.device.id == radios.secondDevice.id, "connected, its connect finished")
		#expect(manager.isConnected)
		#expect(PreferredRadio.peripheralId == radios.secondDevice.id.uuidString)
		let firstNum = Int64(radios.firstNum)
		let first = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == firstNum })).first
		#expect(first?.autoConnect == false, "the radio the user disconnected stays off")
		#expect(manager.additionalRadioReconnects[radios.secondDevice.id] == nil, "its loop is done once it's connected")

		// Disconnected now by the user, it stays off though discovery sees it again (review V14 P1).
		try await disconnectFirstRadio(accessoryManager: manager)
		manager.radioSeen(radios.secondDevice.id)
		try await Task.sleep(for: .milliseconds(300))
		#expect(manager.activeConnection == nil)
		endDiscovery(manager)
	}

	@Test("Removing a radio that isn't connected cancels a connect of it as the first radio")
	func removeCancelsAConnectAsFirst() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let num = uniqueNodeNum()
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: num)))
		var dropped = device()
		dropped.num = Int64(num)
		// Its connect as the first radio waits at the handshake gate, before Step 1.
		await manager.handshakeGate.acquire()
		let connecting = Task { try await manager.connect(to: dropped) }
		try await waitUntil { manager.connectAttempts[dropped.id] != nil }
		#expect(manager.connectAttempts[dropped.id]?.isFirst == true)

		await manager.stopBringingBack(Int64(num))
		manager.handshakeGate.release()
		_ = try? await connecting.value
		#expect(manager.activeConnection == nil, "it doesn't connect once the gate opens")
	}

	/// A, the preferred radio, dropped (not by the user), then B; B's connect as the first radio in
	/// A's place waits at the handshake gate, as if it had got as far as recording itself as the
	/// preferred radio. The caller releases the gate and awaits the task.
	private func standInAtTheGate() async throws -> (radios: TwoRadios, standIn: Task<Void, Never>) {
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		try await manager.closeConnection()
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		#expect(!manager.userRequestedConnectionCancellation)
		allowDiscovery(manager)
		await manager.handshakeGate.acquire()
		let standIn = Task { await manager.connectAsFirst(radios.secondDevice) }
		try await waitUntil { manager.connectAttempts[radios.secondDevice.id] != nil }
		PreferredRadio.set(radios.secondDevice)
		return (radios, standIn)
	}

	@Test("Disconnecting a radio while it connects as the first radio keeps it off; the radio that dropped still waits to come back (W-02, T472)")
	func cancelledFirstConnectKeepsItOff() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let (radios, standIn) = try await standInAtTheGate()
		let manager = radios.manager
		// A waits to be seen, as after any drop with several radios.
		manager.scheduleAdditionalRadioReconnect(radios.firstDevice)

		// The user disconnects B while it connects.
		await manager.disconnectRadio(radios.secondDevice.id)
		manager.handshakeGate.release()
		await standIn.value
		#expect(manager.activeConnection == nil)
		#expect(manager.additionalRadioReconnects[radios.firstDevice.id] != nil, "A still waits to come back")
		#expect(manager.additionalRadioReconnects[radios.secondDevice.id] == nil, "B doesn't")
		// Disconnected before its connect knew its number, B isn't brought back at the next launch
		// either (review V17 U2); A is.
		let firstNum = Int64(radios.firstNum), secondNum = Int64(radios.secondNum)
		let context = PersistenceController.shared.context
		#expect(try context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == secondNum })).first?.autoConnect == false)
		#expect(try context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == firstNum })).first?.autoConnect == true)
		endDiscovery(manager)
	}

	@Test("Removing a radio from Device Config while it connects as the first radio leaves the radio that dropped waiting to come back (T472)")
	func removeFirstConnectWhileItDownloads() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let firstNum = uniqueNodeNum(), standInNum = firstNum &+ 0x600
		// B never answers the config request, so its connect stays in progress past Step 1.
		var standInDevice = device()
		standInDevice.num = Int64(standInNum)
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: firstNum), radiosByIdentifier: [standInDevice.identifier: ScriptedRadio(nodeNum: standInNum, answersConfig: false)]))
		let firstDevice = device()
		try await manager.connect(to: firstDevice)
		// A drops (not the user), and waits to be seen.
		try await manager.closeConnection()
		allowDiscovery(manager)
		manager.scheduleAdditionalRadioReconnect(firstDevice)

		let standIn = Task { await manager.connectAsFirst(standInDevice) }
		try await waitUntil { manager.activeConnection?.device.id == standInDevice.id }
		#expect(manager.connectAttempts[standInDevice.id] != nil, "still connecting")

		await manager.removeRadio(Int64(standInNum))
		await standIn.value
		#expect(manager.activeConnection == nil)
		#expect(manager.additionalRadioReconnects[firstDevice.id] != nil, "A still waits to come back")
		let radioNum = Int64(firstNum)
		#expect(try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum })).first?.autoConnect == true)
		endDiscovery(manager)
	}
}

// MARK: - Dropped radios, reconnect loops and updates

extension MultiRadioConnectFlowTests {
	@Test("A radio connected only ever as the first radio is remembered, to come back on its own until the user disconnects it (T472)")
	func firstRadioIsRemembered() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let num = uniqueNodeNum()
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: num)))
		try await manager.connect(to: device())
		let radioNum = Int64(num)
		let context = PersistenceController.shared.context
		#expect(try context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum })).first?.autoConnect == true)

		try await disconnectFirstRadio(accessoryManager: manager)
		#expect(try context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum })).first?.autoConnect == false, "until the user disconnects it")
	}

	@Test("With several radios, the first radio that drops waits to come back as the others do, rather than through discovery's auto-connect of the preferred radio (T472)")
	func droppedFirstRadioWaits() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		#expect(manager.reconnectsEveryRadio)
		allowDiscovery(manager)

		// A, the first radio, drops (not the user).
		try await manager.closeConnection()
		#expect(manager.additionalRadioReconnects[radios.firstDevice.id] != nil, "A waits to be seen")
		#expect(!manager.awaitsFirstRadio, "discovery doesn't connect it as the preferred radio as well")
		endDiscovery(manager)
		await manager.disconnectRadio(radios.secondDevice.id)
		// Not waited for by other tests' launches in the shared store.
		await MeshPackets.shared.setRadioAutoConnect(nodeNum: Int64(radios.firstNum), false)
	}

	@Test("With several radios, the first radio that drops and comes back takes the first place again, rather than joining the others and leaving it empty (T472)")
	func droppedFirstRadioTakesItsPlaceBack() async throws {
		let saved = SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		allowDiscovery(manager)
		// A, the first radio, drops (not the user), and waits to be seen; B stays.
		try await manager.closeConnection()
		#expect(manager.additionalRadioReconnects[radios.firstDevice.id] != nil)
		#expect(manager.firstPlaceIsEmpty)

		manager.devices = [radios.firstDevice]
		manager.radioSeen(radios.firstDevice.id)
		try await waitUntil { manager.activeConnection?.device.id == radios.firstDevice.id && manager.connectAttempts[radios.firstDevice.id] == nil }
		#expect(manager.activeConnection?.device.id == radios.firstDevice.id, "A is the first radio again")
		#expect(manager.isConnected)
		#expect(manager.additionalRadios[radios.firstDevice.id] == nil, "not alongside")
		#expect(manager.additionalRadios[radios.secondDevice.id] != nil)
		endDiscovery(manager)
		await manager.disconnectRadio(radios.secondDevice.id)
		try await manager.disconnect()
		await MeshPackets.shared.setRadioAutoConnect(nodeNum: Int64(radios.firstNum), false)
	}

	@Test("The one window shows a first radio that dropped as coming back for a while, then, while its place stays empty, a radio still connected (T472)")
	func oneWindowAfterTheFirstRadioDrops() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		allowDiscovery(manager)
		// A drops, not by the user, to come back, and doesn't.
		try await manager.closeConnection()
		#expect(manager.oneWindowRadio(stored: nil) == .firstRadio, "shown coming back")
		let later = ContinuousClock.now + AccessoryManager.firstPlaceWindowGrace
		#expect(manager.oneWindowRadio(stored: nil, now: later) == RadioWindow(deviceId: radios.secondDevice.id), "the radio still connected, to work with")
		endDiscovery(manager)
		await manager.disconnectRadio(radios.secondDevice.id)
		await MeshPackets.shared.setRadioAutoConnect(nodeNum: Int64(radios.firstNum), false)
	}

	@Test("A first radio that drops as its connect is only recording it, its steps done, waits to come back and starts the window's grace, as any drop; one that drops during its steps is left to its connect (T472)")
	func firstRadioDroppingAsItsConnectEnds() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let manager = AccessoryManager(transports: [])
		manager.knownRadios = [StoredRadio(nodeNum: 0x0A0A, name: "A"), StoredRadio(nodeNum: 0x0B0B, name: "B")]
		var first = device()
		first.num = 0x0A0A
		var other = device()
		other.num = 0x0B0B
		other.connectionState = .connected
		manager.additionalRadios[other.id] = RadioSession(device: other, connection: ScriptedRadio(nodeNum: 0x0B0B))
		defer {
			manager.additionalRadioReconnects.values.forEach { $0.cancel() }
			manager.stopDiscovery()
			manager.connectAttempts.removeAll()
		}
		// A connected as the first radio, its connect still registered.
		func firstConnect(stepsFinished: Bool) {
			let session = RadioSession(device: first, connection: ScriptedRadio(nodeNum: 0x0A0A))
			let attempt = ConnectAttempt(device: first, isFirst: true)
			attempt.session = session
			attempt.stepsFinished = stepsFinished
			manager.connectAttempts[first.id] = attempt
			manager.activeConnection = session
		}

		// Its link drops once its steps are done, as its connect records it.
		firstConnect(stepsFinished: true)
		try await manager.closeConnection()
		#expect(manager.additionalRadioReconnects[first.id] != nil, "it waits to come back, as after any drop")
		#expect(manager.firstPlaceEmptiedAt != nil, "the one window shows it coming back")

		// A drop during its steps is a try of its connect, which retries or gives up.
		manager.additionalRadioReconnects.removeValue(forKey: first.id)?.cancel()
		manager.firstPlaceEmptiedAt = nil
		firstConnect(stepsFinished: false)
		try await manager.closeConnection()
		#expect(manager.additionalRadioReconnects[first.id] == nil)
		#expect(manager.firstPlaceEmptiedAt == nil)
	}

	@Test("With the first place empty, another device of a radio connected alongside isn't offered and doesn't take it; a first link there that reports that radio's number anyway fails, records nothing for it, and leaves the window's grace as it was (T472)")
	func firstPlaceIsntTakenByARadioAlreadyConnected() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let firstNum = uniqueNodeNum()
		let secondNum = firstNum &+ 0x100
		let secondDevice = device(), twin = device()
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: firstNum), radiosByIdentifier: [
			secondDevice.identifier: ScriptedRadio(nodeNum: secondNum),
			twin.identifier: ScriptedRadio(nodeNum: secondNum)
		]))
		try await manager.connect(to: device())
		try await manager.connectAdditionalRadio(secondDevice)
		// Radios other tests left remembered in the shared store aren't waited for.
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		allowDiscovery(manager)
		// A drops, not by the user; B stays.
		try await manager.closeConnection()
		#expect(manager.firstPlaceIsEmpty)

		// B's other device: its Bluetooth peripheral while it's connected over USB, say.
		manager.knownNodeNums[twin.id] = Int64(secondNum)
		#expect(manager.isOtherDeviceOfConnectedRadio(twin), "not offered under Add a Radio")
		#expect(!manager.mayConnectAsFirst(twin), "nor does a wait on it take the first place")

		// A first link there anyway, as at an address where the radio is only known once it reports.
		manager.knownNodeNums.removeValue(forKey: twin.id)
		let preferredId = PreferredRadio.peripheralId
		let emptied = ContinuousClock.now - .seconds(120)
		manager.firstPlaceEmptiedAt = emptied
		try await manager.connect(to: twin)
		#expect(manager.activeConnection == nil, "the first place stays empty")
		#expect(manager.additionalRadios[secondDevice.id] != nil, "B stays connected")
		#expect(PreferredRadio.peripheralId == preferredId, "not recorded as the preferred radio")
		#expect(await MeshPackets.shared.peripheralId(ofRadio: Int64(secondNum)) == secondDevice.id.uuidString, "nor as B's device")
		#expect(manager.firstPlaceEmptiedAt == emptied, "the window's grace runs from A's drop, not from the failed connect")
		endDiscovery(manager)
		await manager.disconnectRadio(secondDevice.id)
		await MeshPackets.shared.setRadioAutoConnect(nodeNum: Int64(firstNum), false)
	}

	@Test("A connect ending after the user's Disconnect of its radio doesn't remember the radio again: autoConnect stays off and the Disconnect recorded, the first radio's and one alongside; a radio alongside that drops on its own as its connect ends is remembered (T472)")
	func connectEndingAfterADisconnectKeepsIt() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let num = uniqueNodeNum()
		let radioNum = Int64(num)
		// Its row, as its MyInfo wrote it.
		let context = ModelContext(PersistenceController.shared.container)
		let row = MyInfoEntity()
		row.myNodeNum = radioNum
		context.insert(row)
		try context.save()
		defer {
			context.delete(row)
			try? context.save()
		}
		let manager = AccessoryManager(transports: [])
		var radio = device()
		radio.num = radioNum
		func endingConnect(isFirst: Bool) -> ConnectAttempt {
			let attempt = ConnectAttempt(device: radio, isFirst: isFirst)
			attempt.session = RadioSession(device: radio, connection: ScriptedRadio(nodeNum: num))
			attempt.stepsFinished = true
			return attempt
		}
		func autoConnect() throws -> Bool? {
			try ModelContext(PersistenceController.shared.container).fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum })).first?.autoConnect
		}

		// The first radio: the user's Disconnect lands as its connect ends.
		manager.userRequestedConnectionCancellation = true
		await manager.setRadioRemembered(radioNum, false)
		await manager.recordConnected(endingConnect(isFirst: true))
		#expect(try autoConnect() == false)
		#expect(UserDefaults.standard.radiosDisconnectedByUser.contains(radioNum))

		// A radio alongside the user disconnects as its connect ends.
		manager.userRequestedConnectionCancellation = false
		defer { manager.connectAttempts.removeAll() }
		let disconnected = endingConnect(isFirst: false)
		manager.connectAttempts[radio.id] = disconnected
		manager.additionalRadios[radio.id] = disconnected.session
		await manager.disconnectAdditionalRadio(radio.id, byUser: true)
		await manager.recordConnected(disconnected)
		#expect(try autoConnect() == false)
		#expect(UserDefaults.standard.radiosDisconnectedByUser.contains(radioNum))

		// Its connect on another device, ending as the user disconnects it here; a drop handled
		// meanwhile doesn't clear the user's stop.
		var elsewhere = device()
		elsewhere.num = radioNum
		let ending = ConnectAttempt(device: elsewhere, isFirst: false)
		ending.session = RadioSession(device: elsewhere, connection: ScriptedRadio(nodeNum: num))
		ending.stepsFinished = true
		let here = endingConnect(isFirst: false)
		manager.connectAttempts = [radio.id: here, elsewhere.id: ending]
		manager.additionalRadios[radio.id] = here.session
		await manager.disconnectAdditionalRadio(radio.id, byUser: true)
		await manager.disconnectAdditionalRadio(elsewhere.id)
		#expect(ending.isCancelled && ending.stoppedByUser)
		await manager.recordConnected(ending)
		#expect(try autoConnect() == false)
		#expect(UserDefaults.standard.radiosDisconnectedByUser.contains(radioNum))
		manager.connectAttempts.removeAll()

		// One that drops on its own as its connect ends, which cancels that connect too: it's
		// remembered, as every connect remembers its radio, and its wait brings it back.
		let dropped = endingConnect(isFirst: false)
		manager.connectAttempts[radio.id] = dropped
		manager.additionalRadios[radio.id] = dropped.session
		await manager.disconnectAdditionalRadio(radio.id)
		#expect(dropped.isCancelled)
		await manager.recordConnected(dropped)
		#expect(try autoConnect() == true)
		#expect(!UserDefaults.standard.radiosDisconnectedByUser.contains(radioNum))
	}

	@Test("Disconnecting the radios for Clear App Data or Restore Backup doesn't record the user's Disconnects (T472)")
	func storeReplacementRecordsNoDisconnect() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondNum = Int64(radios.secondNum)

		await manager.disconnectAllAdditionalRadios()
		#expect(manager.additionalRadios.isEmpty)
		#expect(!UserDefaults.standard.radiosDisconnectedByUser.contains(secondNum))
		let stored = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == secondNum })).first
		#expect(stored?.autoConnect == true)
		try await manager.disconnect()
		for radioNum in [Int64(radios.firstNum), secondNum] {
			await MeshPackets.shared.setRadioAutoConnect(nodeNum: radioNum, false)
		}
	}

	@Test("With several radios, the user's Disconnect keeps a radio off across a relaunch, the preferred one too, until the user connects it again (W-02, T472)")
	func disconnectHoldsAcrossLaunches() async throws {
		let saved = SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		// B drops; then the user disconnects A, the preferred radio, with nothing else connected.
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		try await disconnectFirstRadio(accessoryManager: manager)
		#expect(PreferredRadio.peripheralId == radios.firstDevice.id.uuidString)

		// The next launch: a new manager on the same store.
		let relaunched = makeManager(radios.transport)
		await relaunched.awaitRememberedRadios()
		#expect(relaunched.reconnectsEveryRadio)
		#expect(!relaunched.awaitsFirstRadio, "discovery doesn't connect A as the preferred radio")
		#expect(relaunched.additionalRadioReconnects[radios.firstDevice.id] == nil, "nor does a wait")
		#expect(relaunched.additionalRadioReconnects[radios.secondDevice.id] != nil, "B, which dropped, comes back")

		// The user's Connect undoes the Disconnect, from now on and at later launches.
		try await relaunched.connectPickedRadio(radios.firstDevice, radioNum: Int64(radios.firstNum), isSwitchingRadio: .constant(false), router: Router(), windowRadio: .firstRadio, selectWindowRadio: SelectWindowRadioAction { _ in })
		#expect(relaunched.activeConnection?.device.id == radios.firstDevice.id)
		let firstNum = Int64(radios.firstNum)
		#expect(try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == firstNum })).first?.autoConnect == true)
		relaunched.additionalRadioReconnects.values.forEach { $0.cancel() }
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await relaunched.disconnect()
		for radioNum in [firstNum, Int64(radios.secondNum)] {
			await MeshPackets.shared.setRadioAutoConnect(nodeNum: radioNum, false)
		}
	}

	@Test("With one radio, the user's Disconnect keeps it off across a relaunch too, shown not connected, until the user connects it again, which remembers it (T472)")
	func onlyRadioDisconnectHoldsAcrossLaunches() async throws {
		let saved = SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = uniqueNodeNum()
		let radioNum = Int64(num)
		let transport = ScriptedTransport(radio: ScriptedRadio(nodeNum: num))
		let manager = makeManager(transport)
		let only = device()
		try await manager.connect(to: only)
		try await disconnectFirstRadio(accessoryManager: manager)
		// Radios other tests left remembered in the shared store aren't waited for.
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		func autoConnect() throws -> Bool? {
			try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum })).first?.autoConnect
		}
		#expect(try autoConnect() == false, "the user's Disconnect")
		#expect(UserDefaults.standard.radiosDisconnectedByUser.contains(radioNum), "recorded as the user's")
		#expect(PreferredRadio.peripheralId == only.id.uuidString)

		// The next launch: a new manager on the same store, with this one radio (the shared store
		// holds other tests' radios), at the first load of the store's radios.
		let relaunched = makeManager(transport)
		relaunched.knownRadios = [StoredRadio(nodeNum: radioNum, name: "Only")]
		relaunched.knownNodeNums[only.id] = radioNum
		let records = await MeshPackets.shared.radioConnectRecords()
		relaunched.keepOnlyRadioOffIfDisconnected(records)
		#expect(relaunched.userRequestedConnectionCancellation)
		allowDiscovery(relaunched)
		relaunched.devices = [only]
		#expect(!relaunched.awaitsFirstRadio, "discovery doesn't connect it")
		relaunched.preferredAutoConnectDecided()
		try await Task.sleep(for: .milliseconds(200))
		#expect(relaunched.connectAttempts.isEmpty && relaunched.activeConnection == nil)
		let row = try #require(relaunched.offlineRadio(only.id))
		#expect(relaunched.status(of: row) == .notConnected, "Not connected, with Connect, not waiting")
		#expect(!relaunched.isComingBack(only.id))

		// The user's Connect undoes it, from now on and at later launches.
		try await relaunched.connectPickedRadio(only, isSwitchingRadio: .constant(false), router: Router(), windowRadio: .firstRadio, selectWindowRadio: SelectWindowRadioAction { _ in })
		#expect(relaunched.activeConnection?.device.id == only.id)
		#expect(!relaunched.userRequestedConnectionCancellation)
		#expect(try autoConnect() == true)
		#expect(!UserDefaults.standard.radiosDisconnectedByUser.contains(radioNum))
		endDiscovery(relaunched)
		try await relaunched.disconnect()
		await MeshPackets.shared.setRadioAutoConnect(nodeNum: radioNum, false)
	}

	@Test("After an update from main, a single radio whose row has no last connect and autoConnect off still connects on its own: only the user's recorded Disconnect keeps it off (T472)")
	func onlyRadioFromMainConnects() async throws {
		let saved = SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = uniqueNodeNum()
		let radioNum = Int64(num)
		let only = device()
		// `main`'s row: no `lastConnected`, `autoConnect` at its default.
		let context = PersistenceController.shared.context
		let row = MyInfoEntity()
		row.myNodeNum = radioNum
		row.peripheralId = only.id.uuidString
		context.insert(row)
		try context.save()
		#expect(row.autoConnect == false)
		PreferredRadio.set(Device(id: only.id, name: "Only", transportType: .tcp, identifier: only.identifier, num: radioNum))

		// The first launch with this build: no radio connected with it yet.
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: num)))
		manager.knownRadios = []
		manager.keepOnlyRadioOffIfDisconnected(await MeshPackets.shared.radioConnectRecords())
		#expect(!manager.userRequestedConnectionCancellation)
		allowDiscovery(manager)
		manager.devices = [only]
		#expect(manager.awaitsFirstRadio)
		manager.preferredAutoConnectDecided()
		try await waitUntil { manager.activeConnection?.device.id == only.id && manager.connectAttempts[only.id] == nil }
		#expect(manager.activeConnection?.device.id == only.id, "discovery connects it, as on main")
		endDiscovery(manager)
		try await manager.disconnect()
		await MeshPackets.shared.setRadioAutoConnect(nodeNum: radioNum, false)
	}

	@Test("At launch only a single radio the user disconnected is kept off: not one never disconnected, also with autoConnect off as in a store from main, nor with several radios, nor while a radio connects (T472)")
	func onlyRadioKeptOffWhenDisconnected() {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let manager = AccessoryManager(transports: [])
		let only = device()
		PreferredRadio.peripheralId = only.id.uuidString
		PreferredRadio.nodeNum = 0x0A0A
		let records = [MeshPackets.RadioConnectRecord(nodeNum: 0x0A0A, peripheralId: only.id.uuidString, transport: TransportType.tcp.rawValue, autoConnect: false)]
		manager.knownRadios = [StoredRadio(nodeNum: 0x0A0A, name: "Only")]
		manager.keepOnlyRadioOffIfDisconnected(records, disconnected: [])
		#expect(!manager.userRequestedConnectionCancellation, "not disconnected by the user: discovery connects it, as on main")

		manager.knownRadios.append(StoredRadio(nodeNum: 0x0B0B, name: "Other"))
		manager.keepOnlyRadioOffIfDisconnected(records, disconnected: [0x0A0A])
		#expect(!manager.userRequestedConnectionCancellation, "several radios: each wait decides")

		manager.knownRadios.removeLast()
		manager.connectAttempts[only.id] = ConnectAttempt(device: only)
		manager.keepOnlyRadioOffIfDisconnected(records, disconnected: [0x0A0A])
		#expect(!manager.userRequestedConnectionCancellation, "the user's Connect, or iOS's restore, is connecting it")
		manager.connectAttempts.removeAll()

		// The preferred radio known by its device alone.
		PreferredRadio.nodeNum = 0
		manager.keepOnlyRadioOffIfDisconnected(records, disconnected: [0x0A0A])
		#expect(manager.userRequestedConnectionCancellation)
	}

	@Test("Disconnect on a radio alongside that isn't connected turns off its reconnect at the next launch")
	func disconnectDroppedRadioForgetsIt() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		// B drops: it stays remembered, to come back.
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		let secondNum = Int64(radios.secondNum)
		let context = PersistenceController.shared.context
		#expect(try context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == secondNum })).first?.autoConnect == true)

		await manager.disconnectRadio(radios.secondDevice.id)
		#expect(try context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == secondNum })).first?.autoConnect == false)
		try await manager.disconnect()
	}

	@Test("Disconnect during the handshake on a manual TCP address turns off the reconnect at the next launch of the radio last known there (review V17 U2)")
	func disconnectDuringAnAddressHandshakeForgetsItsRadio() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondNum = Int64(radios.secondNum)
		let context = PersistenceController.shared.context
		// B drops, and connects again at its manual TCP address; its MyInfo hasn't come yet.
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		let manual = Device(id: UUID(), name: "Manual", transportType: .tcp, identifier: "10.0.0.9:4403", num: secondNum, isManualConnection: true)
		manager.knownNodeNums[manual.id] = secondNum
		manager.connectAttempts[manual.id] = ConnectAttempt(device: manual, isFirst: false)
		#expect(manager.radioNumsNow[manual.id] == nil)

		await manager.disconnectRadio(manual.id)
		manager.connectAttempts[manual.id] = nil
		#expect(try context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == secondNum })).first?.autoConnect == false)
		try await manager.disconnect()
	}

	@Test("Clear App Data or a restore while a radio connects as the first radio leaves nothing to reconnect, as on main")
	func resetDuringAFirstConnectKeepsTheFlag() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let (radios, standIn) = try await standInAtTheGate()
		let manager = radios.manager

		// What Clear App Data and Restore Backup do.
		await manager.disconnectAllAdditionalRadios()
		try await manager.disconnect()
		manager.handshakeGate.release()
		await standIn.value
		#expect(manager.activeConnection == nil)
		#expect(manager.userRequestedConnectionCancellation, "discovery doesn't reconnect into the store")
		#expect(manager.additionalRadioReconnects.isEmpty, "nor does a wait")
		endDiscovery(manager)
	}

	/// The user's Connect on radio A while B, `standInAtTheGate`'s, connects as the first radio.
	private func pickFirstRadio(_ radios: TwoRadios) -> Task<Void, Error> {
		Task {
			try await radios.manager.connectPickedRadio(radios.firstDevice, radioNum: Int64(radios.firstNum), isSwitchingRadio: .constant(false), router: Router(), windowRadio: .firstRadio, selectWindowRadio: SelectWindowRadioAction { _ in })
		}
	}

	@Test("With several radios, Connect on a radio while another connects as the first radio joins that connect, rather than switching away from it as the user's Disconnect of it (T472)")
	func connectJoinsAFirstConnect() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let (radios, standIn) = try await standInAtTheGate()
		let manager = radios.manager
		#expect(manager.reconnectsEveryRadio)
		var told: [UUID] = []
		let subscription = manager.radioDisconnectedByUser.sink { told.append($0) }
		defer { subscription.cancel() }

		let pick = pickFirstRadio(radios)
		try await waitUntil { manager.connectAttempts[radios.firstDevice.id] != nil }
		#expect(manager.connectAttempts[radios.firstDevice.id]?.isFirst == false, "A joins B's connect")
		manager.handshakeGate.release()
		await standIn.value
		try await pick.value

		#expect(manager.activeConnection?.device.id == radios.secondDevice.id, "B, connecting first, isn't switched away from")
		#expect(manager.additionalRadios[radios.firstDevice.id] != nil, "A connected alongside it")
		#expect(told.isEmpty, "nor taken for the user's Disconnect of B")
		endDiscovery(manager)
		await manager.disconnectRadio(radios.firstDevice.id)
		try await manager.disconnect()
	}

	@Test("With several radios, Connect on a radio while another's connect as the first radio fails connects it as the first radio, without an error, and the other goes on waiting (T472)")
	func connectTakesTheFirstPlaceAfterAFailedFirstConnect() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let (radios, standIn) = try await standInAtTheGate()
		let manager = radios.manager
		var told: [UUID] = []
		let subscription = manager.radioDisconnectedByUser.sink { told.append($0) }
		defer { subscription.cancel() }

		let pick = pickFirstRadio(radios)
		try await waitUntil { manager.connectAttempts[radios.firstDevice.id] != nil }
		#expect(manager.connectAttempts[radios.firstDevice.id]?.isFirst == false, "A waits to join B's connect")
		// B's connect fails, here at Step 1, while A waits for its turn to join it.
		radios.transport.failConnects(to: radios.secondDevice, with: AccessoryError.connectionFailed("Out of range"))
		manager.handshakeGate.release()
		await standIn.value
		try await pick.value

		#expect(manager.activeConnection?.device.id == radios.firstDevice.id, "A took the first place")
		#expect(manager.radioConnectErrors[radios.firstDevice.id] == nil)
		#expect(manager.additionalRadioReconnects[radios.secondDevice.id] != nil, "B goes on waiting to come back")
		#expect(told.isEmpty)
		endDiscovery(manager)
		try await manager.disconnect()
		await MeshPackets.shared.setRadioAutoConnect(nodeNum: Int64(radios.secondNum), false)
	}

	@Test("Disconnect stops a reconnect loop of the radio it disconnects")
	func disconnectStopsItsLoop() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: uniqueNodeNum())))
		let only = device()
		try await manager.connect(to: only)
		manager.scheduleAdditionalRadioReconnect(only)
		try await disconnectFirstRadio(accessoryManager: manager)
		#expect(manager.additionalRadioReconnects[only.id] == nil)
	}

	@Test("A reconnect loop that's replaced doesn't remove the new loop when it ends")
	func replacedLoopKeepsTheNewOne() async throws {
		let manager = AccessoryManager(transports: [])
		let dropped = device()
		manager.scheduleAdditionalRadioReconnect(dropped)
		manager.additionalRadioReconnects.removeValue(forKey: dropped.id)?.cancel()
		manager.scheduleAdditionalRadioReconnect(dropped)
		try await Task.sleep(for: .milliseconds(200))
		#expect(manager.additionalRadioReconnects[dropped.id] != nil)
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
	}

	@Test("With the first radio dropped, the other radio dropping comes back as the first radio, and the first is remembered to join it")
	func lastRadioComesBackAsFirst() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		// The first radio drops (not the user), then the other one.
		try await manager.closeConnection()
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		#expect(manager.connectedRadioCount == 0)
		allowDiscovery(manager)
		manager.devices = [radios.secondDevice]

		manager.scheduleAdditionalRadioReconnect(radios.secondDevice)
		try await waitUntil { manager.activeConnection?.device.id == radios.secondDevice.id && manager.connectAttempts[radios.secondDevice.id] == nil }
		#expect(manager.activeConnection?.device.id == radios.secondDevice.id, "connected, its connect finished")
		#expect(manager.isConnected)
		let firstNum = Int64(radios.firstNum)
		let first = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == firstNum })).first
		#expect(first?.autoConnect == true, "the first radio joins when it's back")
		endDiscovery(manager)
		for deviceId in Array(manager.additionalRadios.keys) {
			await manager.disconnectRadio(deviceId)
		}
		try await manager.disconnect()
	}

	@Test("Picking a radio being brought back, with none connected, keeps the preferred radio that dropped, to join when it's back (T469)")
	func pickedRadioKeepsTheAwayPreferredRadio() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		// A, the preferred radio, drops (not the user), then B, which waits to be seen.
		try await manager.closeConnection()
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		manager.scheduleAdditionalRadioReconnect(radios.secondDevice)
		#expect(manager.connectedRadioCount == 0)

		// The user picks B from the radios found.
		await switchToDevice(radios.secondDevice, accessoryManager: manager, appState: manager.appState, router: Router())

		#expect(manager.activeConnection?.device.id == radios.secondDevice.id)
		#expect(PreferredRadio.peripheralId == radios.secondDevice.id.uuidString)
		let firstNum = Int64(radios.firstNum)
		let first = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == firstNum })).first
		#expect(first?.autoConnect == true, "A stays one of the user's radios and joins B when it's back; otherwise it's neither preferred nor remembered, and nothing brings it back")
		endDiscovery(manager)
		try await manager.disconnect()
	}

	@Test("Picking another of the user's radios, with none connected, keeps the preferred radio that dropped, to join when it's back (T469)")
	func pickedRadioWithoutAWaitKeepsTheAwayPreferredRadio() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		// A, the preferred radio, drops (not the user), then B, which nothing brings back.
		try await manager.closeConnection()
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		#expect(manager.additionalRadioReconnects[radios.secondDevice.id] == nil)
		#expect(manager.hasSeveralRadios)

		// The user picks B from the radios found.
		await switchToDevice(radios.secondDevice, accessoryManager: manager, appState: manager.appState, router: Router())

		#expect(manager.activeConnection?.device.id == radios.secondDevice.id)
		let firstNum = Int64(radios.firstNum)
		let first = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == firstNum })).first
		#expect(first?.autoConnect == true, "adding B doesn't replace A, which joins B when it's back")
		endDiscovery(manager)
		try await manager.disconnect()
	}

	@Test("A radio the user disconnected stays off while another radio connects in the first place and fails; the one that failed waits to be seen again (W-02, T472)")
	func failedFirstConnectKeepsTheUsersDisconnect() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		// B drops; then the user disconnects A, the preferred radio, with nothing else connected.
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		try await disconnectFirstRadio(accessoryManager: manager)
		#expect(PreferredRadio.peripheralId == radios.firstDevice.id.uuidString)
		allowDiscovery(manager)

		// B comes back in the first place and fails at Step 1, then again.
		radios.transport.failConnects(with: AccessoryError.connectionFailed("Out of range"))
		await manager.connectAsFirst(radios.secondDevice)
		#expect(manager.activeConnection == nil)
		#expect(manager.additionalRadioReconnects[radios.secondDevice.id] != nil, "B waits to be seen again, as after a drop")
		#expect(manager.radioConnectErrors[radios.secondDevice.id] != nil, "its row says why it failed")
		await manager.connectAsFirst(radios.secondDevice)
		#expect(!manager.awaitsFirstRadio, "discovery doesn't connect A")
		#expect(manager.additionalRadioReconnects[radios.firstDevice.id] == nil, "nor does a wait")
		let firstNum = Int64(radios.firstNum)
		let first = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == firstNum })).first
		#expect(first?.autoConnect == false, "nor the next launch")
		endDiscovery(manager)
	}

	@Test("Removing the away preferred radio while another radio connects as the first radio stops it being the preferred radio, also once that connect fails (T471)")
	func removingTheAwayPreferredRadioDuringAStandIn() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		// A, the preferred radio, drops (not the user), then B, which connects in A's place.
		try await manager.closeConnection()
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		allowDiscovery(manager)
		await manager.handshakeGate.acquire()
		let standIn = Task { await manager.connectAsFirst(radios.secondDevice) }
		try await waitUntil { manager.connectAttempts[radios.secondDevice.id] != nil }
		// As B's MyInfo gives the preferred radio its number before Step 5 records B.
		PreferredRadio.nodeNum = Int64(radios.secondNum)

		// The user removes A meanwhile; its data waits for B's handshake.
		let firstNum = Int64(radios.firstNum)
		let removal = Task { await manager.removeRadio(firstNum) }
		try await waitUntil { manager.knownNodeNums[radios.firstDevice.id] == nil }
		#expect(PreferredRadio.peripheralId != radios.firstDevice.id.uuidString, "discovery doesn't connect A once it's removed")

		// B's connect then fails, here at Step 1.
		radios.transport.failConnects(with: AccessoryError.connectionFailed("Out of range"))
		manager.handshakeGate.release()
		await standIn.value
		await removal.value
		#expect(PreferredRadio.peripheralId != radios.firstDevice.id.uuidString)
		#expect(PreferredRadio.nodeNum != firstNum, "nor is A's number put back")
		endDiscovery(manager)
	}

	@Test("Automatically Connect turned on again connects the preferred radio discovery lists, rather than waiting for discovery to report it anew (T470)")
	func turningAutomaticConnectOnConnectsTheListedPreferredRadio() async throws {
		let saved = SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = uniqueNodeNum()
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: num)))
		let only = device()
		try await manager.connect(to: only)
		// It drops, not by the user, and discovery lists it, as when it was seen while the setting was off.
		try await manager.closeConnection()
		manager.updateState(.discovering)
		// The user's only radio: discovery's auto-connect of the preferred radio brings it back, as on
		// `main` (the shared store holds other tests' radios).
		manager.knownRadios = [StoredRadio(nodeNum: Int64(num), name: "Only")]
		manager.devices = [only]
		allowDiscovery(manager)
		#expect(manager.awaitsFirstRadio)

		manager.automaticConnectChanged()
		try await waitUntil { manager.activeConnection?.device.id == only.id && manager.connectAttempts[only.id] == nil }
		#expect(manager.activeConnection?.device.id == only.id)
		endDiscovery(manager)
		try await manager.disconnect()
	}

	@Test("With one radio, its auto-connect once the store's radios are loaded also connects it when discovery found it with the app in the background, which doesn't list it, as on main (T472)")
	func preferredRadioFoundInTheBackgroundConnects() async throws {
		let saved = SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let num = uniqueNodeNum()
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: num)))
		let only = device()
		PreferredRadio.set(Device(id: only.id, name: "Only", transportType: .tcp, identifier: only.identifier, num: Int64(num)))
		manager.knownRadios = [StoredRadio(nodeNum: Int64(num), name: "Only")]
		// Found before the radios were loaded, in the background: kept, not listed.
		manager.recentlyDiscoveredDevices[only.id] = only
		allowDiscovery(manager)
		#expect(manager.awaitsFirstRadio)

		manager.preferredAutoConnectDecided()
		try await waitUntil { manager.activeConnection?.device.id == only.id && manager.connectAttempts[only.id] == nil }
		#expect(manager.activeConnection?.device.id == only.id)
		endDiscovery(manager)
		try await manager.disconnect()
	}

	@Test("A radio that dropped comes back as the first radio after the user disconnected the first one, which stays off")
	func droppedRadioComesBackWithoutTheDisconnectedOne() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		// B drops first; then the user disconnects A, the preferred radio, with nothing else connected.
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		try await disconnectFirstRadio(accessoryManager: manager)
		#expect(PreferredRadio.peripheralId == radios.firstDevice.id.uuidString, "no other radio was connected to take it")
		allowDiscovery(manager)
		manager.devices = [radios.secondDevice]

		manager.scheduleAdditionalRadioReconnect(radios.secondDevice)
		try await waitUntil { manager.activeConnection?.device.id == radios.secondDevice.id && manager.connectAttempts[radios.secondDevice.id] == nil }
		#expect(manager.activeConnection?.device.id == radios.secondDevice.id, "connected, its connect finished")
		#expect(manager.isConnected)
		let firstNum = Int64(radios.firstNum)
		let first = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == firstNum })).first
		#expect(first?.autoConnect == false, "not remembered: the user disconnected it")
		endDiscovery(manager)
		try await manager.disconnect()
	}

	@Test("Disconnecting every radio alongside, for Clear App Data or a restore, also stops the ones being brought back")
	func disconnectAllStopsTheDropped() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		// B dropped and is being brought back; a remembered radio waits to be seen.
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		manager.scheduleAdditionalRadioReconnect(radios.secondDevice)
		manager.scheduleAdditionalRadioReconnect(device())

		await manager.disconnectAllAdditionalRadios()
		#expect(manager.additionalRadioReconnects.isEmpty)
		try await manager.disconnect()
	}

	@Test("A dropped radio waits rather than taking the first place during a switch, an OTA, an update of the first radio, a store reset, with a first radio connected, connecting or claimed, after the user's Disconnect of it, or at the radio limit; it takes the first place a drop left empty (T472)")
	func droppedRadioWaitsWhenItShould() {
		let manager = AccessoryManager(transports: [])
		let dropped = device()
		#expect(manager.mayConnectAsFirst(dropped))
		manager.isSwitchingDevices = true
		#expect(!manager.mayConnectAsFirst(dropped))
		manager.isSwitchingDevices = false
		manager.otaInProgress = true
		#expect(!manager.mayConnectAsFirst(dropped))
		manager.otaInProgress = false
		manager.firstRadioReleasedForUpdate = true
		#expect(!manager.mayConnectAsFirst(dropped))
		manager.firstRadioReleasedForUpdate = false
		manager.appState = AppState()
		manager.appState.isDatabaseResetting = true
		#expect(!manager.mayConnectAsFirst(dropped), "not while the store is replaced")
		manager.appState.isDatabaseResetting = false
		#expect(manager.mayConnectAsFirst(dropped))
		var other = device()
		other.num = 0x0A0A
		let otherSession = RadioSession(device: other, connection: ScriptedRadio(nodeNum: 0x0A0A))
		manager.additionalRadios[other.id] = otherSession
		#expect(manager.mayConnectAsFirst(dropped), "the first radio's place is empty after a drop: it takes it rather than joining the other")
		manager.userRequestedConnectionCancellation = true
		#expect(!manager.mayConnectAsFirst(dropped), "after the user's Disconnect of the first radio its place stays empty: it joins the other (D-19)")
		manager.userRequestedConnectionCancellation = false
		for num in 1..<AccessoryManager.maxConnectedRadios {
			var more = device()
			more.num = 0x0C00 + Int64(num)
			manager.additionalRadios[more.id] = RadioSession(device: more, connection: ScriptedRadio(nodeNum: UInt32(0x0C00 + num)))
		}
		#expect(!manager.mayConnectAsFirst(dropped), "no room for another radio")
		manager.additionalRadios = [other.id: otherSession]
		manager.firstConnectClaim = UUID()
		#expect(!manager.mayConnectAsFirst(dropped), "another radio has claimed the first place")
		manager.firstConnectClaim = nil
		let connecting = device()
		manager.connectAttempts[connecting.id] = ConnectAttempt(device: connecting, isFirst: true)
		#expect(!manager.mayConnectAsFirst(dropped), "another radio is connecting in the first place")
		manager.connectAttempts.removeAll()
		manager.activeConnection = RadioSession(device: device(), connection: ScriptedRadio(nodeNum: 0x0B0B))
		#expect(!manager.mayConnectAsFirst(dropped), "with a first radio connected it joins it instead")
	}

	@Test("A window whose radio is off still knows which radio it is, and sends through it")
	func windowKeepsItsRadioWhileOff() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let second = RadioWindow(deviceId: radios.secondDevice.id)

		await manager.disconnectRadio(radios.secondDevice.id)
		#expect(manager.session(for: second) == nil)

		#expect(manager.radioNodeNum(for: second) == Int64(radios.secondNum), "Settings keeps its radio")
		#expect(manager.sendingRadio(for: second) == Int64(radios.secondNum), "a send fails rather than using the other radio")
		#expect(!manager.isVersionSupported(forVersion: "9.0.0", for: second), "its own firmware, not the other radio's")
		#expect(manager.isVersionSupported(forVersion: "2.5.0", for: second))
		try await manager.disconnect()
	}

	@Test("A firmware update releases only its radio, keeps its window, and brings it back")
	func releaseForUpdate() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		var disconnected: [UUID] = []
		let subscription = manager.radioDisconnectedByUser.sink { disconnected.append($0) }
		defer { subscription.cancel() }
		let firstSession = try #require(manager.activeConnection)

		try await manager.releaseRadioForUpdate(radios.secondDevice.id)
		#expect(manager.additionalRadios[radios.secondDevice.id] == nil)
		#expect(manager.activeConnection === firstSession, "the first radio isn't touched")
		#expect(await radios.first.disconnects == 0)
		#expect(disconnected.isEmpty, "its window stays open")
		let secondNum = Int64(radios.secondNum)
		let second = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == secondNum })).first
		#expect(second?.autoConnect == true, "still remembered")

		manager.reclaimRadioAfterUpdate(radios.secondDevice)
		#expect(manager.additionalRadioReconnects[radios.secondDevice.id] != nil)
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }

		try await manager.releaseRadioForUpdate(radios.firstDevice.id)
		#expect(manager.activeConnection == nil)
		#expect(disconnected.isEmpty, "the first radio's window stays too")
	}

	@Test("The one window stays on the first radio while it's released for an update; a Disconnect still shows the other")
	func updateKeepsTheOneWindow() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager

		try await manager.releaseRadioForUpdate(radios.firstDevice.id)
		#expect(manager.activeConnection == nil)
		#expect(manager.additionalRadios[radios.secondDevice.id] != nil, "the other stays connected")
		#expect(manager.oneWindowRadio(stored: nil) == .firstRadio, "not switched to the other radio")
		#expect(manager.oneWindowRadio(stored: radios.firstDevice.id) == .firstRadio)

		// The update sheet closes, whether the update worked or not, as its `releaseRadio()` does: the
		// first radio's place isn't held any more (review V14 P4), and the window stays.
		#expect(manager.firstRadioReleasedForUpdate)
		manager.userRequestedConnectionCancellation = false
		manager.reclaimRadioAfterUpdate(radios.firstDevice)
		#expect(!manager.firstRadioReleasedForUpdate)
		#expect(manager.oneWindowRadio(stored: nil) == .firstRadio, "still not switched")

		try await manager.disconnect()
		#expect(manager.oneWindowRadio(stored: nil) == RadioWindow(deviceId: radios.secondDevice.id), "the user's Disconnect")
		await manager.disconnectRadio(radios.secondDevice.id)
	}

	@Test("The app's own connect work runs for a radio connected with no other")
	func onlyConnectedRadio() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let first = try #require(manager.activeConnection)
		let second = try #require(manager.additionalRadios[radios.secondDevice.id])

		#expect(!manager.isOnlyConnectedRadio(first), "another radio is connected")
		#expect(!manager.isOnlyConnectedRadio(second))
		#expect(!manager.isOnlyConnectedRadio(nil))
		#expect(manager.locationTask != nil, "the position loop runs for both")

		await manager.disconnectAdditionalRadio(radios.secondDevice.id, byUser: true)
		#expect(manager.isOnlyConnectedRadio(first))
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await manager.disconnect()
	}

	@Test("Every radio's connection reads the same way, the first or another")
	func linkStatusForEveryRadio() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager

		for id in [radios.firstDevice.id, radios.secondDevice.id] {
			let status = manager.linkStatus(of: id)
			#expect(status.state == .subscribed)
			#expect(status.canDisconnect)
			#expect(status.attention == nil)
			#expect(status.lastError == nil)
		}
		#expect(manager.firstDeviceId == radios.firstDevice.id)

		// The other radio shows its own attention; the first radio's comes from the
		// manager's firmware gate.
		let second = try #require(manager.additionalRadios[radios.secondDevice.id])
		manager.setAttention(.firmwareTooOld(version: "2.3.0"), for: second)
		#expect(manager.linkStatus(of: radios.secondDevice.id).firmwareUpdateRequired)
		#expect(!manager.linkStatus(of: radios.firstDevice.id).firmwareUpdateRequired)
		manager.firmwareUpdateRequired = true
		#expect(manager.linkStatus(of: radios.firstDevice.id).firmwareUpdateRequired)
		manager.firmwareUpdateRequired = false
		manager.setAttention(nil, for: second)

		let unknown = manager.linkStatus(of: UUID())
		#expect(unknown.state == .idle)
		#expect(!unknown.canDisconnect)
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await manager.disconnect()
	}

	@Test("After Disconnect on the first radio, the radio alongside that becomes the preferred one still reads as connected")
	func preferredRadioAlongsideReadsAsConnected() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager

		await manager.disconnectRadio(radios.firstDevice.id)
		#expect(PreferredRadio.peripheralId == radios.secondDevice.id.uuidString, "handed over (review V12 Y3)")
		#expect(manager.firstDeviceId == nil, "the manager's own state isn't its")
		let status = manager.linkStatus(of: radios.secondDevice.id)
		#expect(status.isConnected)
		#expect(status.canDisconnect)
		#expect(manager.hasFinishedConnecting(radios.secondDevice.id))
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		await manager.disconnectRadio(radios.secondDevice.id)
	}
}

// MARK: - Showing another radio without reconnecting (T072)

extension MultiRadioConnectFlowTests {
	private struct TwoRadios {
		let manager: AccessoryManager
		let transport: ScriptedTransport
		let first: ScriptedRadio
		let second: ScriptedRadio
		let firstDevice: Device
		let secondDevice: Device
		let firstNum: UInt32
		let secondNum: UInt32
	}

	/// Radio A connected and first, radio B connected alongside it.
	private func connectTwoRadios() async throws -> TwoRadios {
		let firstNum = uniqueNodeNum()
		let secondNum = firstNum &+ 0x200
		let first = ScriptedRadio(nodeNum: firstNum)
		let second = ScriptedRadio(nodeNum: secondNum, firmwareVersion: "2.7.9.1234567")
		let secondDevice = device()
		let transport = ScriptedTransport(radio: first, radiosByIdentifier: [secondDevice.identifier: second])
		let manager = makeManager(transport)
		let firstDevice = device()
		try await manager.connect(to: firstDevice)
		try await manager.connectAdditionalRadio(secondDevice)
		return TwoRadios(manager: manager, transport: transport, first: first, second: second, firstDevice: firstDevice, secondDevice: secondDevice, firstNum: firstNum, secondNum: secondNum)
	}

	@Test("Showing another radio in the window reconnects neither radio, and each radio's events stay its own")
	func showAnotherRadioWithoutReconnecting() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let firstSession = try #require(manager.activeConnection)
		let secondSession = try #require(manager.additionalRadios[radios.secondDevice.id])
		let firstRequests = await radios.first.sent.count
		let secondRequests = await radios.second.sent.count

		// What the window's radio menu or Connect's Show This Radio set (T324).
		let window = manager.oneWindowRadio(stored: radios.secondDevice.id)

		#expect(manager.session(for: window) === secondSession)
		#expect(manager.nodeNum(for: window) == Int64(radios.secondNum))
		#expect(manager.activeConnection === firstSession, "the connections don't change")
		#expect(await radios.first.disconnects == 0)
		#expect(await radios.second.disconnects == 0)
		#expect(await radios.first.sent.count == firstRequests)
		#expect(await radios.second.sent.count == secondRequests)

		// An error from the second radio ends only that radio.
		await radios.second.emit(.error(AccessoryError.disconnected("Link lost")))
		try await waitUntil { manager.additionalRadios[radios.secondDevice.id] == nil }
		#expect(manager.additionalRadios[radios.secondDevice.id] == nil)
		#expect(manager.activeConnection === firstSession)
		#expect(await radios.first.disconnects == 0)
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await manager.disconnect()
	}

	@Test("Disconnect on the first radio leaves the other as it is, and the one window shows it")
	func disconnectFirstLeavesTheOther() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondSession = try #require(manager.additionalRadios[radios.secondDevice.id])

		try await disconnectFirstRadio(accessoryManager: manager)

		#expect(manager.activeConnection == nil, "nothing takes its place (D-19)")
		#expect(manager.additionalRadios[radios.secondDevice.id] === secondSession)
		#expect(await radios.first.disconnects == 1)
		#expect(await radios.second.disconnects == 0)
		#expect(manager.oneWindowRadio(stored: nil) == RadioWindow(deviceId: radios.secondDevice.id))
		let firstNum = Int64(radios.firstNum)
		let first = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == firstNum })).first
		#expect(first?.autoConnect == false, "a radio the user disconnected isn't brought back")
		#expect(PreferredRadio.peripheralId == radios.secondDevice.id.uuidString, "nor at the next launch: the other is the preferred radio")
		#expect(PreferredRadio.nodeNum == Int64(radios.secondNum))
		await manager.disconnectRadio(radios.secondDevice.id)
	}

	@Test("Disconnect on the only radio, from Shortcuts too, leaves it the preferred radio, as on main")
	func disconnectOnlyRadioStaysPreferred() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let num = uniqueNodeNum()
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: num)))
		let onlyDevice = device()
		try await manager.connect(to: onlyDevice)
		#expect(PreferredRadio.peripheralId == onlyDevice.id.uuidString)

		try await manager.disconnectRadio(nodeNum: Int64(num))

		#expect(manager.activeConnection == nil)
		#expect(PreferredRadio.peripheralId == onlyDevice.id.uuidString)
		let radioNum = Int64(num)
		let stored = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum })).first
		#expect(stored?.autoConnect == false, "the same as Disconnect in Connect")
	}

	@Test("Resetting the first radio disconnects it to come back, and leaves the other as it is")
	func resetFirstRadio() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let firstSession = try #require(manager.activeConnection)
		let secondSession = try #require(manager.additionalRadios[radios.secondDevice.id])

		await manager.takeRadioOffline(Int64(radios.firstNum), reconnect: true)

		// Its link closes asking to reconnect, as a single radio's does; nothing takes its place.
		#expect(await radios.first.disconnects == 1)
		#expect(await radios.second.disconnects == 0)
		#expect(manager.additionalRadios[radios.secondDevice.id] === secondSession)
		#expect(manager.activeConnection === firstSession, "until its link reports the close")
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await manager.disconnect()
	}

	@Test("Removing a radio alongside disconnects only it, and it isn't brought back")
	func removeAdditionalRadio() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let firstSession = try #require(manager.activeConnection)

		await manager.removeRadio(Int64(radios.secondNum))

		#expect(manager.activeConnection === firstSession)
		#expect(manager.additionalRadios.isEmpty)
		#expect(manager.additionalRadioReconnects[radios.secondDevice.id] == nil)
		#expect(await radios.second.disconnects == 1)
		#expect(await radios.first.disconnects == 0)
		let secondNum = Int64(radios.secondNum)
		let second = try PersistenceController.shared.context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == secondNum }))
		#expect(second.isEmpty, "a removed radio is no longer one of the user's radios")
		try await manager.disconnect()
	}

	@Test("A radio disconnected stays listed as off with its window; removed, its window closes and it's forgotten")
	func disconnectKeepsWindowRemoveClosesIt() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		var removed: [RadioRemoval] = []
		let subscription = manager.radioRemoved.sink { removed.append($0) }
		defer { subscription.cancel() }

		await manager.disconnectRadio(radios.secondDevice.id)
		await manager.refreshKnownRadios()
		#expect(removed.isEmpty, "a Disconnect keeps its window (W-02)")
		#expect(manager.offlineRadio(radios.secondDevice.id)?.nodeNum == Int64(radios.secondNum))
		#expect(manager.offlineKnownRadios.contains { $0.deviceId == radios.secondDevice.id }, "the Mac lists it")
		#expect(manager.offlineRadio(radios.firstDevice.id) == nil, "connected")
		#expect(manager.oneWindowRadio(stored: radios.secondDevice.id) == RadioWindow(deviceId: radios.secondDevice.id))

		await manager.removeRadio(Int64(radios.secondNum))

		#expect(removed == [RadioRemoval(nodeNum: Int64(radios.secondNum), deviceIds: [radios.secondDevice.id])])
		#expect(manager.knownNodeNums[radios.secondDevice.id] == nil)
		#expect(manager.offlineRadio(radios.secondDevice.id) == nil)
		#expect(!manager.offlineKnownRadios.contains { $0.deviceId == radios.secondDevice.id })
		#expect(manager.oneWindowRadio(stored: radios.secondDevice.id) == .firstRadio)
		#expect(manager.activeConnection != nil, "the other stays")
		try await manager.disconnect()
	}

	@Test("Removing the only radio clears the store; with another radio's data, or another radio connected or connecting, only its own goes")
	func removalClearsStoreOnlyForTheOnlyRadio() {
		func clears(_ stored: [Int64], wasConnected: Bool = false, ownsPendingBackfill: Bool = false, otherRadioActive: Bool = false, othersHoldData: Bool = false) -> Bool {
			AccessoryManager.removalClearsStore(1, storedRadios: stored, wasConnected: wasConnected, ownsPendingBackfill: ownsPendingBackfill, otherRadioActive: otherRadioActive, othersHoldData: othersHoldData)
		}
		#expect(clears([1]))
		#expect(clears([], wasConnected: true), "connected, in its first download")
		#expect(!clears([]), "a radio the store doesn't have is only forgotten (review V27-4)")
		#expect(clears([], ownsPendingBackfill: true), "the store's own radio before its first connect since the update (review V28-3)")
		#expect(!clears([1, 2], wasConnected: true))
		#expect(!clears([2], ownsPendingBackfill: true), "another radio's data")
		#expect(!clears([1], wasConnected: true, otherRadioActive: true), "another radio connected or connecting")
		#expect(!clears([1], wasConnected: true, othersHoldData: true), "another radio's data storedRadios doesn't count (review V27-3)")
		#expect(!clears([], ownsPendingBackfill: true, othersHoldData: true))
	}

	@Test("Disconnect on the first radio with another connected says so before its link closes, and the window picked on it shows it off")
	func firstRadioDisconnectPinsTheWindow() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		await manager.refreshKnownRadios()
		#expect(manager.hasSeveralRadios)
		var told: [(deviceId: UUID, stillConnected: Bool)] = []
		let subscription = manager.radioDisconnectedByUser.sink { deviceId in
			told.append((deviceId, manager.isRadioConnected(deviceId)))
		}
		defer { subscription.cancel() }
		let secondDevice = try #require(manager.additionalRadios[radios.secondDevice.id]?.device)

		// As from Settings, the update screen or Shortcuts: `PreferredRadio` only moves to the
		// other radio once the Disconnect is done (`disconnectFirstRadio`).
		try await manager.disconnect()

		// Told while the window still showed it, so it matched its radio (review V28-1).
		#expect(told.map { $0.deviceId } == [radios.firstDevice.id])
		#expect(told.first?.stillConnected == true)
		#expect(manager.activeConnection == nil)
		#expect(PreferredRadio.peripheralId == radios.firstDevice.id.uuidString)
		#expect(manager.oneWindowRadio(stored: radios.firstDevice.id) == RadioWindow(deviceId: radios.firstDevice.id), "off, not the other radio for a moment")
		#expect(manager.oneWindowRadio(stored: nil) == RadioWindow(deviceId: radios.secondDevice.id), "a window not picked on it shows the other, as before")
		PreferredRadio.set(secondDevice)
		#expect(manager.oneWindowRadio(stored: radios.firstDevice.id) == RadioWindow(deviceId: radios.firstDevice.id), "and once the other is the preferred radio")

		// A radio alongside is told before its link closes too.
		await manager.disconnectRadio(radios.secondDevice.id)
		#expect(told.map { $0.deviceId } == [radios.firstDevice.id, radios.secondDevice.id])
		#expect(told.last?.stillConnected == true)
	}

	@Test("A radio's data goes once no handshake runs; meanwhile it isn't offered, listed or connected")
	func removalWaitsForTheHandshakeGate() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondNum = Int64(radios.secondNum)
		await manager.disconnectRadio(radios.secondDevice.id)
		await manager.refreshKnownRadios()
		#expect(manager.canRemoveRadio(secondNum))
		func storedMyInfos() throws -> Int {
			try ModelContext(PersistenceController.shared.container).fetchCount(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == secondNum }))
		}

		// Another radio's handshake holds the gate (review V27-1).
		await manager.handshakeGate.acquire()
		let removal = Task { await manager.removeRadio(secondNum) }
		try await waitUntil { manager.knownNodeNums[radios.secondDevice.id] == nil }
		#expect(manager.radiosBeingRemoved.contains(secondNum))
		#expect(!manager.canRemoveRadio(secondNum), "not offered twice (review V27-2)")
		#expect(manager.offlineRadio(radios.secondDevice.id) == nil)
		await #expect(throws: AccessoryError.self) { try await manager.connectAdditionalRadio(radios.secondDevice) }
		#expect(try storedMyInfos() == 1, "its data waits for the gate")

		manager.handshakeGate.release()
		await removal.value
		#expect(try storedMyInfos() == 0)
		#expect(manager.radiosBeingRemoved.isEmpty)
		#expect(manager.deviceIdsBeingRemoved.isEmpty)
		#expect(manager.activeConnection != nil, "the other stays")
		try await manager.disconnect()
	}

	@Test("Remove isn't offered for a radio while it connects")
	func removeNotOfferedWhileConnecting() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let num = uniqueNodeNum()
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: num)))
		let target = device()
		manager.knownNodeNums[target.id] = Int64(num)
		#expect(!manager.canRemoveRadio(0))
		await manager.handshakeGate.acquire()

		let connecting = Task { try await manager.connect(to: target) }
		try await waitUntil { manager.connectAttempts[target.id] != nil }
		#expect(!manager.canRemoveRadio(Int64(num)), "a packet of its handshake could land after its data is gone (review V27-5)")

		manager.handshakeGate.release()
		try await connecting.value
		#expect(manager.canRemoveRadio(Int64(num)))
		try await manager.disconnect()
	}

	@Test("A radio that's off is shown so only while the store has it, it isn't connected elsewhere, removed or updated")
	func offlineRadioExclusions() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondNum = Int64(radios.secondNum)
		await manager.disconnectRadio(radios.secondDevice.id)
		await manager.refreshKnownRadios()
		#expect(manager.offlineRadio(radios.secondDevice.id)?.nodeNum == secondNum)

		manager.radiosReleasedForUpdate.insert(radios.secondDevice.id)
		#expect(manager.offlineRadio(radios.secondDevice.id) == nil, "released for a firmware update (review V27-6)")
		#expect(manager.oneWindowRadio(stored: radios.secondDevice.id) == .firstRadio, "as before W-02 while it's updated")
		manager.reclaimRadioAfterUpdate(radios.secondDevice)
		#expect(!manager.radiosReleasedForUpdate.contains(radios.secondDevice.id))
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		manager.additionalRadioReconnects.removeAll()

		manager.radiosBeingRemoved.insert(secondNum)
		#expect(manager.offlineRadio(radios.secondDevice.id) == nil, "being removed (review V27-2)")
		manager.radiosBeingRemoved.removeAll()

		// The first radio, known on another device id too (TCP and BLE), is connected (review V27-8).
		let otherId = UUID()
		manager.knownNodeNums[otherId] = Int64(radios.firstNum)
		#expect(manager.offlineRadio(otherId) == nil)

		// A radio the store no longer has, after Clear App Data or a restore (review V27-4).
		manager.knownRadios.removeAll { $0.nodeNum == secondNum }
		#expect(manager.offlineRadio(radios.secondDevice.id) == nil)
		#expect(manager.oneWindowRadio(stored: radios.secondDevice.id) == .firstRadio)
		await manager.refreshKnownRadios()
		#expect(manager.offlineRadio(radios.secondDevice.id) != nil)
		manager.knownNodeNums.removeValue(forKey: otherId)
		try await manager.disconnect()
	}

	@Test("A radio known on several devices is listed and opened by the one it last connected on")
	func offlineRadioByLastDevice() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondNum = Int64(radios.secondNum)
		await manager.disconnectRadio(radios.secondDevice.id)
		await manager.refreshKnownRadios()
		#expect(manager.radioLastDeviceIds[secondNum] == radios.secondDevice.id)

		// Also known over TCP, by ids sorting before and after its BLE one (W-03, review V28 minor 2).
		let others = [try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001")), try #require(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"))]
		for id in others {
			manager.knownNodeNums[id] = secondNum
		}
		#expect(manager.deviceId(ofRadio: secondNum) == radios.secondDevice.id)
		#expect(manager.offlineKnownRadios.filter { $0.nodeNum == secondNum }.map(\.deviceId) == [radios.secondDevice.id])
		// Without the store's, the same one every time.
		manager.radioLastDeviceIds.removeValue(forKey: secondNum)
		#expect(manager.deviceId(ofRadio: secondNum) == others[0])
		for id in others {
			manager.knownNodeNums.removeValue(forKey: id)
		}
		try await manager.disconnect()
	}

	@Test("A window opened for a device its radio no longer uses shows the radio on the device it's on now (W-03)")
	func windowFollowsItsRadioToAnotherDevice() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondNum = Int64(radios.secondNum)
		let secondSession = try #require(manager.additionalRadios[radios.secondDevice.id])

		// Its window was opened when it was on serial; unplugged, it's connected over Bluetooth now.
		let serial = UUID()
		manager.knownNodeNums[serial] = secondNum
		let window = RadioWindow(deviceId: serial)
		#expect(manager.currentDeviceId(of: serial) == radios.secondDevice.id)
		#expect(manager.session(for: window) === secondSession)
		#expect(manager.nodeNum(for: window) == secondNum)
		#expect(manager.sendingRadio(for: window) == secondNum)
		#expect(manager.isConnected(window))
		#expect(manager.radioName(of: serial) == secondSession.device.longName)
		#expect(manager.offlineRadio(serial) == nil)
		#expect(manager.otherConnectedRadios(than: window).map(\.id) == [radios.firstDevice.id])
		#expect(manager.oneWindowRadio(stored: serial) == window, "iPhone and iPad: the window keeps it")

		// The first radio, known on another device too, is the first radio's window.
		let firstSerial = UUID()
		manager.knownNodeNums[firstSerial] = Int64(radios.firstNum)
		#expect(manager.session(for: RadioWindow(deviceId: firstSerial)) === manager.activeConnection)
		#expect(manager.oneWindowRadio(stored: firstSerial) == .firstRadio)

		// The user's Disconnect, from the window: the radio on the device it's on goes, and the window shows it off.
		await manager.disconnectRadio(manager.currentDeviceId(of: serial))
		await manager.refreshKnownRadios()
		#expect(manager.additionalRadios.isEmpty)
		#expect(manager.session(for: window) == nil)
		#expect(manager.offlineRadio(serial)?.nodeNum == secondNum)
		#expect(manager.oneWindowRadio(stored: serial) == window)
		try await manager.disconnect()
	}

	@Test("The user's Disconnect or Remove stops a radio coming back on another device it's known by (W-02, W-03)")
	func disconnectStopsTheRadioOnItsOtherDevices() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondNum = Int64(radios.secondNum)

		// Unplugged from serial, it waits there to come back; meanwhile it's connected another way.
		let serial = device()
		manager.knownNodeNums[serial.id] = secondNum
		manager.scheduleAdditionalRadioReconnect(serial)
		#expect(manager.isBeingBroughtBack(secondNum))

		await manager.disconnectRadio(radios.secondDevice.id)
		#expect(manager.additionalRadioReconnects[serial.id] == nil, "not brought back over serial")
		#expect(!manager.isBeingBroughtBack(secondNum))

		// Removed while it waits on serial again: not brought back afterwards either. Only its own
		// devices are checked: the store is shared, and the first radio's connect brought back the
		// radios other tests left remembered, each in a loop of its own.
		manager.scheduleAdditionalRadioReconnect(serial)
		await manager.refreshKnownRadios()
		await manager.removeRadio(secondNum)
		#expect(manager.additionalRadioReconnects[serial.id] == nil)
		#expect(manager.additionalRadioReconnects[radios.secondDevice.id] == nil)
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await manager.disconnect()
	}

	@Test("The preferred radio connected alongside on another device isn't connected again as the first radio, nor after the user's Disconnect (W-03, W-02)")
	func preferredRadioAlongsideOnAnotherDevice() async throws {
		let saved = SavedDefaults()
		let autoconnect = UserDefaults.autoconnectOnDiscovery
		defer {
			saved.restore()
			UserDefaults.autoconnectOnDiscovery = autoconnect
		}
		UserDefaults.autoconnectOnDiscovery = true
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondNum = Int64(radios.secondNum)

		// The first radio dropped. The preferred radio is the second one, by its serial port, which
		// is plugged in again while the radio is connected alongside another way.
		try await manager.closeConnection()
		manager.updateState(.discovering)
		let serial = UUID()
		manager.knownNodeNums[serial] = secondNum
		PreferredRadio.peripheralId = serial.uuidString
		PreferredRadio.nodeNum = secondNum
		#expect(manager.isPreferredRadioConnectedAlongside)
		#expect(!manager.awaitsFirstRadio, "discovery doesn't connect it a second time, as the first radio")

		await manager.disconnectRadio(radios.secondDevice.id)
		#expect(manager.userRequestedConnectionCancellation)
		#expect(!manager.awaitsFirstRadio, "nor once the user disconnected it")
	}

	@Test("A window whose radio is known never shows another radio on the device it was opened for (W-03)")
	func windowNeverShowsAnotherRadioOnItsDevice() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondNum = Int64(radios.secondNum)
		let secondSession = try #require(manager.additionalRadios[radios.secondDevice.id])

		// R, the second radio, had its window opened over a serial port; it's connected another way
		// now, and the first radio, Q, is on that port.
		let window = RadioWindow(deviceId: radios.firstDevice.id, nodeNum: secondNum)
		#expect(manager.session(for: window) === secondSession)
		#expect(manager.nodeNum(for: window) == secondNum)
		#expect(manager.radioName(for: window) == secondSession.device.longName)
		#expect(manager.oneWindowRadio(picked: window) == window, "iPhone and iPad: the window keeps R")

		// R is disconnected: its window shows it off, never Q.
		await manager.disconnectRadio(radios.secondDevice.id)
		await manager.refreshKnownRadios()
		#expect(manager.session(for: window) == nil)
		#expect(manager.radioNodeNum(for: window) == secondNum)
		#expect(manager.sendingRadio(for: window) == secondNum)
		#expect(!manager.isConnected(window))
		let off = try #require(manager.offlineRadio(for: window))
		#expect(off.nodeNum == secondNum)
		#expect(off.deviceId == radios.secondDevice.id, "listed by its own device, not Q's port")
		#expect(manager.oneWindowRadio(picked: window) == window)
		// A window that never learned its radio follows its device, as before.
		#expect(manager.session(for: RadioWindow(deviceId: radios.firstDevice.id)) === manager.activeConnection)
		try await manager.disconnect()
	}

	@Test("A radio that renumbered and was forgotten, back on older firmware with its old number, has a working window (W-03)")
	func radioBackWithItsOldNumberHasItsWindow() async throws {
		let saved = SavedDefaults()
		let num = uniqueNodeNum()
		let oldNum = Int64(num), newNum = Int64(num &+ 0x400)
		defer {
			saved.restore()
			RadioRenumbers.forget(oldNum)
			RadioRenumbers.forget(newNum)
		}
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: num)))

		// It renumbered, then the store no longer had it (removed, or a restore): the record goes with it.
		manager.knownNodeNums[UUID()] = newNum
		RadioRenumbers.note(from: oldNum, to: newNum)
		await manager.forgetRadiosNotInStore()
		#expect(RadioRenumbers.current(oldNum) == oldNum)

		// A record left behind anyway goes once the radio reports its old number.
		RadioRenumbers.note(from: oldNum, to: newNum)
		let target = device()
		try await manager.connect(to: target)
		#expect(RadioRenumbers.current(oldNum) == oldNum)

		// Its window, with the number `RadioWindowRoot` keeps, finds it.
		let tracker = try #require(manager.appState?.radioWindowTracker)
		let opened = try #require(tracker.toOpen(connected: [target.id], nodeNums: manager.radioNumsNow).first)
		#expect(opened.nodeNum == oldNum)
		let kept = RadioWindow(deviceId: opened.deviceId, nodeNum: opened.nodeNum.map { RadioRenumbers.current($0) })
		#expect(manager.session(for: kept) === manager.activeConnection)
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await manager.disconnect()
	}

	@Test("After the store is replaced, the radios it no longer has are forgotten and their windows close")
	func radiosNotInStoreAreForgotten() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		await manager.disconnectRadio(radios.secondDevice.id)
		let ghostId = UUID()
		manager.knownNodeNums[ghostId] = Int64(uniqueNodeNum())
		var removed: [RadioRemoval] = []
		let subscription = manager.radioRemoved.sink { removed.append($0) }
		defer { subscription.cancel() }

		await manager.forgetRadiosNotInStore()

		#expect(removed.map(\.deviceIds) == [[ghostId]])
		#expect(manager.knownNodeNums[ghostId] == nil)
		#expect(manager.knownNodeNums[radios.secondDevice.id] == Int64(radios.secondNum), "the store still has it")
		#expect(manager.knownNodeNums[radios.firstDevice.id] == Int64(radios.firstNum))
		try await manager.disconnect()
	}
}

// MARK: - Handshakes, resets, removal and backfill

extension MultiRadioConnectFlowTests {
	@Test("A radio that answers the node-DB request straight away doesn't stall the connect")
	func immediateNodeDBAnswer() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radio = ScriptedRadio(nodeNum: uniqueNodeNum(), replyDelay: .zero)
		let manager = makeManager(ScriptedTransport(radio: radio))
		let start = ContinuousClock.now

		try await manager.connect(to: device())

		#expect(manager.activeConnection != nil)
		// Missing the answer meant Step 5's 10 s timeout and a second request.
		#expect(ContinuousClock.now - start < .seconds(8))
		#expect(await radio.sent.map(describe).filter { $0 == .wantConfig(69420) }.count == 1)
		try await manager.disconnect()
	}

	@Test("A second connect to a radio whose connect waits at the handshake gate is refused")
	func duplicateConnectRefused() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radio = ScriptedRadio(nodeNum: uniqueNodeNum())
		let manager = makeManager(ScriptedTransport(radio: radio))
		let target = device()
		await manager.handshakeGate.acquire()

		let first = Task { try await manager.connect(to: target) }
		try await waitUntil { manager.connectAttempts[target.id] != nil }
		#expect(manager.hasFirstConnectInProgress)
		await #expect(throws: AccessoryError.self) { try await manager.connect(to: target) }

		manager.handshakeGate.release()
		try await first.value
		#expect(manager.activeConnection?.device.id == target.id)
		#expect(!manager.hasFirstConnectInProgress)
		try await manager.disconnect()
	}

	@Test("When the first radio drops, the other stays as it is and nothing takes its place")
	func firstRadioDropsNothingMoves() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondSession = try #require(manager.additionalRadios[radios.secondDevice.id])
		let dropped = try #require(manager.activeConnection)
		// As in the app, the drop is one to bring back: discovery isn't held off as for a switch.
		allowDiscovery(manager)

		try await dropped.connection.disconnect(withError: nil, shouldReconnect: true)
		try await manager.closeConnection()

		#expect(manager.activeConnection == nil)
		#expect(manager.additionalRadios[radios.secondDevice.id] === secondSession)
		#expect(await radios.second.disconnects == 0)
		#expect(await radios.second.sent.map(describe).filter { $0 == .wantConfig(69420) }.count == 1, "not connected again")
		#expect(manager.locationTask != nil, "the phone's position keeps going to the other radio")
		// The one window keeps the radio that dropped while it's brought back (D-19).
		#expect(manager.additionalRadioReconnects[radios.firstDevice.id] != nil, "it's brought back")
		#expect(manager.oneWindowRadio(stored: nil) == .firstRadio)
		endDiscovery(manager)
		await manager.disconnectRadio(radios.secondDevice.id)
		await MeshPackets.shared.setRadioAutoConnect(nodeNum: Int64(radios.firstNum), false)
	}

	@Test("A connect as the first radio without a handshake, as a restore of a radio iOS kept connected, makes it the preferred radio")
	func restoreWithoutHandshakeIsPreferred() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		// A is preferred and still connecting; iOS kept B connected, so B is the first restore.
		PreferredRadio.peripheralId = UUID().uuidString
		PreferredRadio.nodeNum = 0x0A0A
		let num = uniqueNodeNum()
		let radio = ScriptedRadio(nodeNum: num)
		let manager = makeManager(ScriptedTransport(radio: radio))
		var restored = device()
		restored.num = Int64(num)

		try await manager.connect(to: restored, withConnection: radio, wantConfig: false, wantDatabase: false, versionCheck: false)

		#expect(manager.activeConnection?.device.id == restored.id)
		#expect(PreferredRadio.peripheralId == restored.id.uuidString)
		#expect(PreferredRadio.nodeNum == Int64(num), "from the restore, as no MyInfo comes")
		#expect(!(await radio.sent.map(describe).contains(.wantConfig(69420))), "no handshake")
		try await manager.disconnect()
	}

	@Test("Removing the first radio with another connected makes that one the preferred radio, as Disconnect does")
	func removeFirstRadioHandsOverPreferred() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		#expect(PreferredRadio.peripheralId == radios.firstDevice.id.uuidString)

		await manager.removeRadio(Int64(radios.firstNum))

		#expect(manager.activeConnection == nil)
		#expect(manager.additionalRadios[radios.secondDevice.id] != nil, "the other stays")
		#expect(PreferredRadio.peripheralId == radios.secondDevice.id.uuidString)
		#expect(PreferredRadio.nodeNum == Int64(radios.secondNum))
		await manager.disconnectRadio(radios.secondDevice.id)
	}

	@Test("A factory reset that clears its bonds takes the only radio offline for good, also when it's connected alongside with no first radio")
	func factoryResetOfTheOnlyRadioAlongside() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondNum = Int64(radios.secondNum)
		// A removed: B is the only radio, alongside with no first radio (T316), and preferred.
		await manager.removeRadio(Int64(radios.firstNum))
		#expect(manager.activeConnection == nil)
		#expect(manager.additionalRadios[radios.secondDevice.id] != nil)

		await manager.disconnectAfterFactoryReset(secondNum)

		#expect(manager.additionalRadios[radios.secondDevice.id] == nil, "disconnected, though it isn't the first radio (review V30-1)")
		#expect(manager.additionalRadioReconnects[radios.secondDevice.id] == nil, "and not brought back")
		#expect(await radios.second.disconnects == 1)

		// The reset clears the store; then it's forgotten, rather than skipped as connected (review V29-1).
		await MeshPackets.shared.removeRadioData(secondNum, .remove)
		var removed: [RadioRemoval] = []
		let subscription = manager.radioRemoved.sink { removed.append($0) }
		defer { subscription.cancel() }
		await manager.forgetRadiosNotInStore()
		#expect(removed.contains { $0.nodeNum == secondNum && $0.deviceIds.contains(radios.secondDevice.id) })
		#expect(manager.knownNodeNums[radios.secondDevice.id] == nil)
		#expect(manager.offlineRadio(radios.secondDevice.id) == nil)
	}

	@Test("A factory reset that clears its bonds stops a radio whose link already dropped as it reset coming back")
	func factoryResetAfterTheLinkDropped() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let firstNum = Int64(radios.firstNum)

		// B's link drops as it resets (the firmware turns Bluetooth off), not by the user: its
		// reconnect loop starts.
		await manager.disconnectAdditionalRadio(radios.secondDevice.id)
		manager.scheduleAdditionalRadioReconnect(radios.secondDevice)
		await manager.disconnectAfterFactoryReset(Int64(radios.secondNum))
		#expect(manager.additionalRadioReconnects[radios.secondDevice.id] == nil, "its loop stops")
		#expect(manager.activeConnection != nil, "the other radio stays")

		// The same for the first radio, the preferred one: discovery doesn't connect it again, as
		// after its Disconnect on `main`.
		try await manager.closeConnection()
		#expect(!manager.userRequestedConnectionCancellation)
		#expect(PreferredRadio.nodeNum == firstNum)
		await manager.disconnectAfterFactoryReset(firstNum)
		#expect(manager.userRequestedConnectionCancellation)
		#expect(manager.activeConnection == nil)
	}

	@Test("With another radio connected, a factory reset that clears the first radio's bonds stops discovery connecting it though its link dropped already, and hands the preferred radio on")
	func factoryResetOfTheFirstWithAnotherConnected() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let secondSession = try #require(manager.additionalRadios[radios.secondDevice.id])
		var told: [UUID] = []
		let subscription = manager.radioDisconnectedByUser.sink { told.append($0) }
		defer { subscription.cancel() }

		// A's link drops as it resets (the firmware turns Bluetooth off), not by the user.
		try await manager.closeConnection()
		#expect(!manager.userRequestedConnectionCancellation)

		await manager.disconnectAfterFactoryReset(Int64(radios.firstNum))

		#expect(manager.userRequestedConnectionCancellation, "discovery doesn't connect it again (review V31-1)")
		#expect(manager.additionalRadios[radios.secondDevice.id] === secondSession, "B is untouched")
		#expect(await radios.second.disconnects == 0)
		#expect(told == [radios.firstDevice.id], "its window stays on it, as for a Disconnect")
		#expect(PreferredRadio.peripheralId == radios.secondDevice.id.uuidString, "as after Disconnect on the first radio (review V12 Y3)")
		#expect(PreferredRadio.nodeNum == Int64(radios.secondNum))
		await manager.disconnectRadio(radios.secondDevice.id)
	}

	@Test("A radio that isn't connected can be removed, and stops being the preferred one")
	func removeOfflineRadio() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: uniqueNodeNum())))
		let deadNum = Int64(uniqueNodeNum())
		let context = PersistenceController.shared.context
		let dead = MyInfoEntity()
		dead.myNodeNum = deadNum
		dead.lastConnected = .now
		context.insert(dead)
		// Another radio's data, so only the dead radio's goes: the only radio's removal clears the
		// whole store, which other suites share.
		let other = MyInfoEntity()
		other.myNodeNum = Int64(uniqueNodeNum())
		other.lastConnected = .now
		context.insert(other)
		try context.save()
		defer {
			context.delete(other)
			try? context.save()
		}
		PreferredRadio.peripheralId = UUID().uuidString
		PreferredRadio.nodeNum = deadNum

		// It dropped earlier, so it has a reconnect loop and is waited for by discovery.
		let deadId = UUID()
		dead.peripheralId = deadId.uuidString
		try context.save()
		manager.scheduleAdditionalRadioReconnect(Device(id: deadId, name: "Dead", transportType: .tcp, identifier: "dead.local:4403", num: deadNum))

		await manager.removeRadio(deadNum)

		#expect(manager.additionalRadioReconnects[deadId] == nil, "it isn't brought back")
		let fresh = ModelContext(PersistenceController.shared.container)
		#expect(try fresh.fetchCount(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == deadNum })) == 0)
		#expect(PreferredRadio.nodeNum == 0)
		#expect(PreferredRadio.peripheralId.isEmpty)
	}

	@Test("Old rows are attributed to the first radio when a second radio first connects")
	func backfillWhenSecondRadioJoins() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		let firstNum = uniqueNodeNum()
		let first = ScriptedRadio(nodeNum: firstNum)
		let second = ScriptedRadio(nodeNum: firstNum &+ 0x200)
		let secondDevice = device()
		let manager = makeManager(ScriptedTransport(radio: first, radiosByIdentifier: [secondDevice.identifier: second]))
		try await manager.connect(to: device())
		// The store belongs to the first radio, as recorded at launch.
		BackfillOwner.clear()
		BackfillOwner.recordIfNeeded()
		defer { BackfillOwner.clear() }

		// A message stored by a build before feature 022: no radio columns yet.
		let context = PersistenceController.shared.context
		let old = MessageEntity()
		old.messageId = Int64.random(in: 1_000_000...9_000_000)
		old.messagePayload = "from before"
		context.insert(old)
		try context.save()
		let oldId = old.messageId
		defer {
			context.delete(old)
			try? context.save()
		}

		try await manager.connectAdditionalRadio(secondDevice)

		let fresh = ModelContext(PersistenceController.shared.container)
		let row = try #require(try fresh.fetch(FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.messageId == oldId })).first)
		#expect(row.localNodeNum == Int64(firstNum))
		manager.additionalRadioReconnects.values.forEach { $0.cancel() }
		try await manager.disconnect()
	}

	/// A message stored by a build before feature 022, in the shared store; removed by the caller.
	private func insertOldMessage() throws -> MessageEntity {
		let context = PersistenceController.shared.context
		let old = MessageEntity()
		old.messageId = Int64.random(in: 1_000_000...9_000_000)
		old.messagePayload = "from before"
		context.insert(old)
		try context.save()
		return old
	}

	private func localNodeNum(ofMessage id: Int64) throws -> Int64? {
		let fresh = ModelContext(PersistenceController.shared.container)
		return try fresh.fetch(FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.messageId == id })).first?.localNodeNum
	}

	@Test("A renumber moves the recorded backfill owner to the radio's new number")
	func backfillOwnerFollowsRenumber() {
		let name = "BackfillOwner-\(UUID().uuidString)"
		let store = UserDefaults(suiteName: name)!
		defer { store.removePersistentDomain(forName: name) }
		let saved = SavedDefaults()
		defer { saved.restore() }
		PreferredRadio.nodeNum = 0x0A0A
		PreferredRadio.peripheralId = "radio-a"
		BackfillOwner.recordIfNeeded(in: store)

		BackfillOwner.renumber(from: 0x0B0B, to: 0x0C0C, in: store)
		#expect(BackfillOwner.current(in: store).nodeNum == 0x0A0A, "another radio's renumber leaves it")
		BackfillOwner.renumber(from: 0x0A0A, to: 0x0D0D, in: store)
		#expect(BackfillOwner.current(in: store) == BackfillOwner.Radio(nodeNum: 0x0D0D, peripheralId: "radio-a"))
	}

	@Test("A renumber moves the service radio choices and the Heard By choice to the new number")
	func savedChoicesFollowRenumber() {
		let name = "RenumberChoices-\(UUID().uuidString)"
		let store = UserDefaults(suiteName: name)!
		defer { store.removePersistentDomain(forName: name) }
		let filters = NodeFilterParameters(store: store, heardByFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(name).json"))
		UserDefaults.setServiceRadio(0x0A0A, for: .tak, in: store)
		UserDefaults.setServiceRadio(0x0B0B, for: .watch, in: store)
		filters.heardByRadio = 0x0A0A

		AccessoryManager.moveSavedRadioChoices(from: 0x0A0A, to: 0x0D0D, store: store, filters: [filters])

		#expect(UserDefaults.serviceRadio(.tak, in: store) == 0x0D0D)
		#expect(UserDefaults.serviceRadio(.watch, in: store) == 0x0B0B, "another radio's choice stays")
		#expect(filters.heardByRadio == 0x0D0D)
	}

	@Test("Switching to another radio backfills old rows for the store's radio first, and its own radio doesn't wait")
	func backfillBeforeSwitchedRadio() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		// The store's radio A, recorded at launch; the user switches to B, which is preferred now.
		let ownerNum = Int64(uniqueNodeNum())
		let ownerDevice = device()
		PreferredRadio.peripheralId = ownerDevice.id.uuidString
		PreferredRadio.nodeNum = ownerNum
		BackfillOwner.clear()
		BackfillOwner.recordIfNeeded()
		defer { BackfillOwner.clear() }
		let switched = device()
		PreferredRadio.peripheralId = switched.id.uuidString
		let old = try insertOldMessage()
		defer {
			PersistenceController.shared.context.delete(old)
			try? PersistenceController.shared.context.save()
		}

		// The store's own radio connecting, even from a new phone (another peripheral id):
		// nothing to wait for (T203).
		let ownerManager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: UInt32(ownerNum))))
		try await ownerManager.connect(to: device())
		#expect(try localNodeNum(ofMessage: old.messageId) == nil)
		try await ownerManager.disconnect()

		let manager = makeManager(ScriptedTransport(radio: ScriptedRadio(nodeNum: uniqueNodeNum())))
		try await manager.connect(to: switched)
		#expect(try localNodeNum(ofMessage: old.messageId) == ownerNum, "A's, not B's")
		try await manager.disconnect()
	}

	@Test("While the first radio's live version is unknown, version checks use its own stored one")
	func versionCheckUsesTheFirstRadiosOwnVersion() async throws {
		let saved = SavedDefaults()
		defer { saved.restore() }
		// A runs 2.7.15, B runs 2.7.9.
		let radios = try await connectTwoRadios()
		let manager = radios.manager
		let first = try #require(manager.activeConnection)
		#expect(manager.checkIsVersionSupported(forVersion: "2.7.15"))

		// A reconnect window: the live version is briefly unknown.
		first.device.firmwareVersion = nil
		#expect(manager.checkIsVersionSupported(forVersion: "2.7.15"), "A's own stored 2.7.15, not B's 2.7.9")
		#expect(!manager.checkIsVersionSupported(forVersion: "2.7.16"))
		try await manager.disconnect()
	}
}
