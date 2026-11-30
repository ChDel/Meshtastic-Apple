//
//  BackupMergeTests.swift
//  MeshtasticTests
//
//  Feature 022 (T030, D-09): merging one radio's backup into the shared store.
//

import Foundation
import CryptoKit
import MeshtasticProtobufs
import SQLite3
import SwiftData
import Testing
@testable import Meshtastic

@Suite("Backup merge into the shared store")
struct BackupMergeTests {

	private let radioA: Int64 = 0x0A0A_0A0A
	private let radioB: Int64 = 0x0B0B_0B0B
	private let shared: Int64 = 0x5555_5555
	private let onlyInBackup: Int64 = 0x6666_6666

	private func makeContext() throws -> ModelContext {
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let config = ModelConfiguration("BackupMergeTests-\(UUID().uuidString)", schema: schema, isStoredInMemoryOnly: true, allowsSave: true)
		let context = ModelContext(try ModelContainer(for: schema, configurations: config))
		context.autosaveEnabled = false
		return context
	}

	@discardableResult
	private func makeNode(_ num: Int64, name: String, lastHeard: Date, in context: ModelContext) -> UserEntity {
		let node = NodeInfoEntity()
		node.num = num
		node.id = num
		node.lastHeard = lastHeard
		node.firstHeard = lastHeard
		context.insert(node)
		let user = UserEntity()
		user.num = num
		user.longName = name
		user.shortName = String(name.prefix(4))
		user.userNode = node
		context.insert(user)
		return user
	}

	/// A radio on LongFast with a default primary channel.
	private func makeRadio(_ num: Int64, in context: ModelContext) {
		var descriptor = FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == num })
		descriptor.fetchLimit = 1
		let node = (try? context.fetch(descriptor).first) ?? NodeInfoEntity()
		let lora = LoRaConfigEntity()
		lora.usePreset = true
		lora.modemPreset = Int32(Config.LoRaConfig.ModemPreset.longFast.rawValue)
		context.insert(lora)
		node.loRaConfig = lora
		let myInfo = MyInfoEntity()
		myInfo.myNodeNum = num
		myInfo.myInfoNode = node
		context.insert(myInfo)
		let primary = ChannelEntity()
		primary.index = 0
		primary.psk = Data([1])
		primary.role = Int32(Channel.Role.primary.rawValue)
		primary.myInfoChannel = myInfo
		context.insert(primary)
	}

	private func message(_ id: Int64, from: UserEntity, to: UserEntity?, at time: Int32, in context: ModelContext) -> MessageEntity {
		let row = MessageEntity()
		row.messageId = id
		row.messageTimestamp = time
		row.fromUser = from
		row.toUser = to
		row.messagePayload = "Message \(id)"
		row.read = true
		context.insert(row)
		return row
	}

	/// The shared store: radio A, a node both radios know, and one channel message heard by A.
	private func makeLive() throws -> ModelContext {
		let live = try makeContext()
		try populateLive(live)
		return live
	}

	private func populateLive(_ live: ModelContext) throws {
		makeNode(radioA, name: "Radio A", lastHeard: Date(timeIntervalSince1970: 2_000_000), in: live)
		let peer = makeNode(shared, name: "Shared peer", lastHeard: Date(timeIntervalSince1970: 2_000_000), in: live)
		makeRadio(radioA, in: live)
		_ = message(1, from: peer, to: nil, at: 1_500_000, in: live)
		try live.save()
		try drainBackfill(live, ownRadio: radioA)
	}

	/// Radio B's backup as an older build wrote it: no multi-radio columns yet.
	private func makeBackup() throws -> ModelContext {
		let backup = try makeContext()
		try populateBackup(backup)
		return backup
	}

	private func populateBackup(_ backup: ModelContext) throws {
		let radio = makeNode(radioB, name: "Radio B", lastHeard: Date(timeIntervalSince1970: 1_000_000), in: backup)
		let peer = makeNode(shared, name: "Shared peer (old name)", lastHeard: Date(timeIntervalSince1970: 900_000), in: backup)
		let stranger = makeNode(onlyInBackup, name: "Only in backup", lastHeard: Date(timeIntervalSince1970: 1_000_000), in: backup)
		stranger.publicKey = Data(repeating: 9, count: 32)
		makeRadio(radioB, in: backup)
		// The same broadcast A heard, a DM to B, and B's reply.
		_ = message(1, from: peer, to: nil, at: 1_500_000, in: backup)
		_ = message(2, from: stranger, to: radio, at: 1_600_000, in: backup)
		_ = message(3, from: radio, to: stranger, at: 1_600_100, in: backup)
		let position = PositionEntity()
		position.latitudeI = 450_000_000
		position.longitudeI = -730_000_000
		position.time = Date(timeIntervalSince1970: 1_000_000)
		position.latest = true
		position.nodePosition = stranger.userNode
		backup.insert(position)
		let telemetry = TelemetryEntity()
		telemetry.metricsType = 0
		telemetry.batteryLevel = 77
		telemetry.time = Date(timeIntervalSince1970: 1_000_000)
		telemetry.nodeTelemetry = stranger.userNode
		backup.insert(telemetry)
		try backup.save()
	}

	private func drainBackfill(_ context: ModelContext, ownRadio: Int64) throws {
		var chunks = 0
		while try MultiRadioBackfill.runChunk(in: context, ownRadio: ownRadio).total > 0 {
			chunks += 1
			guard chunks < 100 else { Issue.record("Backfill did not finish"); break }
		}
	}

	@Test("A backup's rows record its radio, and a row the store has already gains it (D-21)")
	func mergeRecordsTheBackupsRadio() throws {
		let live = try makeLive()
		let backup = try makeBackup()
		try BackupMerge.merge(from: backup, radioNum: radioB, into: live)
		let messages = try live.fetch(FetchDescriptor<MessageEntity>())
		let broadcast = try #require(messages.first { $0.messageId == 1 })
		#expect(ReceivedBy.radios(in: broadcast.receivedBy) == [radioA, radioB])
		let directMessage = try #require(messages.first { $0.messageId == 2 })
		#expect(directMessage.receivedBy == ReceivedBy.token(radioB))
		let position = try #require(try live.fetch(FetchDescriptor<PositionEntity>()).first)
		#expect(position.receivedBy == ReceivedBy.token(radioB))
	}

	@Test("A backup adds its radio, its missing nodes and its own messages; shared rows stay once")
	func mergesMissingRows() throws {
		let live = try makeLive()
		let backup = try makeBackup()

		let result = try BackupMerge.merge(from: backup, radioNum: radioB, into: live)

		#expect(result.radios == 1)
		#expect(result.nodes == 2) // radio B and the node only B knew
		#expect(result.messages == 2) // the DM and the reply; the broadcast was already there
		#expect(result.positions == 1)
		#expect(result.telemetry == 1)

		let messages = try live.fetch(FetchDescriptor<MessageEntity>())
		#expect(messages.count == 3)
		let dm = try #require(messages.first { $0.messageId == 2 })
		#expect(dm.localNodeNum == radioB)
		#expect(dm.toUser?.num == radioB)
		#expect(dm.fromUser?.longName == "Only in backup")
		#expect(dm.messageKey == MessageEntity.key(fromNum: onlyInBackup, messageId: 2))

		// Radio B is now a known radio, with its channel keyed like A's.
		let radios = Set(try live.fetch(FetchDescriptor<MyInfoEntity>()).map(\.myNodeNum))
		#expect(radios == [radioA, radioB])
		let channelKeys = try live.fetch(FetchDescriptor<ChannelEntity>()).compactMap(\.channelKey)
		#expect(channelKeys.count == 2)
		#expect(Set(channelKeys).count == 1)

		// Each radio observes the node both know.
		let observers = try live.fetch(FetchDescriptor<NodeObservationEntity>()).filter { $0.nodeNum == shared }.map(\.radioNum)
		#expect(Set(observers) == [radioA, radioB])
	}

	@Test("What the shared store has wins; times widen and gaps fill")
	func liveWins() throws {
		let live = try makeLive()
		let backup = try makeBackup()

		try BackupMerge.merge(from: backup, radioNum: radioB, into: live)

		let peerNum = shared
		let peer = try #require(try live.fetch(FetchDescriptor<UserEntity>(predicate: #Predicate { $0.num == peerNum })).first)
		#expect(peer.longName == "Shared peer")
		#expect(peer.userNode?.lastHeard == Date(timeIntervalSince1970: 2_000_000))
		#expect(peer.userNode?.firstHeard == Date(timeIntervalSince1970: 900_000))
		let strangerNum = onlyInBackup
		let stranger = try #require(try live.fetch(FetchDescriptor<UserEntity>(predicate: #Predicate { $0.num == strangerNum })).first)
		#expect(stranger.publicKey == Data(repeating: 9, count: 32))
		#expect(stranger.userNode?.latestPositionCache?.latitudeI == 450_000_000)
	}

	@Test("A newer battery reading from the backup replaces the store's, an older one doesn't (T462)")
	func newerBatteryWins() throws {
		let peerNum = shared
		let peer = FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == peerNum })
		let earlier = Date(timeIntervalSince1970: 1_000_000)
		let later = Date(timeIntervalSince1970: 1_100_000)
		for (liveTime, backupTime) in [(earlier, later), (later, earlier)] {
			let live = try makeLive()
			let backup = try makeBackup()
			let liveNode = try #require(try live.fetch(peer).first)
			liveNode.batteryLevel = 40
			liveNode.batteryLevelTime = liveTime
			try live.save()
			let backupNode = try #require(try backup.fetch(peer).first)
			backupNode.batteryLevel = 90
			backupNode.batteryLevelTime = backupTime
			try backup.save()

			try BackupMerge.merge(from: backup, radioNum: radioB, into: live)

			let merged = try #require(try live.fetch(peer).first)
			let expectedLevel: Int32 = backupTime > liveTime ? 90 : 40
			let expectedTime = max(liveTime, backupTime)
			#expect(merged.batteryLevel == expectedLevel)
			#expect(merged.batteryLevelTime == expectedTime)
		}
	}

	@Test("Merging twice adds nothing the second time")
	func idempotent() throws {
		let live = try makeLive()
		try BackupMerge.merge(from: try makeBackup(), radioNum: radioB, into: live)

		let again = try BackupMerge.merge(from: try makeBackup(), radioNum: radioB, into: live)

		#expect(again.total == 0)
		#expect(try live.fetchCount(FetchDescriptor<MessageEntity>()) == 3)
		#expect(try live.fetchCount(FetchDescriptor<PositionEntity>()) == 1)
	}

	private func radioNode(_ num: Int64, in context: ModelContext) throws -> NodeInfoEntity {
		try #require(try context.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == num })).first)
	}

	@Test("Each of a backup's radios keeps its LoRa settings when the store has none for it (T462)")
	func mergeKeepsEachRadiosLoRaSettings() throws {
		let radioC: Int64 = 0x0C0C_0C0C
		let longFast = Int32(Config.LoRaConfig.ModemPreset.longFast.rawValue)
		let mediumSlow = Int32(Config.LoRaConfig.ModemPreset.mediumSlow.rawValue)
		let live = try makeLive()
		// An old store holding two radios, filed as B's backup.
		let backup = try makeBackup()
		makeNode(radioC, name: "Radio C", lastHeard: Date(timeIntervalSince1970: 1_000_000), in: backup)
		makeRadio(radioC, in: backup)
		let backupRadioC = try radioNode(radioC, in: backup)
		backupRadioC.loRaConfig?.modemPreset = mediumSlow
		try backup.save()

		try BackupMerge.merge(from: backup, radioNum: radioB, into: live)

		#expect(try radioNode(radioB, in: live).loRaConfig?.modemPreset == longFast)
		#expect(try radioNode(radioC, in: live).loRaConfig?.modemPreset == mediumSlow)
		#expect(try live.fetchCount(FetchDescriptor<LoRaConfigEntity>()) == 3)
		// So their channel keys and meshes are known before they connect again.
		let networks = MultiRadioBackfill.savedNetworks(container: live.container)
		#expect(networks[radioB] != nil)
		#expect(networks[radioC] != nil)
		let computed = MultiRadioBackfill.computedChannelKeys(for: radioC, container: live.container)
		#expect(!computed.isEmpty)
		#expect(computed == MultiRadioBackfill.storedChannelKeys(for: radioC, container: live.container))
	}

	@Test("LoRa settings the store has for the backup's radio stay (T462)")
	func storesLoRaSettingsStay() throws {
		let longTurbo = Int32(Config.LoRaConfig.ModemPreset.longTurbo.rawValue)
		let live = try makeLive()
		// The store knows radio B as a node, with LoRa settings, but not as one of the user's radios.
		makeNode(radioB, name: "Radio B", lastHeard: Date(timeIntervalSince1970: 2_000_000), in: live)
		let lora = LoRaConfigEntity()
		lora.modemPreset = longTurbo
		live.insert(lora)
		let liveRadioB = try radioNode(radioB, in: live)
		liveRadioB.loRaConfig = lora
		try live.save()

		try BackupMerge.merge(from: try makeBackup(), radioNum: radioB, into: live)

		#expect(try radioNode(radioB, in: live).loRaConfig?.modemPreset == longTurbo)
		#expect(try live.fetchCount(FetchDescriptor<LoRaConfigEntity>()) == 2)
		#expect(Set(try live.fetch(FetchDescriptor<MyInfoEntity>()).map(\.myNodeNum)) == [radioA, radioB])
	}
}

// MARK: - Through the backup manager and the ingest actor

extension BackupMergeTests {

	/// A backup folder the way `createBackup` writes one, holding radio B's store.
	private struct BackupFolder {
		let base: URL
		let entry: BackupEntry
	}

	private func makeBackupFolder(radioNum: Int64, populate: (ModelContext) throws -> Void) throws -> BackupFolder {
		let base = FileManager.default.temporaryDirectory.appendingPathComponent("BackupMergeTests-\(UUID().uuidString)", isDirectory: true)
		let dirName = BackupKey.forNode(radioNum)
		let dir = base.appendingPathComponent(dirName, isDirectory: true)
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		let storeURL = dir.appendingPathComponent("Meshtastic.store")
		try {
			let schema = Schema(versionedSchema: MeshtasticSchema.current)
			let container = try ModelContainer(for: schema, configurations: ModelConfiguration(url: storeURL, allowsSave: true))
			let context = ModelContext(container)
			context.autosaveEnabled = false
			try populate(context)
		}()
		try settle(storeURL)
		let checksum = SHA256.hash(data: try Data(contentsOf: storeURL)).map { String(format: "%02x", $0) }.joined()
		let entry = BackupEntry(nodeNum: radioNum, deviceId: nil, nodeName: "Radio", createdAt: .now, fileSize: 0, checksum: checksum, backupPath: dirName)
		var index = BackupIndex()
		index.entries[entry.key] = entry
		try JSONEncoder().encode(index).write(to: base.appendingPathComponent("backup-index.json"))
		return BackupFolder(base: base, entry: entry)
	}

	/// Writes everything into the store file and leaves it with no journal, so nothing changes it
	/// after it's hashed. The container just released may still be checkpointing its WAL, which
	/// made the merge's checksum check fail now and then.
	private func settle(_ storeURL: URL) throws {
		var database: OpaquePointer?
		guard sqlite3_open_v2(storeURL.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
			sqlite3_close(database)
			throw CocoaError(.fileReadUnknown)
		}
		defer { sqlite3_close(database) }
		sqlite3_busy_timeout(database, 5_000)
		for sql in ["PRAGMA wal_checkpoint(TRUNCATE);", "PRAGMA journal_mode=DELETE;"] {
			guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
				throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database))])
			}
		}
	}

	private func makeLiveContainer() throws -> ModelContainer {
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let config = ModelConfiguration("BackupMergeTests-live-\(UUID().uuidString)", schema: schema, isStoredInMemoryOnly: true, allowsSave: true)
		let container = try ModelContainer(for: schema, configurations: config)
		let context = ModelContext(container)
		context.autosaveEnabled = false
		try populateLive(context)
		return container
	}

	@Test("A pending backup is merged once, and recorded in the index")
	@MainActor
	func managerMergesOnce() async throws {
		let folder = try makeBackupFolder(radioNum: radioB) { try populateBackup($0) }
		defer { try? FileManager.default.removeItem(at: folder.base) }
		let liveContainer = try makeLiveContainer()
		let packets = MeshPackets(modelContainer: liveContainer)
		let manager = NodeBackupManager(baseURL: folder.base)
		#expect(manager.unmergedBackups.count == 1)

		let merged = await manager.mergePendingBackups(using: packets, ownRadio: radioA)

		#expect(merged == 1)
		#expect(manager.unmergedBackups.isEmpty)
		let context = ModelContext(liveContainer)
		#expect(try context.fetchCount(FetchDescriptor<MessageEntity>()) == 3)
		#expect(Set(try context.fetch(FetchDescriptor<MyInfoEntity>()).map(\.myNodeNum)) == [radioA, radioB])
		// The backup file is untouched and still listed.
		#expect(manager.listBackups().count == 1)
		// Survives a relaunch: a new manager reads the recorded merge from the index.
		#expect(NodeBackupManager(baseURL: folder.base).unmergedBackups.isEmpty)
		#expect(await manager.mergePendingBackups(using: packets, ownRadio: radioA) == 0)
	}

	@Test("No backup is merged into a stand-in for the store or counted as tried; the next launch on the store merges it (T463)")
	@MainActor
	func managerRefusesAStandIn() async throws {
		let folder = try makeBackupFolder(radioNum: radioB) { try populateBackup($0) }
		defer { try? FileManager.default.removeItem(at: folder.base) }
		let standIn = try makeLiveContainer()
		PersistenceController.markAsStandIn(standIn)

		#expect(await NodeBackupManager(baseURL: folder.base).mergePendingBackups(using: MeshPackets(modelContainer: standIn), ownRadio: radioA) == 0)

		let entry = try #require(NodeBackupManager(baseURL: folder.base).unmergedBackups.first)
		#expect(entry.mergeAttempts == nil)
		#expect(try ModelContext(standIn).fetchCount(FetchDescriptor<MessageEntity>()) == 1)
		let liveContainer = try makeLiveContainer()
		#expect(await NodeBackupManager(baseURL: folder.base).mergePendingBackups(using: MeshPackets(modelContainer: liveContainer), ownRadio: radioA) == 1)
	}

	@Test("A backup of a radio the store already holds is not merged, only marked")
	@MainActor
	func managerSkipsKnownRadio() async throws {
		// A's own backup, holding a message the store deleted since.
		let folder = try makeBackupFolder(radioNum: radioA) { context in
			let radio = makeNode(radioA, name: "Radio A", lastHeard: Date(timeIntervalSince1970: 1_000_000), in: context)
			makeRadio(radioA, in: context)
			_ = message(99, from: radio, to: nil, at: 1_000_000, in: context)
			try context.save()
		}
		defer { try? FileManager.default.removeItem(at: folder.base) }
		let liveContainer = try makeLiveContainer()
		let manager = NodeBackupManager(baseURL: folder.base)

		let merged = await manager.mergePendingBackups(using: MeshPackets(modelContainer: liveContainer), ownRadio: radioA)

		#expect(merged == 0)
		#expect(manager.unmergedBackups.isEmpty)
		#expect(try ModelContext(liveContainer).fetchCount(FetchDescriptor<MessageEntity>()) == 1)
	}

	@Test("A stray radio row from an old store doesn't stop that radio's backup from merging")
	@MainActor
	func strayRadioRowDoesNotBlockMerge() async throws {
		let folder = try makeBackupFolder(radioNum: radioB) { try populateBackup($0) }
		defer { try? FileManager.default.removeItem(at: folder.base) }
		let liveContainer = try makeLiveContainer()
		let live = ModelContext(liveContainer)
		let stray = MyInfoEntity()
		stray.myNodeNum = radioB
		live.insert(stray)
		try live.save()
		let manager = NodeBackupManager(baseURL: folder.base)

		let merged = await manager.mergePendingBackups(using: MeshPackets(modelContainer: liveContainer), ownRadio: radioA)

		#expect(merged == 1)
		#expect(try ModelContext(liveContainer).fetchCount(FetchDescriptor<MessageEntity>()) == 3)
	}

	@Test("A backup this build takes is a copy of the shared store, so it isn't pending")
	@MainActor
	func newBackupIsNotPending() async throws {
		let base = FileManager.default.temporaryDirectory.appendingPathComponent("BackupMergeTests-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: base) }
		let activeDir = base.appendingPathComponent("Active", isDirectory: true)
		try FileManager.default.createDirectory(at: activeDir, withIntermediateDirectories: true)
		let activeStore = activeDir.appendingPathComponent("Meshtastic.store")
		// A real SQLite file: a backup is a `VACUUM INTO` snapshot of the store now (main).
		var database: OpaquePointer?
		#expect(sqlite3_open(activeStore.path, &database) == SQLITE_OK)
		#expect(sqlite3_exec(database, "CREATE TABLE fake(value TEXT); INSERT INTO fake VALUES('store');", nil, nil, nil) == SQLITE_OK)
		sqlite3_close(database)
		let manager = NodeBackupManager(baseURL: base.appendingPathComponent("Backups", isDirectory: true), activeStoreURL: activeStore)

		_ = await manager.createBackup(forNode: radioA, deviceId: nil, nodeName: "Radio A")

		#expect(manager.listBackups().count == 1)
		#expect(manager.unmergedBackups.isEmpty)
	}

	@Test("A backup of another store, the one the app group move left, is merged at launch as its radio's (T462)")
	@MainActor
	func backupOfAnotherStoreIsMerged() async throws {
		let base = FileManager.default.temporaryDirectory.appendingPathComponent("BackupMergeTests-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: base) }
		// Radio B's store, left in Application Support.
		let oldStore = base.appendingPathComponent("AppSupport", isDirectory: true).appendingPathComponent("Meshtastic.store")
		try FileManager.default.createDirectory(at: oldStore.deletingLastPathComponent(), withIntermediateDirectories: true)
		try {
			let schema = Schema(versionedSchema: MeshtasticSchema.current)
			let container = try ModelContainer(for: schema, configurations: ModelConfiguration(url: oldStore, allowsSave: true))
			let context = ModelContext(container)
			context.autosaveEnabled = false
			try populateBackup(context)
		}()
		try settle(oldStore)
		let liveContainer = try makeLiveContainer()
		let manager = NodeBackupManager(
			baseURL: base.appendingPathComponent("Backups", isDirectory: true),
			activeStoreURL: base.appendingPathComponent("Group", isDirectory: true).appendingPathComponent("Meshtastic.store")
		)

		guard case .success = await manager.createBackup(forNode: radioB, deviceId: nil, nodeName: "Radio B", from: oldStore) else {
			Issue.record("The old store wasn't filed as a backup")
			return
		}
		#expect(manager.unmergedBackups.map(\.nodeNum) == [radioB])

		let merged = await manager.mergePendingBackups(using: MeshPackets(modelContainer: liveContainer), ownRadio: radioA)

		#expect(merged == 1)
		#expect(manager.unmergedBackups.isEmpty)
		let context = ModelContext(liveContainer)
		#expect(Set(try context.fetch(FetchDescriptor<MyInfoEntity>()).map(\.myNodeNum)) == [radioA, radioB])
		let directMessage = try #require(try context.fetch(FetchDescriptor<MessageEntity>()).first { $0.messageId == 2 })
		#expect(directMessage.localNodeNum == radioB)
		#expect(directMessage.receivedBy == ReceivedBy.token(radioB))
	}

	@Test("A backup whose checksum doesn't match is left alone and stays pending")
	@MainActor
	func managerSkipsBadChecksum() async throws {
		let folder = try makeBackupFolder(radioNum: radioB) { try populateBackup($0) }
		defer { try? FileManager.default.removeItem(at: folder.base) }
		var index = BackupIndex()
		var entry = folder.entry
		entry.checksum = String(repeating: "0", count: 64)
		index.entries[entry.key] = entry
		try JSONEncoder().encode(index).write(to: folder.base.appendingPathComponent("backup-index.json"))
		let liveContainer = try makeLiveContainer()
		let manager = NodeBackupManager(baseURL: folder.base)

		let merged = await manager.mergePendingBackups(using: MeshPackets(modelContainer: liveContainer), ownRadio: radioA)

		#expect(merged == 0)
		#expect(manager.unmergedBackups.count == 1)
		#expect(manager.listBackups().count == 1) // not deleted, unlike a failed restore
		#expect(try ModelContext(liveContainer).fetchCount(FetchDescriptor<MessageEntity>()) == 1)
	}

	@Test("A merged backup is marked, with its one attempt counted")
	@MainActor
	func attemptCountedPerBackup() async throws {
		let folder = try makeBackupFolder(radioNum: radioB) { try populateBackup($0) }
		defer { try? FileManager.default.removeItem(at: folder.base) }
		let liveContainer = try makeLiveContainer()
		let manager = NodeBackupManager(baseURL: folder.base)

		#expect(await manager.mergePendingBackups(using: MeshPackets(modelContainer: liveContainer), ownRadio: radioA) == 1)

		let entry = try #require(NodeBackupManager(baseURL: folder.base).listBackups().first)
		#expect(entry.mergeAttempts == 1)
		#expect(entry.isMerged)
	}

	@Test("A backup that never merges is tried on a few launches, then left for a restore")
	@MainActor
	func managerGivesUpAfterAttempts() async throws {
		let folder = try makeBackupFolder(radioNum: radioB) { try populateBackup($0) }
		defer { try? FileManager.default.removeItem(at: folder.base) }
		var index = BackupIndex()
		var entry = folder.entry
		entry.checksum = String(repeating: "0", count: 64)
		index.entries[entry.key] = entry
		try JSONEncoder().encode(index).write(to: folder.base.appendingPathComponent("backup-index.json"))
		let liveContainer = try makeLiveContainer()

		for launch in 1...NodeBackupManager.maxMergeAttempts {
			// A new manager each time, as a relaunch reads the index from disk.
			let manager = NodeBackupManager(baseURL: folder.base)
			_ = await manager.mergePendingBackups(using: MeshPackets(modelContainer: liveContainer), ownRadio: radioA)
			#expect(NodeBackupManager(baseURL: folder.base).unmergedBackups.first?.mergeAttempts == launch)
		}
		let manager = NodeBackupManager(baseURL: folder.base)
		_ = await manager.mergePendingBackups(using: MeshPackets(modelContainer: liveContainer), ownRadio: radioA)
		#expect(manager.unmergedBackups.first?.mergeAttempts == NodeBackupManager.maxMergeAttempts, "not tried again")
		#expect(manager.listBackups().count == 1, "the backup stays")
	}
}
