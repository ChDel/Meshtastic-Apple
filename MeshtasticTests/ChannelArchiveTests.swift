//
//  ChannelArchiveTests.swift
//  MeshtasticTests
//
//  Feature 022 (T461): with several radios, a channel none of them has is listed under Archived,
//  worked out from the radios' channels rather than stored. main's archives from before the second
//  radio go back into their channel once one of the radios has it again. T462: back to one radio,
//  what several radios kept by key settles per channel before main's reconcile runs again.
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

	@Test("An archive made going back to one radio comes back by its channel key with several radios")
	func restoresAKeyArchive() async throws {
		let (context, _, radioBInfo) = try makeRadios(bSecondaries: [3: "Family"])
		let family = try base.key(of: radioBInfo, slot: 3)
		context.insert(ChannelConversationEntity(key: -1, token: family, name: "Family", archivedAt: .now))
		base.insertMessage(1, at: 1, key: family, radio: radioA, slot: -1, in: context)
		try context.save()
		let mesh = MeshPackets(modelContainer: context.container)

		#expect(await mesh.restoreArchivedConversations(slots: ChannelArchive.radioSlots(container: context.container), preferredRadio: radioA) == 1)

		let check = ModelContext(context.container)
		let message = try #require(try check.fetch(FetchDescriptor<MessageEntity>()).first)
		#expect(message.channel == 3)
		#expect(message.channelKey == family)
		#expect(try check.fetchCount(FetchDescriptor<ChannelConversationEntity>()) == 0)
		#expect(try base.conversation(of: radioBInfo, slot: 3, in: check) == [1])
	}

	@Test("A radio only a merged backup knows, without LoRa settings, brings main's archives of its channels back, a blank-named primary's too")
	func backupRadioRestoresItsChannels() async throws {
		let (context, _, _) = try makeRadios()
		let radioC: Int64 = 0x0C0C_0C0C
		let longTurbo = base.longTurbo
		let familyPSK = Data(repeating: 9, count: 32)
		let family = ChannelIdentity.key(name: "Family", psk: familyPSK, isSecondary: true, usePreset: true, modemPreset: longFast)
		// The backup's radio, on LongTurbo while A and B are on LongFast: its channels with their
		// saved keys and its observations, no LoRa settings.
		let primaryKey = ChannelIdentity.key(name: nil, psk: Data([1]), isSecondary: false, usePreset: true, modemPreset: longTurbo)
		let myInfo = MyInfoEntity()
		myInfo.myNodeNum = radioC
		context.insert(myInfo)
		let primary = ChannelEntity()
		primary.index = 0
		primary.psk = Data([1])
		primary.role = Int32(Channel.Role.primary.rawValue)
		primary.channelKey = primaryKey
		primary.myInfoChannel = myInfo
		context.insert(primary)
		let channel = ChannelEntity()
		channel.index = 4
		channel.name = "Family"
		channel.psk = familyPSK
		channel.role = Int32(Channel.Role.secondary.rawValue)
		channel.channelKey = family
		channel.myInfoChannel = myInfo
		context.insert(channel)
		context.insert(NodeObservationEntity(radioNum: radioC, nodeNum: 0x1234))
		// main's archives of Family and of the LongTurbo primary, from when the store had one radio.
		let familyToken = ChannelIdentity(name: "Family", psk: familyPSK, usePreset: true, modemPreset: longFast).token
		let longTurboToken = ChannelIdentity(name: nil, psk: Data([1]), usePreset: true, modemPreset: longTurbo).token
		context.insert(ChannelConversationEntity(key: -1, token: familyToken, name: "Family", archivedAt: .now))
		context.insert(ChannelConversationEntity(key: -2, token: longTurboToken, name: "LongTurbo", archivedAt: .now))
		base.insertMessage(1, at: 1, key: nil, radio: radioA, slot: -1, in: context)
		base.insertMessage(2, at: 2, key: nil, radio: radioA, slot: -2, in: context)
		try context.save()

		let slots = ChannelArchive.radioSlots(container: context.container)
		let primaryC = try #require(slots.first { $0.radio == radioC && $0.index == 0 })
		// From the effective name in the saved key: the preset's, for the blank name.
		#expect(primaryC.token == longTurboToken)
		let mesh = MeshPackets(modelContainer: context.container)
		#expect(await mesh.restoreArchivedConversations(slots: slots, preferredRadio: radioA) == 2)

		let check = ModelContext(context.container)
		let messages = try check.fetch(FetchDescriptor<MessageEntity>(sortBy: [SortDescriptor(\.messageId)]))
		#expect(messages.map(\.channel) == [4, 0])
		#expect(messages.map(\.channelKey) == [family, primaryKey])
		#expect(try check.fetchCount(FetchDescriptor<ChannelConversationEntity>(predicate: #Predicate { $0.key < 0 })) == 0)
	}

	// MARK: - The user's radios

	@Test("A stray radio row doesn't make the store multi-radio, nor keep its channels off the Archived list")
	func strayRadioRowDoesNotCount() throws {
		let context = try base.makeContext()
		base.makeRadio(radioA, preset: longFast, in: context)
		let strayInfo = base.makeRadio(radioB, preset: longFast, secondaries: [1: "Hikers"], connected: false, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioB, in: context)
		try context.save()
		#expect(!ChannelMessageQuery.isMultiRadio(in: context))
		#expect(!UserRadios.areSeveral(in: context, counting: radioA))
		#expect(try UserRadios.nodeNums(in: context) == [radioA])

		// A second radio of the user's: Hikers, only on the stray row, is on none of them.
		let radioC: Int64 = 0x0C0C_0C0C
		base.makeRadio(radioC, preset: longFast, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioC, in: context)
		let hikers = try base.key(of: strayInfo, slot: 1)
		base.insertMessage(1, at: 1, key: hikers, radio: radioA, slot: 1, in: context)
		try context.save()
		#expect(ChannelMessageQuery.isMultiRadio(in: context))
		#expect(ChannelArchive.entries(in: context) == [ChannelArchive.Entry(key: hikers)])
		#expect(!ChannelArchive.radioSlots(container: context.container).contains { $0.radio == radioB })

		// With observations (a merged backup's radio) it's one of the user's radios.
		context.insert(NodeObservationEntity(radioNum: radioB, nodeNum: 0x1234))
		try context.save()
		#expect(ChannelArchive.entries(in: context).isEmpty)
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

/// Feature 022 (T462): back to one radio, what several radios kept by key settles per channel
/// before `main`'s reconcile runs again.
@Suite("Channel conversations back to one radio")
struct ChannelSettleTests {
	private let base = ChannelConversationKeyTests()
	private var radioA: Int64 { base.radioA }
	private var radioB: Int64 { base.radioB }
	private var longFast: Int32 { base.longFast }

	private struct Store {
		let context: ModelContext
		let slots: [ChannelConversationSlot]
		let keys: [Int32: String]
		let family: String
	}

	private func token(_ name: String?, psk: Data) -> String {
		ChannelIdentity(name: name, psk: psk, usePreset: true, modemPreset: longFast).token
	}

	/// Radio A on LongFast with Hikers in slot 1, left alone after radio B was removed, and
	/// `main`'s records from before B: Family in slot 1, Old in slot 3. Messages: 1 Hikers in slot 2
	/// (B's slot for it), 2 Hikers in slot 1, 3 Family in slot 1, 4 LongFast in slot 0, 5 without a
	/// key in slot 1, 6 a direct message with Family's key in slot 1, 7 a reaction with Family's key
	/// in slot 3.
	private func makeStaleStore() throws -> Store {
		let context = try base.makeContext()
		let radioAInfo = base.makeRadio(radioA, preset: longFast, secondaries: [1: "Hikers"], in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		let hikers = try base.key(of: radioAInfo, slot: 1)
		let longFastKey = try base.key(of: radioAInfo, slot: 0)
		let familyPSK = Data(repeating: 9, count: 32)
		let family = ChannelIdentity.key(name: "Family", psk: familyPSK, isSecondary: true, usePreset: true, modemPreset: longFast)
		context.insert(ChannelConversationEntity(key: 0, token: token(nil, psk: Data([1])), name: "LongFast"))
		context.insert(ChannelConversationEntity(key: 1, token: token("Family", psk: familyPSK), name: "Family"))
		context.insert(ChannelConversationEntity(key: 3, token: token("Old", psk: familyPSK), name: "Old"))
		base.insertMessage(1, at: 1, key: hikers, radio: radioB, slot: 2, in: context)
		base.insertMessage(2, at: 2, key: hikers, radio: radioA, slot: 1, in: context)
		base.insertMessage(3, at: 3, key: family, radio: radioA, slot: 1, in: context)
		base.insertMessage(4, at: 4, key: longFastKey, radio: radioA, slot: 0, in: context)
		base.insertMessage(5, at: 5, key: nil, radio: radioA, slot: 1, in: context)
		let user = UserEntity()
		user.num = 42
		context.insert(user)
		let direct = MessageEntity()
		direct.messageId = 6
		direct.messageTimestamp = 6
		direct.channel = 1
		direct.channelKey = family
		direct.localNodeNum = radioA
		direct.toUser = user
		context.insert(direct)
		let reaction = MessageEntity()
		reaction.messageId = 7
		reaction.replyID = 3
		reaction.isEmoji = true
		reaction.channel = 3
		reaction.channelKey = family
		reaction.localNodeNum = radioA
		context.insert(reaction)
		try context.save()
		let slots = try #require(ChannelConversations.slots(channels: radioAInfo.channels, usePreset: true, modemPreset: longFast))
		let keys = ChannelArchive.slotKeys(channels: radioAInfo.channels, usePreset: true, modemPreset: longFast)
		return Store(context: context, slots: slots, keys: keys, family: family)
	}

	private func channels(in container: ModelContainer) throws -> [Int64: Int32] {
		let messages = try ModelContext(container).fetch(FetchDescriptor<MessageEntity>())
		return Dictionary(uniqueKeysWithValues: messages.map { ($0.messageId, $0.channel) })
	}

	/// Takes `radio`'s LoRa settings out of the store, as for a radio only a merged backup knows:
	/// `main`'s slots can't be read for it, its saved channel keys can.
	private func dropLoRaSettings(of radio: Int64, in container: ModelContainer) throws {
		let context = ModelContext(container)
		let node = try #require(try context.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == radio })).first)
		let lora = try #require(node.loRaConfig)
		node.loRaConfig = nil
		context.delete(lora)
		try context.save()
	}

	@Test("Back to one radio, messages settle by key: into their channel's slot, archived when the radio hasn't it, and the records are today's slots")
	func settlesByKey() async throws {
		let defaults = try TestDefaults()
		defer { defaults.remove() }
		let store = try makeStaleStore()
		defaults.store.channelConversationsKeptByKey = true
		let mesh = MeshPackets(modelContainer: store.context.container)

		let result = await ChannelConversations.reconcileOneRadio(radioA, slots: store.slots, keys: store.keys, packets: mesh, defaults: defaults.store)

		let archived = try #require(result)
		#expect(Set(archived) == [3, 7])
		#expect(!defaults.store.channelConversationsKeptByKey)
		// Messages without a key and direct messages stay where they are.
		#expect(try channels(in: store.context.container) == [1: 1, 2: 1, 3: -1, 4: 0, 5: 1, 6: 1, 7: -1])
		let records = try ModelContext(store.context.container).fetch(FetchDescriptor<ChannelConversationEntity>(sortBy: [SortDescriptor(\.key)]))
		#expect(records.map(\.key) == [-1, 0, 1])
		#expect(records.first?.token == store.family)
		#expect(records.first?.name == "Family")
		#expect(records.dropFirst().map(\.token) == store.slots.map(\.token))
	}

	@Test("Back to one radio whose LoRa settings aren't saved, messages settle from its saved keys, with main's tokens")
	func settlesFromSavedKeys() async throws {
		let defaults = try TestDefaults()
		defer { defaults.remove() }
		let store = try makeStaleStore()
		let container = store.context.container
		try dropLoRaSettings(of: radioA, in: container)
		defaults.store.channelConversationsKeptByKey = true
		let mesh = MeshPackets(modelContainer: container)

		let result = await ChannelConversations.settleOneRadio(radioA, container: container, packets: mesh, defaults: defaults.store)

		let archived = try #require(result)
		#expect(Set(archived) == [3, 7])
		#expect(!defaults.store.channelConversationsKeptByKey)
		#expect(try channels(in: container) == [1: 1, 2: 1, 3: -1, 4: 0, 5: 1, 6: 1, 7: -1])
		let records = try ModelContext(container).fetch(FetchDescriptor<ChannelConversationEntity>(sortBy: [SortDescriptor(\.key)]))
		#expect(records.map(\.key) == [-1, 0, 1])
		#expect(records.first?.token == store.family)
		#expect(records.dropFirst().map(\.token) == store.slots.map(\.token))
		#expect(records.dropFirst().map(\.name) == store.slots.map(\.name))

		// Once its settings are saved, main's reconcile finds the records are its slots.
		#expect(await mesh.reconcileChannelConversations(slots: store.slots).isEmpty)
		#expect(try channels(in: container) == [1: 1, 2: 1, 3: -1, 4: 0, 5: 1, 6: 1, 7: -1])
	}

	@Test("The settle from saved keys waits for a saved key on every channel, and only runs with the mark")
	func settleFromSavedKeysWaits() async throws {
		let defaults = try TestDefaults()
		defer { defaults.remove() }
		let store = try makeStaleStore()
		let container = store.context.container
		try dropLoRaSettings(of: radioA, in: container)
		let mesh = MeshPackets(modelContainer: container)
		let before = try channels(in: container)

		// No mark: a user who never had several radios, as on main.
		#expect(await ChannelConversations.settleOneRadio(radioA, container: container, packets: mesh, defaults: defaults.store) == nil)
		#expect(try channels(in: container) == before)

		// Hikers' key isn't saved: its messages would be archived for nothing.
		defaults.store.channelConversationsKeptByKey = true
		let context = ModelContext(container)
		let hikers = try #require(try context.fetch(FetchDescriptor<ChannelEntity>()).first { $0.index == 1 })
		hikers.channelKey = nil
		try context.save()
		#expect(await ChannelConversations.settleOneRadio(radioA, container: container, packets: mesh, defaults: defaults.store) == nil)
		#expect(defaults.store.channelConversationsKeptByKey)
		#expect(try channels(in: container) == before)
		#expect(try ModelContext(container).fetchCount(FetchDescriptor<ChannelConversationEntity>(predicate: #Predicate { $0.key < 0 })) == 0)
	}

	@Test("Without the mark, a one-radio store gets main's reconcile as on main")
	func withoutTheMarkItIsMainsReconcile() async throws {
		let defaults = try TestDefaults()
		defer { defaults.remove() }
		let store = try makeStaleStore()
		let mesh = MeshPackets(modelContainer: store.context.container)

		let result = await ChannelConversations.reconcileOneRadio(radioA, slots: store.slots, keys: store.keys, packets: mesh, defaults: defaults.store)

		// main's records say slot 1 was Family and slot 3 Old: both slots are archived whole.
		let archived = try #require(result)
		#expect(Set(archived) == [2, 3, 5, 7])
		#expect(try channels(in: store.context.container) == [1: 2, 2: -1, 3: -1, 4: 0, 5: -1, 6: 1, 7: -2])
		#expect(!defaults.store.channelConversationsKeptByKey)
	}

	@Test("On a stand-in for the store the mark is neither cleared nor set, and the reconcile is main's (T463)")
	@MainActor
	func standInLeavesTheMark() async throws {
		let defaults = try TestDefaults()
		defer { defaults.remove() }
		defaults.store.channelConversationsKeptByKey = true

		// One radio: main's reconcile, as without the mark.
		let store = try makeStaleStore()
		PersistenceController.markAsStandIn(store.context.container)
		let result = await ChannelConversations.reconcileOneRadio(radioA, slots: store.slots, keys: store.keys, packets: MeshPackets(modelContainer: store.context.container), defaults: defaults.store)
		#expect(Set(try #require(result)) == [2, 3, 5, 7])
		#expect(defaults.store.channelConversationsKeptByKey)

		// One radio without its LoRa settings: no settle.
		let unsettled = try makeStaleStore()
		let container = unsettled.context.container
		try dropLoRaSettings(of: radioA, in: container)
		PersistenceController.markAsStandIn(container)
		let before = try channels(in: container)
		#expect(await ChannelConversations.settleOneRadio(radioA, container: container, packets: MeshPackets(modelContainer: container), defaults: defaults.store) == nil)
		#expect(defaults.store.channelConversationsKeptByKey)
		#expect(try channels(in: container) == before)

		// Several radios: not marked.
		defaults.store.channelConversationsKeptByKey = false
		let context = try base.makeContext()
		base.makeRadio(radioA, preset: longFast, in: context)
		base.makeRadio(radioB, preset: longFast, in: context)
		try context.save()
		PersistenceController.markAsStandIn(context.container)
		let archived = await ChannelConversations.reconcile(radioNum: radioA, loRaConfig: nil, in: context, packets: MeshPackets(modelContainer: context.container), owner: 0, preferredRadio: radioA, defaults: defaults.store)
		#expect(archived?.isEmpty == true)
		#expect(!defaults.store.channelConversationsKeptByKey)
	}

	@Test("An archive made going back to one radio comes back through main's reconcile when the channel is added")
	func keyArchiveComesBackWithOneRadio() async throws {
		let defaults = try TestDefaults()
		defer { defaults.remove() }
		let context = try base.makeContext()
		let radioAInfo = base.makeRadio(radioA, preset: longFast, secondaries: [2: "Family"], in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		let family = try base.key(of: radioAInfo, slot: 2)
		let slots = try #require(ChannelConversations.slots(channels: radioAInfo.channels, usePreset: true, modemPreset: longFast))
		let primary = try #require(slots.first { $0.index == 0 })
		// main's record from before Family was added, and the archive a settle made of Family.
		context.insert(ChannelConversationEntity(key: 0, token: primary.token, name: primary.name))
		context.insert(ChannelConversationEntity(key: -1, token: family, name: "Family", archivedAt: .now))
		base.insertMessage(1, at: 1, key: family, radio: radioA, slot: -1, in: context)
		try context.save()
		let mesh = MeshPackets(modelContainer: context.container)

		let keys = ChannelArchive.slotKeys(channels: radioAInfo.channels, usePreset: true, modemPreset: longFast)
		let result = await ChannelConversations.reconcileOneRadio(radioA, slots: slots, keys: keys, packets: mesh, defaults: defaults.store)

		#expect(result?.isEmpty == true)
		#expect(try channels(in: context.container) == [1: 2])
		#expect(try ModelContext(context.container).fetchCount(FetchDescriptor<ChannelConversationEntity>(predicate: #Predicate { $0.key < 0 })) == 0)
	}

	@Test("Once ever at launch, a store with keyed messages (an earlier build of the branch) is marked to settle; one from main isn't")
	func launchMarksAKeyedStoreOnce() async throws {
		// A store from main: no message has a key.
		let defaults = try TestDefaults()
		defer { defaults.remove() }
		let fromMain = try base.makeContext()
		base.insertMessage(1, at: 1, key: nil, radio: radioA, in: fromMain)
		try fromMain.save()
		await MeshPackets(modelContainer: fromMain.container).upgradeChannelData(defaults: defaults.store)
		#expect(!defaults.store.channelConversationsKeptByKey)
		#expect(defaults.store.channelConversationsKeyCheckDone)

		// Checked once: keys its one radio writes from then on don't mark it.
		base.insertMessage(2, at: 2, key: "c3:open:Here", radio: radioA, in: fromMain)
		try fromMain.save()
		await MeshPackets(modelContainer: fromMain.container).upgradeChannelData(defaults: defaults.store)
		#expect(!defaults.store.channelConversationsKeptByKey)

		// A store an earlier build of the branch wrote: not checked on the empty stand-in for it (before
		// the first unlock, or when it couldn't be opened, T463), then checked for the first time.
		let other = try TestDefaults()
		defer { other.remove() }
		let fromBranch = try base.makeContext()
		base.insertMessage(1, at: 1, key: "c3:open:Here", radio: radioA, in: fromBranch)
		try fromBranch.save()
		let standIn = try base.makeContext().container
		PersistenceController.markAsStandIn(standIn)
		await MeshPackets(modelContainer: standIn).upgradeChannelData(defaults: other.store)
		MeshPackets.checkStoreForChannelKeysOnce(in: ModelContext(standIn), defaults: other.store)
		#expect(!other.store.channelConversationsKeyCheckDone)
		#expect(!other.store.channelConversationsKeptByKey)
		await MeshPackets(modelContainer: fromBranch.container).upgradeChannelData(defaults: other.store)
		#expect(other.store.channelConversationsKeptByKey)
		#expect(other.store.channelConversationsKeyCheckDone)
	}

	@Test("The background backfill waits for the launch key check, so a store from main isn't keyed first and marked")
	func maintenanceBackfillWaitsForTheKeyCheck() async throws {
		let defaults = try TestDefaults()
		defer { defaults.remove() }
		let context = try base.makeContext()
		let radioAInfo = base.makeRadio(radioA, preset: longFast, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		base.insertMessage(1, at: 1, key: nil, radio: radioA, in: context)
		try context.save()
		let longFastKey = try base.key(of: radioAInfo, slot: 0)
		let mesh = MeshPackets(modelContainer: context.container)

		#expect(try await mesh.maintenanceBackfillChunk(ownRadio: radioA, defaults: defaults.store) == 0)
		#expect(try ModelContext(context.container).fetch(FetchDescriptor<MessageEntity>()).first?.channelKey == nil)

		await mesh.upgradeChannelData(defaults: defaults.store)
		#expect(defaults.store.channelConversationsKeyCheckDone)
		#expect(!defaults.store.channelConversationsKeptByKey)
		#expect(try await mesh.maintenanceBackfillChunk(ownRadio: radioA, defaults: defaults.store) > 0)
		#expect(try ModelContext(context.container).fetch(FetchDescriptor<MessageEntity>()).first?.channelKey == longFastKey)
	}
}
