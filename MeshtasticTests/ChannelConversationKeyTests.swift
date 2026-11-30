//
//  ChannelConversationKeyTests.swift
//  MeshtasticTests
//
//  Feature 022 with main's channel conversations (#2942): with several radios, a channel's
//  conversation is every message with its key, whichever radio heard it, and follows the channel,
//  not the slot. A channel is its effective name and key, as on main; the mesh isn't part of it.
//

import Foundation
import MeshtasticProtobufs
import SwiftData
import Testing
@testable import Meshtastic

/// A defaults suite of a test's own, so the app's defaults aren't touched; removed after the test.
struct TestDefaults {
	let name = "MeshtasticTests-\(UUID().uuidString)"
	let store: UserDefaults

	init() throws {
		store = try #require(UserDefaults(suiteName: name))
	}

	func remove() {
		store.removePersistentDomain(forName: name)
	}
}

@Suite("Channel conversations across radios")
struct ChannelConversationKeyTests {

	let radioA: Int64 = 0x0A0A_0A0A
	let radioB: Int64 = 0x0B0B_0B0B
	let longFast = Int32(Config.LoRaConfig.ModemPreset.longFast.rawValue)
	let longTurbo = Int32(Config.LoRaConfig.ModemPreset.longTurbo.rawValue)

	func makeContext() throws -> ModelContext {
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let config = ModelConfiguration("ChannelConversationKeyTests-\(UUID().uuidString)", schema: schema, isStoredInMemoryOnly: true, allowsSave: true)
		return ModelContext(try ModelContainer(for: schema, configurations: config))
	}

	/// A radio on `preset` with the default unnamed primary and the given named secondaries.
	/// Connected with this version unless `connected` is false: then it's a stray radio row from
	/// an older version, which isn't one of the user's radios (`UserRadios`).
	@discardableResult
	func makeRadio(_ num: Int64, preset: Int32, secondaries: [Int32: String] = [:], connected: Bool = true, in context: ModelContext) -> MyInfoEntity {
		let node = NodeInfoEntity()
		node.num = num
		node.id = num
		context.insert(node)
		let lora = LoRaConfigEntity()
		lora.usePreset = true
		lora.modemPreset = preset
		context.insert(lora)
		node.loRaConfig = lora
		let myInfo = MyInfoEntity()
		myInfo.myNodeNum = num
		myInfo.myInfoNode = node
		myInfo.lastConnected = connected ? .now : nil
		context.insert(myInfo)
		let primary = ChannelEntity()
		primary.index = 0
		primary.psk = Data([1])
		primary.role = Int32(Channel.Role.primary.rawValue)
		primary.myInfoChannel = myInfo
		context.insert(primary)
		for (index, name) in secondaries {
			let channel = ChannelEntity()
			channel.index = index
			channel.name = name
			channel.psk = Data(repeating: 7, count: 32)
			channel.role = Int32(Channel.Role.secondary.rawValue)
			channel.myInfoChannel = myInfo
			context.insert(channel)
		}
		return myInfo
	}

	func setPreset(_ preset: Int32, on radio: MyInfoEntity, in context: ModelContext) throws {
		radio.myInfoNode?.loRaConfig?.modemPreset = preset
		try MultiRadioBackfill.updateChannelKeys(for: radio.myNodeNum, in: context)
		try context.save()
	}

	func key(of radio: MyInfoEntity, slot: Int32) throws -> String {
		try #require(radio.channels.first { $0.index == slot }?.channelKey)
	}

	func insertMessage(_ id: Int64, at seconds: Int32, key: String?, radio: Int64, slot: Int32 = 0, in context: ModelContext) {
		let message = MessageEntity()
		message.messageId = id
		message.messageTimestamp = seconds
		message.channel = slot
		message.channelKey = key
		message.localNodeNum = radio
		message.read = true
		message.messagePayload = "m\(id)"
		context.insert(message)
	}

	/// The conversation for `radio`'s slot, oldest first, by message id.
	func conversation(of radio: MyInfoEntity, slot: Int32 = 0, in context: ModelContext) throws -> [Int64] {
		let query = ChannelMessageQuery(channelIndex: slot, channelKey: try key(of: radio, slot: slot), radioNum: radio.myNodeNum, multiRadio: true)
		return try ChannelMessageQuery.fetch(query.messages(), limit: nil, in: context).reversed().map(\.messageId)
	}

	// MARK: - The conversation follows the channel

	@Test("A radio that switches preset shows the new channel's conversation; the old one's stays with the radio that has it")
	func presetSwitchFollowsTheChannel() throws {
		let context = try makeContext()
		let radioAInfo = makeRadio(radioA, preset: longFast, in: context)
		let radioBInfo = makeRadio(radioB, preset: longFast, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioB, in: context)
		try context.save()
		let longFastKey = try key(of: radioAInfo, slot: 0)
		#expect(try key(of: radioBInfo, slot: 0) == longFastKey)

		// Both radios on LongFast: each message is stored once, under whichever radio heard it first.
		for id in Int64(1)...4 {
			insertMessage(id, at: Int32(id), key: longFastKey, radio: id.isMultiple(of: 2) ? radioB : radioA, in: context)
		}
		try context.save()

		try setPreset(longTurbo, on: radioBInfo, in: context)
		let longTurboKey = try key(of: radioBInfo, slot: 0)
		#expect(longTurboKey != longFastKey)
		#expect(longTurboKey.hasSuffix(":LongTurbo"))
		insertMessage(5, at: 11, key: longTurboKey, radio: radioB, in: context)
		insertMessage(6, at: 50, key: longFastKey, radio: radioA, in: context)
		try context.save()

		#expect(try conversation(of: radioBInfo, in: context) == [5])
		#expect(try conversation(of: radioAInfo, in: context) == [1, 2, 3, 4, 6])
		// No row marks the change: that's for main's archive, with one radio.
		#expect(try context.fetch(FetchDescriptor<MessageEntity>()).allSatisfy { !$0.isSystemEvent })

		// Back on LongFast, B shows that channel's messages again, including A's from meanwhile.
		try setPreset(longFast, on: radioBInfo, in: context)
		#expect(try conversation(of: radioBInfo, in: context) == [1, 2, 3, 4, 6])
	}

	@Test("A named channel two radios have is one conversation, whatever their presets: the mesh isn't part of a channel")
	func namedChannelSharedAcrossPresets() throws {
		let context = try makeContext()
		let radioAInfo = makeRadio(radioA, preset: longFast, secondaries: [1: "GoD's"], in: context)
		let radioBInfo = makeRadio(radioB, preset: longTurbo, secondaries: [2: "GoD's"], in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioB, in: context)
		try context.save()
		let shared = try key(of: radioAInfo, slot: 1)
		#expect(try key(of: radioBInfo, slot: 2) == shared)
		#expect(ChannelMessageQuery.slots(for: shared, among: [radioA, radioB], in: context) == [
			ChannelSlot(radio: radioA, index: 1), ChannelSlot(radio: radioB, index: 2)
		])

		insertMessage(1, at: 1, key: shared, radio: radioA, slot: 1, in: context)
		insertMessage(2, at: 2, key: shared, radio: radioB, slot: 2, in: context)
		try context.save()
		#expect(try conversation(of: radioAInfo, slot: 1, in: context) == [1, 2])
		#expect(try conversation(of: radioBInfo, slot: 2, in: context) == [1, 2])
	}

	@Test("Messages main's reconcile archived are in the archive, not in a channel that has their key, until they're moved back")
	func archivedMessagesStayArchived() throws {
		let context = try makeContext()
		let radioAInfo = makeRadio(radioA, preset: longFast, in: context)
		makeRadio(radioB, preset: longFast, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		try context.save()
		let longFastKey = try key(of: radioAInfo, slot: 0)
		insertMessage(1, at: 1, key: longFastKey, radio: radioA, slot: -1, in: context)
		insertMessage(2, at: 2, key: longFastKey, radio: radioA, in: context)
		try context.save()

		#expect(try conversation(of: radioAInfo, in: context) == [2])
		let archive = ChannelMessageQuery(channelIndex: -1, channelKey: nil, radioNum: 0, multiRadio: false)
		#expect(try ChannelMessageQuery.fetch(archive.messages(), limit: nil, in: context).map(\.messageId) == [1])
	}

	@Test("The delete warning counts a channel another radio has")
	@MainActor
	func deleteWarningFollowsOtherRadios() throws {
		let context = try makeContext()
		let radioAInfo = makeRadio(radioA, preset: longFast, in: context)
		let radioBInfo = makeRadio(radioB, preset: longTurbo, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioB, in: context)
		try context.save()
		let primaryA = try #require(radioAInfo.channels.first { $0.index == 0 })
		#expect(!primaryA.sharesMessagesWithOtherRadios(context: context))

		try setPreset(longFast, on: radioBInfo, in: context)
		#expect(primaryA.sharesMessagesWithOtherRadios(context: context))
	}

	// MARK: - Earlier builds' channel data

	@Test("Change rows from an earlier build are left out, then removed; old keys are converted")
	func earlierBuildsRowsUpgraded() throws {
		let context = try makeContext()
		let radioAInfo = makeRadio(radioA, preset: longFast, secondaries: [1: "Hikers"], in: context)
		makeRadio(radioB, preset: longFast, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		try context.save()
		let hikers = try key(of: radioAInfo, slot: 1)
		let tail = hikers.dropFirst("\(ChannelIdentity.keyVersion):".count)
		// A c2 key from another mesh, and a c1 key: both the same Hikers channel now.
		insertMessage(1, at: 1, key: "c2:r1.p6.906875:\(tail)", radio: radioB, slot: 3, in: context)
		insertMessage(2, at: 2, key: "c1:\(tail)", radio: radioA, slot: 1, in: context)
		let change = MessageEntity()
		change.systemEvent = MessageEntity.SystemEvent.channelChanged.rawValue
		change.messageId = -5
		change.messageTimestamp = 3
		change.channel = 1
		change.channelKey = hikers
		change.previousChannelKey = "c2:r1.p0.906875:open:Old"
		change.localNodeNum = radioA
		change.read = true
		context.insert(change)
		// A channel only a merged backup's radio has, with no LoRa settings to compute from.
		let backupChannel = ChannelEntity()
		backupChannel.index = 4
		backupChannel.channelKey = "c2:r1.p0.906875:\(tail)"
		context.insert(backupChannel)
		try context.save()

		// The change row never shows, with one radio or several.
		let slotQuery = ChannelMessageQuery(channelIndex: 1, channelKey: nil, radioNum: radioA, multiRadio: false)
		#expect(try ChannelMessageQuery.fetch(slotQuery.messages(), limit: nil, in: context).map(\.messageId) == [2])
		#expect(try conversation(of: radioAInfo, slot: 1, in: context).isEmpty)

		// B's primary gets its first key, the backup's channel and both messages are converted, and the row goes.
		#expect(try MultiRadioBackfill.runChannelUpgradeChunk(in: context) == 5)
		#expect(try MultiRadioBackfill.runChannelUpgradeChunk(in: context) == 0)
		#expect(try conversation(of: radioAInfo, slot: 1, in: context) == [1, 2])
		#expect(try context.fetch(FetchDescriptor<MessageEntity>()).allSatisfy { !$0.isSystemEvent })
		#expect(backupChannel.channelKey == hikers)
	}

	@Test("The launch upgrade runs on the packet actor and leaves nothing to convert")
	func launchUpgrade() async throws {
		let context = try makeContext()
		insertMessage(1, at: 1, key: "c2:?:open:Elsewhere", radio: radioA, in: context)
		insertMessage(2, at: 2, key: "c1:open:Here", radio: radioA, in: context)
		try context.save()

		// Its own defaults: the launch check marks a store with keys (T462).
		let defaults = try TestDefaults()
		defer { defaults.remove() }
		await MeshPackets(modelContainer: context.container).upgradeChannelData(defaults: defaults.store)

		let keys = try ModelContext(context.container).fetch(FetchDescriptor<MessageEntity>(sortBy: [SortDescriptor(\.messageId)])).map(\.channelKey)
		#expect(keys == ["c3:open:Elsewhere", "c3:open:Here"])
	}
}

/// Channel keys read as saved, not from a long-lived context's older copies (T382, review V24).
@Suite("Channel keys read as saved across contexts")
struct ChannelKeyStaleContextTests {
	private let base = ChannelConversationKeyTests()
	private var radioA: Int64 { base.radioA }
	private var radioB: Int64 { base.radioB }
	private var longFast: Int32 { base.longFast }
	private var longTurbo: Int32 { base.longTurbo }

	@Test("A view's context from before the switch still shows the switched radio's new channel")
	@MainActor
	func staleContextReadsSavedKey() throws {
		let viewContext = try base.makeContext()
		let radioAInfo = base.makeRadio(radioA, preset: longFast, in: viewContext)
		base.makeRadio(radioB, preset: longFast, in: viewContext)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: viewContext)
		try MultiRadioBackfill.updateChannelKeys(for: radioB, in: viewContext)
		try viewContext.save()
		let longFastKey = try base.key(of: radioAInfo, slot: 0)
		// The view holds B's primary channel, as loaded before the switch.
		let viewChannel = try #require(try viewContext.fetch(FetchDescriptor<ChannelEntity>()).first { $0.myInfoChannel?.myNodeNum == radioB && $0.index == 0 })
		_ = viewChannel.channelKey

		// The packet actor's context saves B's move to LongTurbo.
		let packetContext = ModelContext(viewContext.container)
		let radioBInPackets = try #require(try packetContext.fetch(FetchDescriptor<MyInfoEntity>()).first { $0.myNodeNum == radioB })
		try base.setPreset(longTurbo, on: radioBInPackets, in: packetContext)
		// A sends on LongFast afterwards.
		base.insertMessage(1, at: 200, key: longFastKey, radio: radioA, in: packetContext)
		try packetContext.save()

		let query = viewChannel.messageQuery(context: viewContext)
		#expect(query.channelKey?.hasSuffix(":LongTurbo") == true)
		let ids = try ChannelMessageQuery.fetch(query.messages(), limit: nil, in: viewContext).map(\.messageId)
		// Before the fix, B's conversation could show A's LongFast message.
		#expect(!ids.contains(1))
		// And "Via" on A's LongFast channel no longer offers B.
		#expect(ChannelMessageQuery.slots(for: longFastKey, among: [radioA, radioB], in: viewContext) == [ChannelSlot(radio: radioA, index: 0)])
	}

	@Test("A LoRa change ingested after a rename saved elsewhere keeps the new name's key")
	func actorDoesNotWriteBackARenamedChannel() async throws {
		let context = try base.makeContext()
		base.makeRadio(radioA, preset: longFast, secondaries: [1: "Hikers"], in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		try context.save()
		let packets = MeshPackets(modelContainer: context.container)
		var lora = Config.LoRaConfig()
		lora.usePreset = true
		lora.modemPreset = .longFast
		// The actor loads A's channels into its own context.
		await packets.upsertLoRaConfigPacket(config: lora, nodeNum: radioA)

		// The Channels editor (main context) renames slot 1 and saves.
		let editor = ModelContext(context.container)
		let hikers = try #require(try editor.fetch(FetchDescriptor<ChannelEntity>()).first { $0.index == 1 })
		hikers.name = "Bikers"
		try editor.save()
		try MultiRadioBackfill.updateSavedChannelKeys(for: radioA, container: context.container)

		// Then the radio's LoRa config arrives with a new preset.
		lora.modemPreset = .longTurbo
		await packets.upsertLoRaConfigPacket(config: lora, nodeNum: radioA)

		let stored = MultiRadioBackfill.storedChannelKeys(for: radioA, container: context.container)
		#expect(stored[1]?.hasSuffix(":Bikers") == true)
		#expect(stored[0]?.hasSuffix(":LongTurbo") == true)
	}

	@Test("A channel-list row reads its preview and unread count from the conversation")
	@MainActor
	func listSummaryFollowsTheConversation() throws {
		let context = try base.makeContext()
		let radioAInfo = base.makeRadio(radioA, preset: longFast, in: context)
		let radioBInfo = base.makeRadio(radioB, preset: longFast, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioA, in: context)
		try MultiRadioBackfill.updateChannelKeys(for: radioB, in: context)
		try context.save()
		let longFastKey = try base.key(of: radioAInfo, slot: 0)
		try base.setPreset(longTurbo, on: radioBInfo, in: context)
		let longTurboKey = try base.key(of: radioBInfo, slot: 0)
		base.insertMessage(1, at: 150, key: longTurboKey, radio: radioB, in: context)
		base.insertMessage(2, at: 200, key: longFastKey, radio: radioA, in: context)
		let unread = MessageEntity()
		unread.messageId = 3
		unread.messageTimestamp = 210
		unread.channel = 0
		unread.channelKey = longFastKey
		unread.localNodeNum = radioA
		unread.read = false
		unread.messagePayload = "m3"
		context.insert(unread)
		try context.save()

		let primaryB = try #require(radioBInfo.channels.first { $0.index == 0 })
		let summaryB = primaryB.listSummary(context: context)
		// Not A's LongFast messages in the same slot number (T382).
		#expect(summaryB.latest?.messageId == 1)
		#expect(summaryB.unread == 0)
		let primaryA = try #require(radioAInfo.channels.first { $0.index == 0 })
		let summaryA = primaryA.listSummary(context: context)
		#expect(summaryA.latest?.messageId == 3)
		#expect(summaryA.unread == 1)
	}
}
