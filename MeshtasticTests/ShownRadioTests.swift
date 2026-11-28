//
//  ShownRadioTests.swift
//  MeshtasticTests
//
//  Feature 022, D-21: with one radio at a time the app shows only that radio's data, as `main`
//  does after a switch; every radio's data shows together only with several connected.
//

import Foundation
import MeshtasticProtobufs
import SwiftData
import Testing
@testable import Meshtastic

@Suite("One radio at a time (D-21)")
@MainActor
struct ShownRadioTests {

	private let radioA: Int64 = 0x0A0A_0A0A
	private let radioB: Int64 = 0x0B0B_0B0B
	private let remote: Int64 = 0x1234_5678
	private let other: Int64 = 0x2345_6789

	// MARK: - Helpers

	private func makeContainer() throws -> ModelContainer {
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let config = ModelConfiguration(
			"ShownRadioTests-\(UUID().uuidString)",
			schema: schema,
			isStoredInMemoryOnly: true,
			allowsSave: true
		)
		return try ModelContainer(for: schema, configurations: config)
	}

	private func makePackets(_ container: ModelContainer) async -> MeshPackets {
		let packets = MeshPackets(modelContainer: container)
		await packets.replaceNotificationScheduler { @MainActor @Sendable _ in }
		return packets
	}

	/// The store's radios (`MyInfoEntity`) and remote nodes.
	private func seed(radios: [Int64], nodes: [Int64], in container: ModelContainer) throws {
		let context = ModelContext(container)
		for radio in radios {
			let myInfo = MyInfoEntity()
			myInfo.myNodeNum = radio
			myInfo.lastConnected = .now
			context.insert(myInfo)
		}
		for num in nodes {
			let node = NodeInfoEntity()
			node.num = num
			node.id = num
			context.insert(node)
			let user = UserEntity()
			user.num = num
			user.userNode = node
			context.insert(user)
		}
		try context.save()
	}

	private func observe(_ nodeNum: Int64, by radio: Int64, lastHeard: Date, hops: Int32, favorite: Bool = false, in context: ModelContext) {
		let observation = NodeObservationEntity(radioNum: radio, nodeNum: nodeNum)
		observation.lastHeard = lastHeard
		observation.hopsAway = hops
		observation.snr = Float(hops)
		observation.favorite = favorite
		context.insert(observation)
	}

	private func node(_ num: Int64, in container: ModelContainer) throws -> NodeInfoEntity? {
		try ModelContext(container).fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == num })).first
	}

	private func packet(id: UInt32, from: Int64, portnum: PortNum = .textMessageApp, payload: Data = Data("hi".utf8), hopStart: UInt32 = 0, hopLimit: UInt32 = 0) -> MeshPacket {
		var data = DataMessage()
		data.portnum = portnum
		data.payload = payload
		var packet = MeshPacket()
		packet.id = id
		packet.from = UInt32(from)
		packet.to = Constants.maximumNodeNum
		packet.rxTime = 1_800_000_000
		packet.hopStart = hopStart
		packet.hopLimit = hopLimit
		packet.decoded = data
		return packet
	}

	/// Runs `body` with `radio` shown, for this task only.
	private func showing<T>(_ radio: Int64?, _ body: () async throws -> T) async rethrows -> T {
		try await ShownRadio.$override.withValue(.some(radio)) { try await body() }
	}

	private func showing<T>(_ radio: Int64?, _ body: () throws -> T) rethrows -> T {
		try ShownRadio.$override.withValue(.some(radio)) { try body() }
	}

	// MARK: - Which radio

	@Test("The one connected radio is shown, the last one with none, and every radio with several")
	func radioRule() {
		#expect(ShownRadio.radio(connected: [radioA], preferred: radioB) == radioA)
		#expect(ShownRadio.radio(connected: [], preferred: radioB) == radioB)
		#expect(ShownRadio.radio(connected: [], preferred: 0) == nil)
		#expect(ShownRadio.radio(connected: [radioA, radioB], preferred: radioA) == nil)
		#expect(ShownRadio.radio(connected: [0, radioB], preferred: radioA) == radioB)
	}

	@Test("A store with one radio shows no radio, so nothing is filtered (V56-1)")
	func storeWithOneRadio() async throws {
		let container = try makeContainer()
		try seed(radios: [radioA], nodes: [], in: container)
		let packets = await makePackets(container)
		#expect(await packets.radioToShow(present: [radioA], preferred: radioA) == nil)

		try seed(radios: [radioB], nodes: [], in: container)
		#expect(await packets.radioToShow(present: [radioA], preferred: radioA) == radioA)
		#expect(await packets.radioToShow(present: [], preferred: radioB) == radioB)
		#expect(await packets.radioToShow(present: [radioA, radioB], preferred: radioA) == nil)
		// A radio not stored yet (before its MyInfo) keeps what's shown.
		let kept = await showing(radioA) { await packets.radioToShow(present: [remote], preferred: remote) }
		#expect(kept == radioA)
	}

	@Test("Before a new radio is first shown, the store's untagged rows go to its own radio (V56-2)")
	func untaggedRowsBeforeANewRadio() async throws {
		let container = try makeContainer()
		try seed(radios: [radioA, radioB], nodes: [remote], in: container)
		let context = ModelContext(container)
		let stored = try #require(try context.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == 0x1234_5678 })).first)
		let message = MessageEntity()
		message.messageId = 3
		message.fromNum = remote
		message.toNum = MultiRadioBackfill.broadcastNum
		message.messageKey = MessageEntity.key(fromNum: remote, messageId: 3)
		context.insert(message)
		let position = PositionEntity()
		position.nodePosition = stored
		context.insert(position)
		try context.save()
		let packets = await makePackets(container)

		await packets.tagRowsBeforeShowing(radioB, recordedOwner: radioB)
		let check = ModelContext(container)
		#expect(try check.fetch(FetchDescriptor<MessageEntity>()).first?.receivedBy == ReceivedBy.token(radioA))
		#expect(try check.fetch(FetchDescriptor<PositionEntity>()).first?.receivedBy == ReceivedBy.token(radioA))
		#expect(!(await packets.hasPendingReceivedBy()))
	}

	@Test("A Mac window whose radio is off shows it off, unless it's the radio shown or the only one (D-22)")
	func offRadioWindow() {
		#expect(AccessoryManager.windowShowsRadioData(connected: true, severalRadios: true, radioNum: radioB, shown: radioA))
		#expect(!AccessoryManager.windowShowsRadioData(connected: false, severalRadios: true, radioNum: radioB, shown: radioA))
		#expect(!AccessoryManager.windowShowsRadioData(connected: false, severalRadios: true, radioNum: radioB, shown: nil))
		#expect(AccessoryManager.windowShowsRadioData(connected: false, severalRadios: true, radioNum: radioB, shown: radioB))
		#expect(AccessoryManager.windowShowsRadioData(connected: false, severalRadios: false, radioNum: radioB, shown: nil))
		#expect(!AccessoryManager.windowShowsRadioData(connected: false, severalRadios: true, radioNum: 0, shown: nil))
	}

	@Test("Received by lists each radio once and renames one")
	func receivedByValue() {
		var value = ReceivedBy.adding(radioA, to: "")
		value = ReceivedBy.adding(radioB, to: value)
		value = ReceivedBy.adding(radioA, to: value)
		#expect(ReceivedBy.radios(in: value) == [radioA, radioB])
		#expect(ReceivedBy.shows(value, for: radioB))
		#expect(!ReceivedBy.shows(value, for: remote))
		#expect(ReceivedBy.shows("", for: remote))
		#expect(!ReceivedBy.onlyBy(radioA, value))
		#expect(ReceivedBy.onlyBy(radioA, ReceivedBy.token(radioA)))
		#expect(ReceivedBy.radios(in: ReceivedBy.renumbering(value, from: radioA, to: remote)) == [remote, radioB])
		// A number that is another one's suffix isn't matched.
		#expect(!ReceivedBy.contains(1, in: ReceivedBy.token(11)))
	}

	@Test("A query shows the shown radio's rows and untagged ones, and every row with every radio")
	func shownRowsQuery() async throws {
		let container = try makeContainer()
		let context = ModelContext(container)
		for (index, receivedBy) in ["", ReceivedBy.token(radioA), ReceivedBy.token(radioB), ReceivedBy.adding(radioB, to: ReceivedBy.token(radioA))].enumerated() {
			let position = PositionEntity()
			position.seqNo = Int32(index)
			position.receivedBy = receivedBy
			context.insert(position)
		}
		try context.save()
		let base = #Predicate<PositionEntity> { _ in true }
		let shownB = try showing(radioB) { try ModelContext(container).fetch(FetchDescriptor(predicate: ShownRows.positions(base))) }
		#expect(Set(shownB.map(\.seqNo)) == [0, 2, 3])
		let all = try showing(nil) { try ModelContext(container).fetch(FetchDescriptor(predicate: ShownRows.positions(base))) }
		#expect(all.count == 4)
	}

	// MARK: - Node rows

	@Test("A node shows the shown radio's view of it, and every radio's aggregate with several")
	func nodeShowsTheRadiosView() async throws {
		let container = try makeContainer()
		try seed(radios: [radioA, radioB], nodes: [remote], in: container)
		let context = ModelContext(container)
		let early = Date(timeIntervalSince1970: 1_700_000_000)
		let late = early.addingTimeInterval(600)
		observe(remote, by: radioA, lastHeard: late, hops: 1, favorite: true, in: context)
		observe(remote, by: radioB, lastHeard: early, hops: 3, in: context)
		try context.save()
		let packets = await makePackets(container)

		await packets.showRadio(radioB)
		var shown = try #require(try node(remote, in: container))
		#expect(shown.lastHeard == early)
		#expect(shown.hopsAway == 3)
		#expect(!shown.favorite)

		await packets.showRadio(radioA)
		shown = try #require(try node(remote, in: container))
		#expect(shown.lastHeard == late)
		#expect(shown.hopsAway == 1)
		#expect(shown.favorite)

		await packets.showRadio(nil)
		shown = try #require(try node(remote, in: container))
		#expect(shown.lastHeard == late)
		#expect(shown.favorite)
	}

	@Test("A node the shown radio hasn't heard starts fresh, keeping when it was heard")
	func nodeTheRadioHasntHeard() async throws {
		let container = try makeContainer()
		try seed(radios: [radioA, radioB], nodes: [remote], in: container)
		let context = ModelContext(container)
		let heard = Date(timeIntervalSince1970: 1_700_000_000)
		observe(remote, by: radioA, lastHeard: heard, hops: 2, favorite: true, in: context)
		let stored = try #require(try context.fetch(FetchDescriptor<NodeInfoEntity>()).first)
		stored.lastHeard = heard
		stored.hopsAway = 2
		stored.favorite = true
		try context.save()
		let packets = await makePackets(container)

		await packets.showRadio(radioB)
		let shown = try #require(try node(remote, in: container))
		#expect(shown.hopsAway == 0)
		#expect(!shown.favorite)
		#expect(shown.lastHeard == heard)
		// It isn't listed for B.
		#expect(showing(radioB) { NodeFilterParameters.listedRadio(chosen: 0, in: ModelContext(container)) } == radioB)
		#expect(NodeFilterParameters.nodeNums(heardBy: radioB, in: ModelContext(container)) == [radioB])
	}

	@Test("A store with one radio is left as it is, and lists every node")
	func oneRadioStore() async throws {
		let container = try makeContainer()
		try seed(radios: [radioA], nodes: [remote], in: container)
		let context = ModelContext(container)
		let stored = try #require(try context.fetch(FetchDescriptor<NodeInfoEntity>()).first)
		stored.hopsAway = 4
		try context.save()
		let packets = await makePackets(container)

		await packets.showRadio(radioA)
		#expect(try node(remote, in: container)?.hopsAway == 4)
		#expect(showing(radioA) { NodeFilterParameters.listedRadio(chosen: 0, in: ModelContext(container)) } == 0)
	}

	@Test("The latest position is the newest one the shown radio received")
	func latestPositionFollowsTheRadio() async throws {
		let container = try makeContainer()
		try seed(radios: [radioA, radioB], nodes: [remote], in: container)
		let context = ModelContext(container)
		let stored = try #require(try context.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == 0x1234_5678 })).first)
		observe(remote, by: radioA, lastHeard: .now, hops: 1, in: context)
		observe(remote, by: radioB, lastHeard: .now, hops: 1, in: context)
		let fromB = PositionEntity()
		fromB.time = Date(timeIntervalSince1970: 1_700_000_000)
		fromB.receivedBy = ReceivedBy.token(radioB)
		fromB.latitudeI = 1
		fromB.nodePosition = stored
		let fromA = PositionEntity()
		fromA.time = Date(timeIntervalSince1970: 1_700_000_600)
		fromA.receivedBy = ReceivedBy.token(radioA)
		fromA.latitudeI = 2
		fromA.latest = true
		fromA.nodePosition = stored
		context.insert(fromB)
		context.insert(fromA)
		stored.latestPositionCache = fromA
		try context.save()
		let packets = await makePackets(container)

		await packets.showRadio(radioB)
		let latestForB = try ModelContext(container).fetch(FetchDescriptor<PositionEntity>(predicate: #Predicate { $0.latest == true }))
		#expect(latestForB.map(\.latitudeI) == [1])

		await packets.showRadio(nil)
		let latestForAll = try ModelContext(container).fetch(FetchDescriptor<PositionEntity>(predicate: #Predicate { $0.latest == true }))
		#expect(latestForAll.map(\.latitudeI) == [2])
	}

	@Test("Switching back finds the newest position the radio received, not one flagged for another (V57-2)")
	func latestPositionAfterSwitchingBack() async throws {
		let container = try makeContainer()
		try seed(radios: [radioA, radioB], nodes: [remote], in: container)
		let context = ModelContext(container)
		let stored = try #require(try context.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == 0x1234_5678 })).first)
		observe(remote, by: radioA, lastHeard: .now, hops: 1, in: context)
		observe(remote, by: radioB, lastHeard: .now, hops: 1, in: context)
		// 1. Heard by both while both were connected.
		let first = PositionEntity()
		first.time = Date(timeIntervalSince1970: 1_700_000_000)
		first.receivedBy = ReceivedBy.adding(radioB, to: ReceivedBy.token(radioA))
		first.latitudeI = 1
		first.latest = true
		first.nodePosition = stored
		context.insert(first)
		try context.save()
		let packets = await makePackets(container)

		// 2. A goes, B is shown and hears a newer one, which the ingest flags.
		await packets.showRadio(radioB)
		let edit = ModelContext(container)
		let node = try #require(try edit.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == 0x1234_5678 })).first)
		for row in try edit.fetch(FetchDescriptor<PositionEntity>()) { row.latest = false }
		let second = PositionEntity()
		second.time = Date(timeIntervalSince1970: 1_700_000_600)
		second.receivedBy = ReceivedBy.token(radioB)
		second.latitudeI = 2
		second.latest = true
		second.nodePosition = node
		edit.insert(second)
		try edit.save()

		// 3. Switched to A, which didn't hear it; 4. back to B.
		await packets.showRadio(radioA)
		var flagged = try ModelContext(container).fetch(FetchDescriptor<PositionEntity>(predicate: #Predicate { $0.latest == true }))
		#expect(flagged.map(\.latitudeI) == [1])
		await packets.showRadio(radioB)
		flagged = try ModelContext(container).fetch(FetchDescriptor<PositionEntity>(predicate: #Predicate { $0.latest == true }))
		#expect(flagged.map(\.latitudeI) == [2])
	}

	// MARK: - Ingest

	@Test("A packet from the shown radio writes the node as on main; another radio's only its observation")
	func packetsWithARadioShown() async throws {
		let container = try makeContainer()
		try seed(radios: [radioA, radioB], nodes: [remote], in: container)
		let context = ModelContext(container)
		observe(remote, by: radioA, lastHeard: .now, hops: 1, in: context)
		observe(remote, by: radioB, lastHeard: .now, hops: 5, in: context)
		try context.save()
		let packets = await makePackets(container)

		try await showing(radioB) {
			await packets.updateAnyPacketFrom(packet: packet(id: 1, from: remote, hopStart: 3, hopLimit: 1), activeDeviceNum: radioB)
			await packets.savePendingChanges(caller: "test")
			#expect(try node(remote, in: container)?.hopsAway == 2)

			await packets.updateAnyPacketFrom(packet: packet(id: 2, from: remote, hopStart: 7, hopLimit: 7), activeDeviceNum: radioA)
			await packets.savePendingChanges(caller: "test")
			#expect(try node(remote, in: container)?.hopsAway == 2)
			let observationKey = NodeObservationEntity.key(radioNum: radioA, nodeNum: remote)
			let observationA = try ModelContext(container).fetch(FetchDescriptor<NodeObservationEntity>(predicate: #Predicate { $0.key == observationKey })).first
			#expect(observationA?.hopsAway == 0)
		}
	}

	@Test("A message another radio stored first records the radio that heard it too")
	func duplicateRecordsTheRadio() async throws {
		let container = try makeContainer()
		try seed(radios: [radioA, radioB], nodes: [remote], in: container)
		let packets = await makePackets(container)
		let text = packet(id: 42, from: remote)
		await packets.textMessageAppPacket(packet: text, wantRangeTestPackets: false, connectedNode: radioA, appState: nil)
		await packets.markReceived(packet: text, radioNum: radioA)
		await packets.markReceived(packet: text, radioNum: radioB)
		await packets.savePendingChanges(caller: "test")
		let message = try #require(try ModelContext(container).fetch(FetchDescriptor<MessageEntity>()).first)
		#expect(ReceivedBy.radios(in: message.receivedBy) == [radioA, radioB])
	}

	@Test("A position another radio stored first records the radio that heard it too")
	func duplicatePositionRecordsTheRadio() async throws {
		let container = try makeContainer()
		try seed(radios: [radioA, radioB], nodes: [remote], in: container)
		let packets = await makePackets(container)
		var position = Position()
		position.latitudeI = 450_000_000
		position.longitudeI = -730_000_000
		let fix = packet(id: 7, from: remote, portnum: .positionApp, payload: try position.serializedData())
		await packets.upsertPositionPacket(packet: fix, radioNum: radioA)
		await packets.markReceived(packet: fix, radioNum: radioB)
		await packets.savePendingChanges(caller: "test")
		let stored = try #require(try ModelContext(container).fetch(FetchDescriptor<PositionEntity>()).first)
		#expect(ReceivedBy.radios(in: stored.receivedBy) == [radioA, radioB])
	}

	// MARK: - Older rows and pruning

	@Test("The backfill tags older rows with their radio, or the radios whose receptions are kept")
	func backfillTagsOlderRows() throws {
		let container = try makeContainer()
		try seed(radios: [radioA, radioB], nodes: [remote], in: container)
		let context = ModelContext(container)
		let stored = try #require(try context.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == 0x1234_5678 })).first)
		let message = MessageEntity()
		message.messageId = 9
		message.fromNum = remote
		message.toNum = MultiRadioBackfill.broadcastNum
		message.localNodeNum = radioB
		message.messageKey = MessageEntity.key(fromNum: remote, messageId: 9)
		context.insert(message)
		let heard = PositionEntity()
		heard.packetId = 5
		heard.nodePosition = stored
		context.insert(heard)
		let reception = PacketReceptionEntity(radioNum: radioB, fromNum: remote, packetId: 5)
		context.insert(reception)
		let old = PositionEntity()
		old.nodePosition = stored
		old.latitudeI = 3
		context.insert(old)
		try context.save()

		let filled = try MultiRadioBackfill.backfillReceivedBy(in: context, ownRadio: radioA, limit: 100)
		try context.save()
		#expect(filled == 3)
		#expect(message.receivedBy == ReceivedBy.token(radioB))
		#expect(heard.receivedBy == ReceivedBy.token(radioB))
		#expect(old.receivedBy == ReceivedBy.token(radioA))
	}

	@Test("With a radio shown, pruning keeps a node another radio heard recently or keeps")
	func pruningAcrossRadios() async throws {
		let container = try makeContainer()
		try seed(radios: [radioA, radioB], nodes: [remote, other], in: container)
		let context = ModelContext(container)
		let longAgo = Date().addingTimeInterval(-90 * 86_400)
		for stored in try context.fetch(FetchDescriptor<NodeInfoEntity>()) {
			stored.lastHeard = longAgo
		}
		observe(remote, by: radioB, lastHeard: longAgo, hops: 1, in: context)
		observe(remote, by: radioA, lastHeard: .now, hops: 1, in: context)
		observe(other, by: radioB, lastHeard: longAgo, hops: 1, in: context)
		observe(other, by: radioA, lastHeard: longAgo, hops: 1, favorite: true, in: context)
		try context.save()
		let packets = await makePackets(container)

		let cleared = await showing(radioB) { await packets.clearStaleNodes(nodeExpireDays: 30) }
		#expect(!cleared)
		#expect(try node(remote, in: container) != nil)
		#expect(try node(other, in: container) != nil)
	}
}
