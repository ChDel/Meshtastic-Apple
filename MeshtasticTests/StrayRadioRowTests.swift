//
//  StrayRadioRowTests.swift
//  MeshtasticTests
//
//  Feature 022 (T462): a stray MyInfoEntity row an older version left, for a radio it never kept
//  data for, doesn't make a single-radio user's store one of several radios. No radio is shown
//  (D-21), so nothing is filtered or rewritten per radio, and the rows from before the receivedBy
//  field stay visible, as on main. The store's own radio (BackfillOwner) is never a stray: a new
//  radio connecting to a store from main makes it hold two.
//

import Foundation
import SwiftData
import Testing
@testable import Meshtastic

@Suite("A stray radio row with one radio")
struct StrayRadioRowTests {

	private let radioA: Int64 = 0x0A0A_0A0A
	private let radioB: Int64 = 0x0B0B_0B0B
	private let stray: Int64 = 0x0E0E_0E0E
	private let remote: Int64 = 0x1234_5678

	private func makeContainer() throws -> ModelContainer {
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let config = ModelConfiguration("StrayRadioRowTests-\(UUID().uuidString)", schema: schema, isStoredInMemoryOnly: true, allowsSave: true)
		return try ModelContainer(for: schema, configurations: config)
	}

	private func insertRadio(_ num: Int64, connected: Bool, in context: ModelContext) {
		let myInfo = MyInfoEntity()
		myInfo.myNodeNum = num
		myInfo.lastConnected = connected ? .now : nil
		context.insert(myInfo)
	}

	/// Radio A and a stray row. A remote node stored with 4 hops, and a message and a position from
	/// before feature 022 (no `receivedBy`). Once A has connected with this version (`connected`),
	/// it has observed the node, with 1 hop; a store from `main` before that has no observations.
	private func seed(connected: Bool, in container: ModelContainer) throws {
		let context = ModelContext(container)
		insertRadio(radioA, connected: connected, in: context)
		insertRadio(stray, connected: false, in: context)
		let node = NodeInfoEntity()
		node.num = remote
		node.id = remote
		node.hopsAway = 4
		context.insert(node)
		if connected {
			let observation = NodeObservationEntity(radioNum: radioA, nodeNum: remote)
			observation.hopsAway = 1
			observation.lastHeard = .now
			context.insert(observation)
		}
		let message = MessageEntity()
		message.messageId = 1
		message.fromNum = remote
		message.toNum = MultiRadioBackfill.broadcastNum
		message.messageKey = MessageEntity.key(fromNum: remote, messageId: 1)
		context.insert(message)
		let position = PositionEntity()
		position.nodePosition = node
		context.insert(position)
		try context.save()
	}

	@Test("A stray row doesn't show one radio's data per radio or hide its rows from before feature 022", arguments: [true, false])
	func strayRowKeepsMainsData(connected: Bool) async throws {
		let container = try makeContainer()
		try seed(connected: connected, in: container)
		let packets = MeshPackets(modelContainer: container)

		// What `updateShownRadio` asks with A, the store's own radio, connected.
		#expect(await packets.radioToShow(present: [radioA], preferred: radioA, owner: radioA) == nil)
		// Asked anyway, the old rows aren't given to the stray radio, and the node isn't rewritten.
		await packets.tagRowsBeforeShowing(radioA, recordedOwner: radioA)
		await packets.showRadio(radioA)

		let check = ModelContext(container)
		#expect(try check.fetch(FetchDescriptor<MessageEntity>()).first?.receivedBy == "")
		#expect(try check.fetch(FetchDescriptor<PositionEntity>()).first?.receivedBy == "")
		let messages = try ShownRadio.$override.withValue(.some(radioA)) {
			try check.fetch(FetchDescriptor(predicate: ShownRows.messages(#Predicate<MessageEntity> { _ in true })))
		}
		#expect(messages.count == 1)
		let positions = try check.fetch(FetchDescriptor(predicate: ShownRows.positions(#Predicate<PositionEntity> { _ in true }, radio: radioA)))
		#expect(positions.count == 1)
		let remoteNum = remote
		#expect(try check.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == remoteNum })).first?.hopsAway == 4)
	}

	@Test("With a second radio, a switch still shows the radio connected, also during its first connect since the update")
	func secondRadioStillSwitches() async throws {
		let container = try makeContainer()
		let context = ModelContext(container)
		insertRadio(radioA, connected: true, in: context)
		insertRadio(stray, connected: false, in: context)
		// B's row is there, but it hasn't finished a connect with this version and has no observations.
		insertRadio(radioB, connected: false, in: context)
		try context.save()
		let packets = MeshPackets(modelContainer: container)

		#expect(await packets.radioToShow(present: [radioB], preferred: radioB) == radioB)
		#expect(await packets.radioToShow(present: [radioA, radioB], preferred: radioA) == nil)
		// Once B has connected with this version, A shows again after a switch back, and as the
		// last radio with none connected.
		let radioBInfo = try #require(try context.fetch(FetchDescriptor<MyInfoEntity>()).first { $0.myNodeNum == radioB })
		radioBInfo.lastConnected = .now
		try context.save()
		#expect(await packets.radioToShow(present: [radioA], preferred: radioA) == radioA)
		#expect(await packets.radioToShow(present: [], preferred: radioA) == radioA)
	}

	@Test("Back from another radio's view with one of the user's radios left, nodes get their observations back; a single-radio store is left alone")
	func nodesComeBackFromAnotherRadiosView() async throws {
		let container = try makeContainer()
		let context = ModelContext(container)
		// A, the user's radio, and B, preferred with a row but no data (its first connect failed).
		insertRadio(radioA, connected: true, in: context)
		insertRadio(radioB, connected: false, in: context)
		let node = NodeInfoEntity()
		node.num = remote
		node.id = remote
		node.hopsAway = 2
		node.snr = 5
		node.favorite = true
		context.insert(node)
		let observation = NodeObservationEntity(radioNum: radioA, nodeNum: remote)
		observation.hopsAway = 2
		observation.snr = 5
		observation.favorite = true
		observation.lastHeard = .now
		context.insert(observation)
		try context.save()
		let packets = MeshPackets(modelContainer: container)
		let remoteNum = remote
		func stored() throws -> NodeInfoEntity {
			try #require(try ModelContext(container).fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == remoteNum })).first)
		}

		// B shown: the node is new to it.
		await packets.showRadio(radioB, replacing: nil)
		#expect(try stored().hopsAway == 0)
		#expect(try !stored().favorite)

		// A connects and B no longer counts: every radio's data shows, and A's view comes back.
		await packets.showRadio(nil, replacing: radioB)
		#expect(try stored().hopsAway == 2)
		#expect(try stored().snr == 5)
		#expect(try stored().favorite)

		// With no radio shown before, a single-radio store is left as it is, as on main, also where
		// its node rows and observations differ (a favorite set on the node only).
		let editing = ModelContext(container)
		let radioBNum = radioB
		for row in try editing.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioBNum })) {
			editing.delete(row)
		}
		let edited = try #require(try editing.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == remoteNum })).first)
		edited.favorite = false
		try editing.save()
		await packets.showRadio(nil, replacing: nil)
		#expect(try !stored().favorite)
	}

	@Test("The store's own radio stays recorded while it counts only as the owner and holds messages; one with only its own readings doesn't")
	func ownerKeptWhileItCountsOnlyAsOwner() async throws {
		let container = try makeContainer()
		let context = ModelContext(container)
		let packets = MeshPackets(modelContainer: container)
		insertRadio(radioA, connected: false, in: context)
		try context.save()
		// A row and nothing else: a radio whose first connect as the first radio failed early.
		#expect(UserRadios.countsOnlyAsOwner(radioA, in: context))
		#expect(await packets.keepsBackfillOwner(radioA) == false)

		// Its own reading, which a first connect stores before it fails: still let go.
		let reading = TelemetryEntity()
		reading.receivedBy = ReceivedBy.token(radioA)
		context.insert(reading)
		try context.save()
		#expect(await packets.keepsBackfillOwner(radioA) == false)

		// A message the backfill credited to it (a store from main with no remote nodes): kept.
		let message = MessageEntity()
		message.messageId = 1
		message.localNodeNum = radioA
		context.insert(message)
		try context.save()
		#expect(await packets.keepsBackfillOwner(radioA))
		// Another radio's message doesn't count for A.
		#expect(!UserRadios.holdsMessages(of: radioB, in: context))

		// No row (removed, or after Clear App Data): nothing to keep.
		#expect(await packets.keepsBackfillOwner(radioB) == false)
		// Once the backfill gives it observations, or it connects with this version, it counts on its own.
		context.insert(NodeObservationEntity(radioNum: radioA, nodeNum: remote))
		insertRadio(radioB, connected: true, in: context)
		try context.save()
		#expect(await packets.keepsBackfillOwner(radioA) == false)
		#expect(!UserRadios.countsOnlyAsOwner(radioB, in: context))
	}

	@Test("A new radio's first connect to a store from main shows the new radio alone and moves none of the store's conversations")
	@MainActor
	func newRadioOnAStoreFromMain() async throws {
		let defaults = try TestDefaults()
		defer { defaults.remove() }
		let base = ChannelConversationKeyTests()
		let context = try base.makeContext()
		// A is the store's own radio from main: no `lastConnected`, no observations, main's records
		// for its slots, and messages the backfill hasn't reached. B, new to the store, is in its first
		// connect, with the same two channels the other way round.
		let radioAInfo = base.makeRadio(radioA, preset: base.longFast, secondaries: [1: "Family", 2: "Hikers"], connected: false, in: context)
		base.makeRadio(radioB, preset: base.longFast, secondaries: [1: "Hikers", 2: "Family"], connected: false, in: context)
		let slots = try #require(ChannelConversations.slots(channels: radioAInfo.channels, usePreset: true, modemPreset: base.longFast))
		for slot in slots {
			context.insert(ChannelConversationEntity(key: slot.index, token: slot.token, name: slot.name))
		}
		for (id, slot) in [(Int64(1), Int32(1)), (2, 2)] {
			let message = MessageEntity()
			message.messageId = id
			message.messageTimestamp = Int32(id)
			message.channel = slot
			context.insert(message)
		}
		try context.save()
		let packets = MeshPackets(modelContainer: context.container)

		// Without A as the store's own radio, it would be a stray row and B the only radio.
		#expect(!UserRadios.areSeveral(in: context, counting: radioB, owner: 0))
		#expect(UserRadios.areSeveral(in: context, counting: radioB, owner: radioA))
		#expect(await packets.radioToShow(present: [radioB], preferred: radioB, owner: radioA) == radioB)

		let archived = await ChannelConversations.reconcile(radioNum: radioB, loRaConfig: nil, in: context, packets: packets, owner: radioA, preferredRadio: radioB, defaults: defaults.store)

		#expect(archived?.isEmpty == true)
		#expect(defaults.store.channelConversationsKeptByKey)
		let messages = try ModelContext(context.container).fetch(FetchDescriptor<MessageEntity>())
		#expect(Dictionary(uniqueKeysWithValues: messages.map { ($0.messageId, $0.channel) }) == [1: 1, 2: 2])
		let records = try ModelContext(context.container).fetch(FetchDescriptor<ChannelConversationEntity>(sortBy: [SortDescriptor(\.key)]))
		#expect(records.map(\.token) == slots.map(\.token))
	}
}
