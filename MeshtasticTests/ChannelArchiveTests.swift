//
//  ChannelArchiveTests.swift
//  MeshtasticTests
//
//  Feature 022 (T461): with several radios, a channel none of them has is listed under Archived,
//  worked out from the radios' channels rather than stored. main's archives from before the second
//  radio go back into their channel once one of the radios has it again.
//

import Foundation
import MeshtasticProtobufs
import SwiftData
import Testing
@testable import Meshtastic

@Suite("Archived channels with several radios")
struct ChannelArchiveTests {
	private let base = ChannelConversationKeyTests()
	private var radioA: Int64 { base.radioA }
	private var radioB: Int64 { base.radioB }
	private var longFast: Int32 { base.longFast }

	/// Radios A and B on LongFast with keys saved; A has Hikers in slot 1.
	private func makeRadios(bSecondaries: [Int32: String] = [:]) throws -> (ModelContext, MyInfoEntity, MyInfoEntity) {
		let context = try base.makeContext()
		let radioAInfo = base.makeRadio(radioA, preset: longFast, secondaries: [1: "Hikers"], in: context)
		let radioBInfo = base.makeRadio(radioB, preset: longFast, secondaries: bSecondaries, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioB, in: context)
		try context.save()
		return (context, radioAInfo, radioBInfo)
	}

	private func removeChannel(_ slot: Int32, from radio: MyInfoEntity, in context: ModelContext) throws {
		let channel = try #require(radio.channels.first { $0.index == slot })
		context.delete(channel)
		try context.save()
	}

	private func addTapback(_ id: Int64, to replyID: Int64, key: String?, slot: Int32, in context: ModelContext) {
		let tapback = MessageEntity()
		tapback.messageId = id
		tapback.replyID = replyID
		tapback.isEmoji = true
		tapback.messagePayload = "👍"
		tapback.channel = slot
		tapback.channelKey = key
		tapback.localNodeNum = radioA
		context.insert(tapback)
	}

	// MARK: - The Archived list

	@Test("A channel none of the radios has is listed; one any radio has, connected or not, isn't")
	func listsChannelsOnNoRadio() throws {
		let (context, radioAInfo, _) = try makeRadios()
		let hikers = try base.key(of: radioAInfo, slot: 1)
		let longFastKey = try base.key(of: radioAInfo, slot: 0)
		base.insertMessage(1, at: 1, key: hikers, radio: radioA, slot: 1, in: context)
		base.insertMessage(2, at: 2, key: longFastKey, radio: radioB, in: context)
		try context.save()
		#expect(ChannelArchive.entries(in: context).isEmpty)

		try removeChannel(1, from: radioAInfo, in: context)
		#expect(ChannelArchive.entries(in: context) == [ChannelArchive.Entry(key: hikers)])
		#expect(ChannelArchive.entries(in: context).first?.name == "Hikers")
	}

	@Test("Rows without a key, main's archive and reactions alone don't make an archived channel")
	func leavesOutWhatIsNotAConversation() throws {
		let (context, radioAInfo, _) = try makeRadios()
		let hikers = try base.key(of: radioAInfo, slot: 1)
		base.insertMessage(1, at: 1, key: nil, radio: radioA, slot: 5, in: context)
		base.insertMessage(2, at: 2, key: "c3:open:Old", radio: radioA, slot: -1, in: context)
		addTapback(3, to: 99, key: "c3:open:Gone", slot: 2, in: context)
		base.insertMessage(4, at: 4, key: hikers, radio: radioA, slot: 1, in: context)
		try context.save()

		#expect(ChannelArchive.entries(in: context).isEmpty)
	}

	@Test("With one radio main's reconcile archives, so nothing is worked out")
	func oneRadioListsNothing() throws {
		let context = try base.makeContext()
		base.makeRadio(radioA, preset: longFast, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		base.insertMessage(1, at: 1, key: "c3:open:Gone", radio: radioA, slot: 3, in: context)
		try context.save()

		#expect(ChannelArchive.entries(in: context).isEmpty)
	}

	@Test("An archived channel's conversation is its key's messages from every radio and slot, read only")
	@MainActor
	func archivedConversationIsTheKeysMessages() throws {
		let (context, radioAInfo, _) = try makeRadios(bSecondaries: [4: "Hikers"])
		let hikers = try base.key(of: radioAInfo, slot: 1)
		base.insertMessage(1, at: 1, key: hikers, radio: radioA, slot: 1, in: context)
		base.insertMessage(2, at: 2, key: hikers, radio: radioB, slot: 4, in: context)
		base.insertMessage(3, at: 3, key: try base.key(of: radioAInfo, slot: 0), radio: radioA, slot: 1, in: context)
		addTapback(4, to: 1, key: hikers, slot: 1, in: context)
		let unread = MessageEntity()
		unread.messageId = 5
		unread.messageTimestamp = 5
		unread.channel = 4
		unread.channelKey = hikers
		unread.localNodeNum = radioB
		context.insert(unread)
		try context.save()
		try removeChannel(1, from: radioAInfo, in: context)
		let radioBInfo = try #require(try context.fetch(FetchDescriptor<MyInfoEntity>()).first { $0.myNodeNum == radioB })
		try removeChannel(4, from: radioBInfo, in: context)

		let entry = try #require(ChannelArchive.entries(in: context).first)
		let channel = ChannelArchive.channel(for: entry)
		#expect(channel === ChannelArchive.channel(for: entry))
		#expect(MessageDestination.channel(channel).isArchived)
		#expect(channel.name == "Hikers")
		let query = channel.messageQuery(context: context)
		let ids = try ChannelMessageQuery.fetch(query.messages(), limit: nil, in: context).map(\.messageId)
		#expect(ids == [5, 2, 1])
		#expect(try context.fetch(FetchDescriptor<MessageEntity>(predicate: query.tapbacks(to: [1]))).map(\.messageId) == [4])
		#expect(channel.listSummary(context: context).unread == 1)
		#expect(!channel.sharesMessagesWithOtherRadios(context: context))

		let matches = try MessageSearch.channelMatches(in: context, conversation: query.messages(), query: "m2")
		#expect(matches.map(\.messageId) == [2])
		let first = try #require(try MessageSearch.channelMatches(in: context, conversation: query.messages(), query: "m1").first)
		#expect(try MessageSearch.channelNewerCount(in: context, conversation: query.messages(), than: first) == 2)
	}

	@Test("A channel added back to any radio leaves the Archived list with its whole conversation")
	func channelBackOnARadio() throws {
		let (context, radioAInfo, radioBInfo) = try makeRadios()
		let hikers = try base.key(of: radioAInfo, slot: 1)
		base.insertMessage(1, at: 1, key: hikers, radio: radioA, slot: 1, in: context)
		try context.save()
		try removeChannel(1, from: radioAInfo, in: context)
		#expect(ChannelArchive.entries(in: context).count == 1)

		let channel = ChannelEntity()
		channel.index = 6
		channel.name = "Hikers"
		channel.psk = Data(repeating: 7, count: 32)
		channel.role = Int32(Channel.Role.secondary.rawValue)
		channel.myInfoChannel = radioBInfo
		context.insert(channel)
		try MultiRadioBackfill.updateChannelKeys(for: radioB, in: context)
		try context.save()

		#expect(ChannelArchive.entries(in: context).isEmpty)
		#expect(try base.conversation(of: radioBInfo, slot: 6, in: context) == [1])
	}

	// MARK: - main's archives from before the second radio

	/// main's archive of Hikers under key -1, made while the store had radio A alone.
	private func archiveHikers(messages ids: [Int64], radios: [Int64?], in context: ModelContext) throws {
		let token = ChannelIdentity(name: "Hikers", psk: Data(repeating: 7, count: 32), usePreset: true, modemPreset: longFast).token
		context.insert(ChannelConversationEntity(key: -1, token: token, name: "Hikers", archivedAt: .now))
		for (id, radio) in zip(ids, radios) {
			let message = MessageEntity()
			message.messageId = id
			message.messageTimestamp = Int32(id)
			message.channel = -1
			message.localNodeNum = radio
			message.messagePayload = "m\(id)"
			context.insert(message)
		}
		addTapback(90, to: ids[0], key: nil, slot: -1, in: context)
		try context.save()
	}

	@Test("main's archive goes back into its channel once one of the radios has it")
	func restoresMainsArchive() async throws {
		let (context, radioAInfo, radioBInfo) = try makeRadios(bSecondaries: [3: "Hikers"])
		try removeChannel(1, from: radioAInfo, in: context)
		try archiveHikers(messages: [1, 2], radios: [radioA, nil], in: context)
		let mesh = MeshPackets(modelContainer: context.container)

		let slots = ChannelArchive.radioSlots(container: context.container)
		#expect(await mesh.restoreArchivedConversations(slots: slots, preferredRadio: radioA) == 3)

		let check = ModelContext(context.container)
		let hikers = try #require(MultiRadioBackfill.storedChannelKeys(for: radioB, container: context.container)[3])
		let messages = try check.fetch(FetchDescriptor<MessageEntity>(sortBy: [SortDescriptor(\.messageId)]))
		#expect(messages.map(\.channel) == [3, 3, 3])
		#expect(messages.allSatisfy { $0.channelKey == hikers })
		// Each stays with the radio that received it.
		#expect(messages.map(\.localNodeNum) == [radioA, nil, radioA])
		#expect(try check.fetchCount(FetchDescriptor<ChannelConversationEntity>(predicate: #Predicate { $0.key < 0 })) == 0)
		#expect(try base.conversation(of: radioBInfo, slot: 3, in: check) == [1, 2])
		#expect(ChannelArchive.entries(in: check).isEmpty)
	}

	@Test("An archive whose channel none of the radios has stays in the Archived list")
	func keepsAnArchiveNoRadioHas() async throws {
		let (context, radioAInfo, _) = try makeRadios()
		try removeChannel(1, from: radioAInfo, in: context)
		try archiveHikers(messages: [1], radios: [radioA], in: context)
		let mesh = MeshPackets(modelContainer: context.container)

		#expect(await mesh.restoreArchivedConversations(slots: ChannelArchive.radioSlots(container: context.container), preferredRadio: radioA) == 0)

		let check = ModelContext(context.container)
		#expect(try check.fetch(FetchDescriptor<MessageEntity>()).allSatisfy { $0.channel == -1 })
		#expect(try check.fetchCount(FetchDescriptor<ChannelConversationEntity>(predicate: #Predicate { $0.key < 0 })) == 1)
	}

	@Test("A message goes to its own radio's slot for the channel, else the preferred radio's")
	func restoreUsesTheMessagesRadio() async throws {
		let (context, _, _) = try makeRadios(bSecondaries: [3: "Hikers"])
		try archiveHikers(messages: [1, 2, 3], radios: [radioA, radioB, nil], in: context)
		let mesh = MeshPackets(modelContainer: context.container)

		await mesh.restoreArchivedConversations(slots: ChannelArchive.radioSlots(container: context.container), preferredRadio: radioB)

		let check = ModelContext(context.container)
		let channels = Dictionary(uniqueKeysWithValues: try check.fetch(FetchDescriptor<MessageEntity>()).map { ($0.messageId, $0.channel) })
		#expect(channels == [1: 1, 2: 3, 3: 3, 90: 1])
	}

	@Test("The LoRa settings a save hasn't stored yet decide the radio's channels")
	func radioSlotsTakeTheUnsavedLoRaSettings() throws {
		let (context, _, _) = try makeRadios()
		var lora = Config.LoRaConfig()
		lora.usePreset = true
		lora.modemPreset = .longTurbo

		let slots = ChannelArchive.radioSlots(container: context.container, radioNum: radioA, loRaConfig: lora)
		#expect(slots.first { $0.radio == radioA && $0.index == 0 }?.key.hasSuffix(":LongTurbo") == true)
		#expect(slots.first { $0.radio == radioB && $0.index == 0 }?.key.hasSuffix(":LongFast") == true)
	}

	// MARK: - Deleting and replying

	@Test("Deleting an archived channel removes its key's messages and reactions, and nothing once a radio has it")
	func deletesAnArchivedChannel() async throws {
		let (context, radioAInfo, _) = try makeRadios()
		let hikers = try base.key(of: radioAInfo, slot: 1)
		let longFastKey = try base.key(of: radioAInfo, slot: 0)
		base.insertMessage(1, at: 1, key: hikers, radio: radioA, slot: 1, in: context)
		addTapback(2, to: 1, key: hikers, slot: 1, in: context)
		base.insertMessage(3, at: 3, key: longFastKey, radio: radioA, in: context)
		try context.save()
		let mesh = MeshPackets(modelContainer: context.container)

		// Hikers is still on A: nothing goes.
		await mesh.deleteArchivedChannel(key: hikers)
		#expect(try ModelContext(context.container).fetchCount(FetchDescriptor<MessageEntity>()) == 3)

		try removeChannel(1, from: radioAInfo, in: context)
		await mesh.deleteArchivedChannel(key: hikers)
		#expect(try ModelContext(context.container).fetch(FetchDescriptor<MessageEntity>()).map(\.messageId) == [3])
	}

	@Test("A notification's reply goes to the slot its radio has the channel in now, and nowhere once none has it")
	func replyChannelFollowsTheKey() throws {
		let (context, radioAInfo, _) = try makeRadios()
		let hikers = try base.key(of: radioAInfo, slot: 1)
		base.insertMessage(1, at: 1, key: hikers, radio: radioA, slot: 1, in: context)
		try context.save()
		#expect(ChannelConversations.replyChannel(forMessageId: 1, viaRadio: radioA, in: context) == 1)

		// A moves Hikers to slot 5.
		let channel = try #require(radioAInfo.channels.first { $0.index == 1 })
		channel.index = 5
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		try context.save()
		#expect(ChannelConversations.replyChannel(forMessageId: 1, viaRadio: radioA, in: context) == 5)
		#expect(ChannelConversations.replyChannel(forMessageId: 1, viaRadio: nil, in: context) == 5)
		// B doesn't have it.
		#expect(ChannelConversations.replyChannel(forMessageId: 1, viaRadio: radioB, in: context) == nil)

		try removeChannel(5, from: radioAInfo, in: context)
		#expect(ChannelConversations.replyChannel(forMessageId: 1, viaRadio: radioA, in: context) == nil)
	}

	@Test("With one radio a notification's reply goes where main's reconcile put the message")
	func replyChannelWithOneRadio() throws {
		let context = try base.makeContext()
		base.makeRadio(radioA, preset: longFast, in: context)
		base.insertMessage(1, at: 1, key: "c3:open:Gone", radio: radioA, slot: 2, in: context)
		try context.save()

		#expect(ChannelConversations.replyChannel(forMessageId: 1, viaRadio: radioA, in: context) == 2)
	}
}
