//
//  NodeBackupManager+Import.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2025.
//

import SwiftData

extension NodeBackupManager {

	// MARK: - Import Helpers

	/// Runs `work` on `context` with autosave off, then turns autosave back as it was. When `work`
	/// throws, what it left unsaved is rolled back first, before anything else can touch the
	/// context: autosave would otherwise store part of a backup the user was told wasn't restored,
	/// or, after a failed save, try that save again with every later save of the context.
	nonisolated static func importWithoutAutosave(into context: ModelContext, _ work: () throws -> Void) throws {
		let hadAutosave = context.autosaveEnabled
		context.autosaveEnabled = false
		defer { context.autosaveEnabled = hadAutosave }
		do {
			try work()
		} catch {
			context.rollback()
			throw error
		}
	}

	/// With `existing`, nodes the live store already has are kept as they are and returned in the
	/// map, so the rows imported after them link to the live node.
	nonisolated static func importNodes(from backupContext: ModelContext, into liveContext: ModelContext, existing: StoreMergeIndex? = nil) throws -> [Int64: NodeInfoEntity] {
		let backupNodes = try backupContext.fetch(FetchDescriptor<NodeInfoEntity>())
		var nodesByNum: [Int64: NodeInfoEntity] = existing?.nodesByNum ?? [:]
		for src in backupNodes {
			if let live = existing?.nodesByNum[src.num] {
				// Kept as it is, except for a newer battery reading from the backup.
				if let level = src.batteryLevel, let time = src.batteryLevelTime {
					live.updateBatteryLevel(level, at: time)
				}
				continue
			}
			let dst = copied(src)
			liveContext.insert(dst)
			nodesByNum[dst.num] = dst
		}
		return nodesByNum
	}

	nonisolated static func importUsers(from backupContext: ModelContext, into liveContext: ModelContext, nodesByNum: [Int64: NodeInfoEntity], existing: StoreMergeIndex? = nil) throws -> [Int64: UserEntity] {
		let backupUsers = try backupContext.fetch(FetchDescriptor<UserEntity>())
		var usersByNum: [Int64: UserEntity] = existing?.usersByNum ?? [:]
		for src in backupUsers {
			if existing?.usersByNum[src.num] != nil { continue }
			// Each `dst` is a freshly-created entity that we insert into the live context — this copy never
			// overwrites the public key of an already-populated *live* record, so the inbound-mesh
			// first-wins key protection (UpdateSwiftData / MeshPackets) doesn't apply here. This is a
			// user-initiated restore of the user's own trusted backup, carrying `keyMatch`/`newPublicKey`
			// forward verbatim.
			let dst = copied(src)
			if let srcNode = src.userNode, let liveNode = nodesByNum[srcNode.num] {
				dst.userNode = liveNode
			}
			liveContext.insert(dst)
			usersByNum[dst.num] = dst
		}
		return usersByNum
	}

	/// With `existing`, a radio the live store already has keeps its own record and channels.
	nonisolated static func importMyInfo(from backupContext: ModelContext, into liveContext: ModelContext, nodesByNum: [Int64: NodeInfoEntity], existing: StoreMergeIndex? = nil) throws -> [Int64: MyInfoEntity] {
		let backupMyInfos = try backupContext.fetch(FetchDescriptor<MyInfoEntity>())
		var myInfosByNodeNum: [Int64: MyInfoEntity] = [:]
		for src in backupMyInfos {
			if existing?.myInfoNodeNums.contains(src.myNodeNum) == true { continue }
			let dst = copied(src)
			if let srcNode = src.myInfoNode, let liveNode = nodesByNum[srcNode.num] {
				dst.myInfoNode = liveNode
				myInfosByNodeNum[srcNode.num] = dst
			}
			liveContext.insert(dst)
		}
		return myInfosByNodeNum
	}

	nonisolated static func importChannels(from backupContext: ModelContext, into liveContext: ModelContext, myInfosByNodeNum: [Int64: MyInfoEntity], existing: StoreMergeIndex? = nil) throws {
		let backupChannels = try backupContext.fetch(FetchDescriptor<ChannelEntity>())
		for src in backupChannels {
			// Merging, a channel comes only with a radio record imported above.
			if existing != nil {
				guard let srcNum = src.myInfoChannel?.myInfoNode?.num, myInfosByNodeNum[srcNum] != nil else { continue }
			}
			let dst = copied(src)
			if let srcMyInfo = src.myInfoChannel,
			   let srcNode = srcMyInfo.myInfoNode,
			   let liveMyInfo = myInfosByNodeNum[srcNode.num] {
				dst.myInfoChannel = liveMyInfo
			}
			liveContext.insert(dst)
		}
	}

	nonisolated static func importMetadata(from backupContext: ModelContext, into liveContext: ModelContext, nodesByNum: [Int64: NodeInfoEntity], existing: StoreMergeIndex? = nil) throws {
		let backupMetadata = try backupContext.fetch(FetchDescriptor<DeviceMetadataEntity>())
		for src in backupMetadata {
			if let num = src.metadataNode?.num, existing?.metadataNodeNums.contains(num) == true { continue }
			let dst = copied(src)
			if let srcNode = src.metadataNode, let liveNode = nodesByNum[srcNode.num] {
				dst.metadataNode = liveNode
			}
			liveContext.insert(dst)
		}
	}

	nonisolated static func importPositions(from backupContext: ModelContext, into liveContext: ModelContext, nodesByNum: [Int64: NodeInfoEntity], existing: StoreMergeIndex? = nil) throws {
		let backupPositions = try backupContext.fetch(FetchDescriptor<PositionEntity>())
		for src in backupPositions {
			let srcNum = src.nodePosition?.num ?? 0
			if let existing, existing.positionKeys.contains(.init(num: srcNum, kind: 0, time: src.time)) { continue }
			let dst = copied(src)
			// A node the live store already has keeps its own latest position.
			if existing?.nodesByNum[srcNum] != nil { dst.latest = false }
			if let srcNode = src.nodePosition, let liveNode = nodesByNum[srcNode.num] {
				dst.nodePosition = liveNode
				if dst.latest { liveNode.latestPositionCache = dst }
			}
			liveContext.insert(dst)
		}
	}

	nonisolated static func importTelemetry(from backupContext: ModelContext, into liveContext: ModelContext, nodesByNum: [Int64: NodeInfoEntity], existing: StoreMergeIndex? = nil) throws {
		let backupTelemetry = try backupContext.fetch(FetchDescriptor<TelemetryEntity>())
		for src in backupTelemetry {
			// Backups made before `nodeNum` existed only link the row to its node, so fall back
			// to that. Rows whose node is not in the backup were never shown, so they stay out.
			guard let nodeNum = src.ownerNodeNum, nodesByNum[nodeNum] != nil else { continue }
			if let existing, existing.telemetryKeys.contains(.init(num: nodeNum, kind: src.metricsType, time: src.time)) { continue }
			let dst = copied(src)
			dst.nodeNum = nodeNum
			liveContext.insert(dst)
		}
	}

	/// With `existing`, a message the live store has already, or one copied before it, is skipped.
	/// A message is its sender and packet id (`listID`, what the unique `messageKey` holds): a
	/// packet id alone isn't unique, so another sender's message with the same id is kept (T462).
	nonisolated static func importMessages(from backupContext: ModelContext, into liveContext: ModelContext, usersByNum: [Int64: UserEntity], existing: StoreMergeIndex? = nil) throws {
		let backupMessages = try backupContext.fetch(FetchDescriptor<MessageEntity>())
		var knownKeys = existing?.messageKeys ?? []
		for src in backupMessages {
			// A second row with a live row's `messageKey` would overwrite it on save.
			if existing != nil, !knownKeys.insert(src.listID).inserted { continue }
			let dst = copied(src)
			if let fromNum = src.fromUser?.num, let liveUser = usersByNum[fromNum] {
				dst.fromUser = liveUser
			}
			if let toNum = src.toUser?.num, let liveUser = usersByNum[toNum] {
				dst.toUser = liveUser
			}
			liveContext.insert(dst)
		}
	}

	nonisolated static func importWaypoints(from backupContext: ModelContext, into liveContext: ModelContext, existing: StoreMergeIndex? = nil) throws {
		let backupWaypoints = try backupContext.fetch(FetchDescriptor<WaypointEntity>())
		for src in backupWaypoints {
			if existing?.waypointIds.contains(src.id) == true { continue }
			let dst = copied(src)
			liveContext.insert(dst)
		}
	}

	nonisolated static func importTraceRoutes(from backupContext: ModelContext, into liveContext: ModelContext, nodesByNum: [Int64: NodeInfoEntity], existing: StoreMergeIndex? = nil) throws {
		let backupTraceRoutes = try backupContext.fetch(FetchDescriptor<TraceRouteEntity>())
		for src in backupTraceRoutes {
			if existing?.traceRouteIds.contains(src.id) == true { continue }
			let dst = copied(src)
			if let srcNode = src.node, let liveNode = nodesByNum[srcNode.num] {
				dst.node = liveNode
			}
			liveContext.insert(dst)
			insertCopiedChildren(of: src, onto: dst, in: liveContext)
		}
	}

	nonisolated static func importPaxCounters(from backupContext: ModelContext, into liveContext: ModelContext, nodesByNum: [Int64: NodeInfoEntity], existing: StoreMergeIndex? = nil) throws {
		let backupPax = try backupContext.fetch(FetchDescriptor<PaxCounterEntity>())
		for src in backupPax {
			if let existing, existing.paxKeys.contains(.init(num: src.paxNode?.num ?? 0, kind: 0, time: src.time)) { continue }
			let dst = copied(src)
			if let srcNode = src.paxNode, let liveNode = nodesByNum[srcNode.num] {
				dst.paxNode = liveNode
			}
			liveContext.insert(dst)
		}
	}

	// MARK: - Multi-radio (feature 022)

	/// Every observation in the backup; with `skippingExisting`, only keys the live store lacks
	/// (a merge into a store that has its own, `LegacyStoreRecovery`).
	nonisolated static func importNodeObservations(from backupContext: ModelContext, into liveContext: ModelContext, skippingExisting: Bool = false) throws {
		let existing = skippingExisting ? Set(try liveContext.fetch(FetchDescriptor<NodeObservationEntity>()).map(\.key)) : []
		for src in try backupContext.fetch(FetchDescriptor<NodeObservationEntity>()) where !existing.contains(src.key) {
			let dst = copied(src)
			liveContext.insert(dst)
		}
	}

	/// Every reception in the backup; with `skippingExisting`, only keys the live store lacks.
	nonisolated static func importPacketReceptions(from backupContext: ModelContext, into liveContext: ModelContext, skippingExisting: Bool = false) throws {
		let existing = skippingExisting ? Set(try liveContext.fetch(FetchDescriptor<PacketReceptionEntity>()).map(\.key)) : []
		for src in try backupContext.fetch(FetchDescriptor<PacketReceptionEntity>()) where !existing.contains(src.key) {
			let dst = copied(src)
			liveContext.insert(dst)
		}
	}
}
