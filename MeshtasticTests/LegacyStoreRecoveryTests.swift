//
//  LegacyStoreRecoveryTests.swift
//  MeshtasticTests
//
//  Copyright(c) Garth Vander Houwen 11/3/26.
//

import Foundation
import MeshtasticProtobufs
import SwiftData
import Testing
@testable import Meshtastic

@Suite("Legacy store recovery")
@MainActor
struct LegacyStoreRecoveryTests {

	private let schema = Schema(versionedSchema: MeshtasticSchema.current)

	private func makeTempDir() throws -> URL {
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("LegacyStoreRecoveryTests-\(UUID().uuidString)", isDirectory: true)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		return dir
	}

	private func makeStore(at url: URL) throws -> ModelContainer {
		try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
		return try ModelContainer(
			for: schema,
			migrationPlan: MeshtasticMigrationPlan.self,
			configurations: ModelConfiguration(url: url, allowsSave: true)
		)
	}

	private func freshDefaults() -> UserDefaults {
		UserDefaults(suiteName: "LegacyStoreRecoveryTests-\(UUID().uuidString)")!
	}

	@discardableResult
	private func insertNode(_ num: Int64, name: String, into context: ModelContext) -> UserEntity {
		let node = NodeInfoEntity()
		node.num = num
		context.insert(node)
		let user = UserEntity()
		user.num = num
		user.longName = name
		user.userNode = node
		context.insert(user)
		return user
	}

	/// `keyed`: as the branch writes it, with its sender and `messageKey`.
	@discardableResult
	private func insertMessage(_ messageId: Int64, payload: String, from user: UserEntity, keyed: Bool = false, into context: ModelContext) -> MessageEntity {
		let message = MessageEntity()
		message.messageId = messageId
		message.messagePayload = payload
		message.fromUser = user
		if keyed {
			message.fromNum = user.num
			message.messageKey = MessageEntity.key(fromNum: user.num, messageId: messageId)
		}
		context.insert(message)
		return message
	}

	private func insertMyInfo(_ num: Int64, deviceId: Data? = nil, into context: ModelContext) {
		let myInfo = MyInfoEntity()
		myInfo.myNodeNum = num
		myInfo.deviceId = deviceId
		context.insert(myInfo)
	}

	/// The old store, written and closed before the recovery opens it.
	private func writeLegacyStore(at url: URL, radio: Int64) throws {
		let container = try makeStore(at: url)
		let context = ModelContext(container)
		insertMyInfo(radio, deviceId: Data([0xAB, 0xCD]), into: context)
		let radioUser = insertNode(radio, name: "Old Name", into: context)
		let other = insertNode(200, name: "Only Old", into: context)
		insertMessage(1, payload: "old only", from: other, into: context)
		insertMessage(2, payload: "old copy", from: radioUser, into: context)
		// The packet id of the live store's message 3, from another sender.
		insertMessage(3, payload: "other sender", from: other, into: context)
		try context.save()
	}

	// MARK: - Several radios (feature 022, T462)

	private let radioA: Int64 = 0x0A0A_0A0A
	private let radioB: Int64 = 0x0B0B_0B0B
	private let radioC: Int64 = 0x0C0C_0C0C
	private let peer: Int64 = 0x5555_5555

	private func makeMemoryContext() throws -> ModelContext {
		let config = ModelConfiguration("LegacyStoreRecoveryTests-\(UUID().uuidString)", schema: schema, isStoredInMemoryOnly: true, allowsSave: true)
		let context = ModelContext(try ModelContainer(for: schema, configurations: config))
		context.autosaveEnabled = false
		return context
	}

	/// One of the user's radios as a build of the branch writes it: connected, with a primary
	/// channel and a secondary, their keys stored. With `preset`, its node and LoRa settings too;
	/// without, a record with no node row. Returns the channel keys by slot.
	@discardableResult
	private func insertRadio(_ num: Int64, preset: Config.LoRaConfig.ModemPreset?, connected: Bool = true, into context: ModelContext) -> [Int32: String] {
		let myInfo = MyInfoEntity()
		myInfo.myNodeNum = num
		myInfo.lastConnected = connected ? Date(timeIntervalSince1970: 1_700_000_000) : nil
		myInfo.autoConnect = connected
		context.insert(myInfo)
		if let preset {
			let node = insertNode(num, name: "Radio \(num)", into: context).userNode
			let lora = LoRaConfigEntity()
			lora.regionCode = Int32(Config.LoRaConfig.RegionCode.us.rawValue)
			lora.usePreset = true
			lora.modemPreset = Int32(preset.rawValue)
			context.insert(lora)
			node?.loRaConfig = lora
			myInfo.myInfoNode = node
		}
		let primaryPSK = Data([1])
		let modemPreset = Int32((preset ?? .longFast).rawValue)
		var keys: [Int32: String] = [:]
		for (index, name) in [(Int32(0), ""), (Int32(1), "Family")] {
			let channel = ChannelEntity()
			channel.index = index
			channel.name = name
			channel.psk = index == 0 ? primaryPSK : Data(repeating: 7, count: 16)
			channel.role = Int32((index == 0 ? Channel.Role.primary : Channel.Role.secondary).rawValue)
			let key = channel.identityKey(primaryPSK: primaryPSK, usePreset: true, modemPreset: modemPreset)
			channel.channelKey = key
			channel.myInfoChannel = myInfo
			context.insert(channel)
			keys[index] = key
		}
		return keys
	}

	/// A store an earlier build of the branch wrote with three of the user's radios: A and B with
	/// their LoRa settings, C with no node row. Both A and B heard the peer's channel message.
	private func writeMultiRadioStore(at url: URL) throws -> [Int64: [Int32: String]] {
		let container = try makeStore(at: url)
		let context = ModelContext(container)
		var keys: [Int64: [Int32: String]] = [:]
		keys[radioA] = insertRadio(radioA, preset: .longFast, into: context)
		keys[radioB] = insertRadio(radioB, preset: .mediumSlow, into: context)
		keys[radioC] = insertRadio(radioC, preset: nil, into: context)
		let peerUser = insertNode(peer, name: "Peer", into: context)
		for radio in [radioA, radioB] {
			context.insert(NodeObservationEntity(radioNum: radio, nodeNum: peer))
			context.insert(PacketReceptionEntity(radioNum: radio, fromNum: peer, packetId: 9))
		}
		let message = insertMessage(9, payload: "Hello Family", from: peerUser, keyed: true, into: context)
		message.channel = 1
		message.toNum = MultiRadioBackfill.broadcastNum
		message.localNodeNum = radioA
		message.channelKey = keys[radioA]?[1]
		message.receivedBy = ReceivedBy.adding(radioB, to: ReceivedBy.token(radioA))
		try context.save()
		return keys
	}

	@Test("the old store merges into the live one for the same radio")
	func testMergeSameRadio() async throws {
		let dir = try makeTempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let legacyURL = dir.appendingPathComponent("AppSupport/Meshtastic.store")
		let liveURL = dir.appendingPathComponent("Group/Meshtastic.store")
		try writeLegacyStore(at: legacyURL, radio: 100)

		let live = try makeStore(at: liveURL)
		let liveContext = live.mainContext
		insertMyInfo(100, into: liveContext)
		let liveUser = insertNode(100, name: "New Name", into: liveContext)
		insertMessage(2, payload: "live copy", from: liveUser, into: liveContext)
		insertMessage(3, payload: "live only", from: liveUser, into: liveContext)
		try liveContext.save()

		let defaults = freshDefaults()
		let outcome = await LegacyStoreRecovery.recoverIfNeeded(
			into: live,
			liveStoreURL: liveURL,
			legacyStoreURL: legacyURL,
			backups: NodeBackupManager(baseURL: dir.appendingPathComponent("Backups")),
			defaults: defaults
		)
		#expect(outcome == .merged)

		let check = ModelContext(live)
		let messages = try check.fetch(FetchDescriptor<MessageEntity>())
		#expect(messages.count == 4)
		#expect(Set(messages.map(\.listID)) == ["200:1", "100:2", "100:3", "200:3"])
		// The live copy wins where both have the row.
		#expect(messages.filter { $0.messageId == 2 }.map(\.messagePayload) == ["live copy"])
		#expect(messages.first { $0.messageId == 1 }?.fromUser?.num == 200)
		// Another sender's message with a live message's packet id is a message of its own (T462).
		#expect(messages.first { $0.listID == "200:3" }?.messagePayload == "other sender")
		#expect(messages.first { $0.listID == "100:3" }?.messagePayload == "live only")

		let users = try check.fetch(FetchDescriptor<UserEntity>())
		#expect(users.filter { $0.num == 100 }.map(\.longName) == ["New Name"])
		#expect(users.contains { $0.num == 200 })
		#expect(try check.fetch(FetchDescriptor<MyInfoEntity>()).count == 1)

		// Renamed, not deleted, and not run a second time.
		#expect(!FileManager.default.fileExists(atPath: legacyURL.path))
		#expect(FileManager.default.fileExists(atPath: legacyURL.path + LegacyStoreRecovery.recoveredSuffix))
		#expect(await LegacyStoreRecovery.recoverIfNeeded(into: live, liveStoreURL: liveURL, legacyStoreURL: legacyURL, defaults: defaults) == .nothingToDo)
	}

	@Test("for another radio the old store becomes its backup, and copies under other radios go")
	func testDifferentRadioFilesBackup() async throws {
		let dir = try makeTempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let legacyURL = dir.appendingPathComponent("AppSupport/Meshtastic.store")
		let liveURL = dir.appendingPathComponent("Group/Meshtastic.store")
		try writeLegacyStore(at: legacyURL, radio: 100)

		let live = try makeStore(at: liveURL)
		insertMyInfo(300, into: live.mainContext)
		try live.mainContext.save()

		// One backup copied from the frozen store under another radio, one made long before, and
		// one made after recovery first ran, which copies the live store and must be kept.
		let backupDir = dir.appendingPathComponent("Backups", isDirectory: true)
		var index = BackupIndex()
		let backupDates = [
			(Int64(300), Date().addingTimeInterval(-3600)),
			(Int64(400), Date.distantPast),
			(Int64(500), Date().addingTimeInterval(3600))
		]
		for (num, created) in backupDates {
			let path = BackupKey.forNode(num)
			let folder = backupDir.appendingPathComponent(path, isDirectory: true)
			try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
			try Data("x".utf8).write(to: folder.appendingPathComponent("Meshtastic.store"))
			let entry = BackupEntry(nodeNum: num, deviceId: nil, nodeName: nil, createdAt: created, fileSize: 1, checksum: "unused", backupPath: path)
			index.entries[entry.key] = entry
		}
		try JSONEncoder().encode(index).write(to: backupDir.appendingPathComponent("backup-index.json"))
		let backups = NodeBackupManager(baseURL: backupDir)
		// The old build last wrote the store a day ago. Set last: SQLite touches the files when the
		// store written above is closed.
		let frozenAt = Date().addingTimeInterval(-86_400)
		for suffix in ["", "-wal"] where FileManager.default.fileExists(atPath: legacyURL.path + suffix) {
			try FileManager.default.setAttributes([.modificationDate: frozenAt], ofItemAtPath: legacyURL.path + suffix)
		}

		let outcome = await LegacyStoreRecovery.recoverIfNeeded(
			into: live,
			liveStoreURL: liveURL,
			legacyStoreURL: legacyURL,
			backups: backups,
			defaults: freshDefaults()
		)
		#expect(outcome == .filedAsBackup(nodeNum: 100))

		#expect(backups.hasBackup(forNode: 100))
		// Not a copy of the live store, so the launch merge brings it in (T462).
		#expect(backups.unmergedBackups.contains { $0.nodeNum == 100 })
		#expect(!backups.hasBackup(forNode: 300))
		#expect(backups.hasBackup(forNode: 400))
		#expect(backups.hasBackup(forNode: 500))
		#expect(try ModelContext(live).fetch(FetchDescriptor<MessageEntity>()).isEmpty)
	}

	@Test("a failed attempt is retried on later launches, a limited number of times")
	func testFailureRetries() async throws {
		let dir = try makeTempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let legacyURL = dir.appendingPathComponent("AppSupport/Meshtastic.store")
		try FileManager.default.createDirectory(at: legacyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
		try Data("not a store".utf8).write(to: legacyURL)
		let liveURL = dir.appendingPathComponent("Group/Meshtastic.store")
		let live = try makeStore(at: liveURL)

		let defaults = freshDefaults()
		func attempt() async -> LegacyStoreRecovery.Outcome {
			await LegacyStoreRecovery.recoverIfNeeded(into: live, liveStoreURL: liveURL, legacyStoreURL: legacyURL, defaults: defaults)
		}
		for _ in 0..<LegacyStoreRecovery.maxAttempts {
			#expect(await attempt() == .failed)
		}
		#expect(await attempt() == .nothingToDo)
		#expect(FileManager.default.fileExists(atPath: legacyURL.path))
	}

	@Test("nothing happens when the store never moved")
	func testSameLocationDoesNothing() async throws {
		let dir = try makeTempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let url = dir.appendingPathComponent("Meshtastic.store")
		let live = try makeStore(at: url)
		#expect(await LegacyStoreRecovery.recoverIfNeeded(into: live, liveStoreURL: url, legacyStoreURL: url, defaults: freshDefaults()) == .nothingToDo)
	}

	@Test("a message is its sender and packet id, with a key or without: another sender's with a live packet id is added (T462)")
	func testMessagesMergeBySenderAndPacketId() throws {
		let live = try makeMemoryContext()
		let liveRadio = insertNode(100, name: "Radio", into: live)
		insertMessage(5, payload: "live", from: liveRadio, keyed: true, into: live)
		insertMessage(6, payload: "live 6", from: liveRadio, into: live)
		try live.save()

		let legacy = try makeMemoryContext()
		let legacyRadio = insertNode(100, name: "Radio", into: legacy)
		let other = insertNode(200, name: "Other", into: legacy)
		insertMessage(5, payload: "old copy", from: legacyRadio, keyed: true, into: legacy)
		insertMessage(5, payload: "other sender", from: other, keyed: true, into: legacy)
		insertMessage(6, payload: "old 6", from: legacyRadio, keyed: true, into: legacy)
		insertMessage(7, payload: "old only", from: other, into: legacy)
		try legacy.save()

		try LegacyStoreRecovery.merge(from: legacy, into: live)

		let messages = try ModelContext(live.container).fetch(FetchDescriptor<MessageEntity>())
		#expect(messages.count == 4)
		let payloads = Dictionary(messages.map { ($0.listID, $0.messagePayload ?? "") }, uniquingKeysWith: { first, _ in first })
		#expect(payloads == ["100:5": "live", "100:6": "live 6", "200:5": "other sender", "200:7": "old only"])
	}

	@Test("a store an earlier build of the branch wrote with several radios keeps each radio's data (T462)")
	func testMultiRadioStoreSurvivesRecovery() async throws {
		let dir = try makeTempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let legacyURL = dir.appendingPathComponent("AppSupport/Meshtastic.store")
		let liveURL = dir.appendingPathComponent("Group/Meshtastic.store")
		let keys = try writeMultiRadioStore(at: legacyURL)

		let live = try makeStore(at: liveURL)
		let outcome = await LegacyStoreRecovery.recoverIfNeeded(
			into: live,
			liveStoreURL: liveURL,
			legacyStoreURL: legacyURL,
			backups: NodeBackupManager(baseURL: dir.appendingPathComponent("Backups")),
			defaults: freshDefaults()
		)
		#expect(outcome == .merged)

		let check = ModelContext(live)
		#expect(try UserRadios.nodeNums(in: check) == [radioA, radioB, radioC])
		// Each radio's channels with their keys, C's too though it has no node row.
		for radio in [radioA, radioB, radioC] {
			#expect(MultiRadioBackfill.storedChannelKeys(for: radio, container: live) == keys[radio])
		}
		// A's and B's LoRa settings, so their keys and meshes are known before they reconnect.
		#expect(try check.fetchCount(FetchDescriptor<LoRaConfigEntity>()) == 2)
		#expect(MultiRadioBackfill.computedChannelKeys(for: radioA, container: live) == keys[radioA])
		#expect(MultiRadioBackfill.computedChannelKeys(for: radioB, container: live) == keys[radioB])
		let networks = MultiRadioBackfill.savedNetworks(container: live)
		#expect(Set(networks.keys) == [radioA, radioB])
		#expect(networks[radioA] != networks[radioB])

		// Observations, receptions, and the message with its keys and radios.
		let observations = Set(try check.fetch(FetchDescriptor<NodeObservationEntity>()).map(\.key))
		#expect(observations == [NodeObservationEntity.key(radioNum: radioA, nodeNum: peer), NodeObservationEntity.key(radioNum: radioB, nodeNum: peer)])
		let receptions = Set(try check.fetch(FetchDescriptor<PacketReceptionEntity>()).map(\.key))
		#expect(receptions == [PacketReceptionEntity.key(radioNum: radioA, fromNum: peer, packetId: 9), PacketReceptionEntity.key(radioNum: radioB, fromNum: peer, packetId: 9)])
		let messages = try check.fetch(FetchDescriptor<MessageEntity>())
		#expect(messages.count == 1)
		let message = try #require(messages.first)
		#expect(message.messageKey == MessageEntity.key(fromNum: peer, messageId: 9))
		#expect(message.channelKey == keys[radioA]?[1])
		#expect(message.localNodeNum == radioA)
		#expect(message.receivedBy == ReceivedBy.adding(radioB, to: ReceivedBy.token(radioA)))
		#expect(message.fromUser?.num == peer)
	}

	@Test("a store with one of the user's radios is recovered as on main: no LoRa settings, a stray record's channels left out")
	func testOneRadioStoreAsOnMain() async throws {
		let dir = try makeTempDir()
		defer { try? FileManager.default.removeItem(at: dir) }
		let legacyURL = dir.appendingPathComponent("AppSupport/Meshtastic.store")
		let liveURL = dir.appendingPathComponent("Group/Meshtastic.store")
		let keys: [Int32: String]
		do {
			let container = try makeStore(at: legacyURL)
			let context = ModelContext(container)
			keys = insertRadio(radioA, preset: .longFast, into: context)
			// A record of a radio the store never kept data for, as older stores can hold.
			insertRadio(radioC, preset: nil, connected: false, into: context)
			try context.save()
		}

		let live = try makeStore(at: liveURL)
		let outcome = await LegacyStoreRecovery.recoverIfNeeded(
			into: live,
			liveStoreURL: liveURL,
			legacyStoreURL: legacyURL,
			backups: NodeBackupManager(baseURL: dir.appendingPathComponent("Backups")),
			defaults: freshDefaults()
		)
		#expect(outcome == .merged)

		let check = ModelContext(live)
		#expect(try check.fetchCount(FetchDescriptor<MyInfoEntity>()) == 2)
		#expect(try check.fetchCount(FetchDescriptor<LoRaConfigEntity>()) == 0)
		#expect(MultiRadioBackfill.storedChannelKeys(for: radioA, container: live) == keys)
		#expect(MultiRadioBackfill.storedChannelKeys(for: radioC, container: live).isEmpty)
		#expect(try check.fetchCount(FetchDescriptor<ChannelEntity>()) == 2)
	}
}
