//
//  MeshPackets+ShownRadio.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation
import MeshtasticProtobufs
import os
import OSLog
import SwiftData

// MARK: - One radio at a time (D-21)

extension MeshPackets {

	private static let rowsShowRadio = OSAllocatedUnfairLock<Int64?>(initialState: nil)

	/// The radio whose view `showRadio` last wrote onto the node rows, nil for none or every
	/// radio's, in this process. Kept off the actor, which is recycled between a radio being shown
	/// and every radio's data showing again (T462).
	static var nodeRowsShowRadio: Int64? {
		get { rowsShowRadio.withLock { $0 } }
		set { rowsShowRadio.withLock { $0 = newValue } }
	}

	/// The radio to show for `present` (the connected radios, and the ones coming back after a
	/// drop) and `preferred` (`ShownRadio.radio`). Nil while the store holds one radio: its rows
	/// are that radio's, and nothing filters them, as on `main` (review V56-1). A radio not stored
	/// yet (before its MyInfo) keeps what's shown now.
	///
	/// The store's radios are the user's radios (`UserRadios`, with the store's own radio `owner`,
	/// `BackfillOwner` when nil), and the present and preferred ones with a row, which count before
	/// their first connect since the update has finished. A store upgraded from `main` that a new
	/// radio connects to holds two, so the new radio's data shows alone, as after a switch on
	/// `main`. A stray radio row from an older version doesn't count, so a single-radio user sees
	/// `main`'s data (T462).
	func radioToShow(present: [Int64], preferred: Int64, owner: Int64? = nil) -> Int64? {
		let rows = localRadioNums()
		let stored = ((try? UserRadios.nodeNums(in: modelContext, owner: owner)) ?? []).union(([preferred] + present).filter { rows.contains($0) })
		guard stored.count > 1 else { return nil }
		let radio = ShownRadio.radio(connected: present.filter { stored.contains($0) }, preferred: preferred)
		if let radio, !stored.contains(radio) { return ShownRadio.nodeNum }
		return radio
	}

	/// Before `radio` is shown, while rows from before the `receivedBy` field remain: they belong
	/// to the store's own radio, so they're tagged with it first, or they'd show for `radio` too
	/// (review V56-2). The owner is the one the backfill recorded (`recordedOwner`), or the only
	/// other one of the user's radios (`UserRadios`; a stray radio row from an older version never
	/// is, T462). `recordedOwner` can be `radio` when none was recorded, as `BackfillOwner` then
	/// answers the preferred radio. Nothing when the owner is unknown. Every writer tags its rows,
	/// so once none is left this isn't looked at again (review V57-3).
	func tagRowsBeforeShowing(_ radio: Int64, recordedOwner: Int64) async {
		guard !invalidated, !receivedByTagged else { return }
		guard hasPendingReceivedBy() else {
			receivedByTagged = true
			return
		}
		let others = ((try? UserRadios.nodeNums(in: modelContext, owner: recordedOwner)) ?? []).subtracting([radio])
		let owner: Int64
		if recordedOwner != 0, recordedOwner != radio, localRadioNums().contains(recordedOwner) {
			owner = recordedOwner
		} else if others.count == 1, let only = others.first {
			owner = only
		} else {
			return
		}
		// Only this pass: the rest of the backfill runs as a radio joins, before its first packet
		// (`backfillBeforeAnotherRadioJoins`, T220).
		var filled = 0
		while !invalidated {
			do {
				savePendingChanges(caller: "tagRowsBeforeShowing")
				let chunk = try MultiRadioBackfill.backfillReceivedBy(in: modelContext, ownRadio: owner, limit: 2000)
				guard chunk > 0 else { break }
				try modelContext.save()
				filled += chunk
			} catch {
				modelContext.rollback()
				Logger.data.error("💥 [MultiRadio] Tagging before showing a radio failed: \(error.localizedDescription, privacy: .public)")
				return
			}
			await Task.yield()
		}
		receivedByTagged = !hasPendingReceivedBy()
		Logger.data.info("🧭 [MultiRadio] Tagged \(filled) rows with \(owner.toHex(), privacy: .public) before showing \(radio.toHex(), privacy: .public)")
	}

	/// Rewrites every node's per-radio fields for `radio` (`ShownRadio`), after it changed: a
	/// switch, a second radio connecting, one of several disconnecting. With a radio, a node shows
	/// that radio's observation, and a node it hasn't observed is reset as a node new to it would
	/// be on `main` (it isn't listed, `resetPerRadioFields`). With every radio (nil), a node shows the aggregate of all
	/// observations (`applyAggregate`). The user's own radios and nodes no radio has observed (rows
	/// from before feature 022 that the backfill hasn't reached) are left as they are.
	///
	/// Each node's latest position becomes the newest one the radio received, so the map and the
	/// distance filter, which read the `latest` flag, show that radio's. A store with one of the
	/// user's radios is left alone, also with a stray radio row from an older version (T462): its
	/// rows are that radio's already, as on `main`. The radio shown, or with every radio the
	/// preferred one, counts before its first connect since the update has finished, as in
	/// `radioToShow`.
	///
	/// Except back from a radio's view (`previous`, the radio the rows show now): then the rows get
	/// their observations back even with one of the user's radios left, as the radio shown reset
	/// the nodes it hadn't observed (a radio whose first connect failed, shown until the store's
	/// radio connects; or the shown radio removed). A single-radio store never shows a radio, so
	/// it's left alone, as on `main` (T462).
	func showRadio(_ radio: Int64?, replacing previous: Int64? = MeshPackets.nodeRowsShowRadio) {
		guard !invalidated else { return }
		savePendingChanges(caller: "showRadio")
		do {
			let restoresRows = radio == nil && previous != nil
			guard restoresRows || UserRadios.areSeveral(in: modelContext, counting: radio ?? PreferredRadio.nodeNum) else { return }
			let observations = try modelContext.fetch(FetchDescriptor<NodeObservationEntity>())
			let flagged = Dictionary(grouping: try modelContext.fetch(FetchDescriptor<PositionEntity>(predicate: #Predicate { $0.latest == true }))) {
				$0.nodePosition?.num ?? 0
			}
			let byNode = Dictionary(grouping: observations, by: \.nodeNum)
			let ownRadios = localRadioNums()
			_ = lookupRadios(first: radio)
			let voting = cachedConnectedRadios
			let nodeNums = Array(byNode.keys.filter { !ownRadios.contains($0) })
			var rewritten = 0
			for start in stride(from: 0, to: nodeNums.count, by: 500) {
				let chunk = Array(nodeNums[start..<min(start + 500, nodeNums.count)])
				let nodes = try modelContext.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { chunk.contains($0.num) }))
				for node in nodes {
					guard let all = byNode[node.num] else { continue }
					NodeObservationEntity.show(all, on: node, radio: radio, voting: voting, firstRadio: PreferredRadio.nodeNum)
					try flagLatestPosition(of: node, radio: radio, flagged: flagged[node.num] ?? [], observedBy: all.map(\.radioNum))
					rewritten += 1
				}
			}
			try modelContext.save()
			Self.nodeRowsShowRadio = radio
			noteMessageChange()
			Logger.data.info("🗄️ [MultiRadio] Showing \(radio.map { $0.toHex() } ?? "every radio", privacy: .public): \(rewritten) nodes rewritten")
		} catch {
			modelContext.rollback()
			Logger.data.error("💥 [MultiRadio] Showing a radio failed: \(error.localizedDescription, privacy: .public)")
		}
	}

	/// Flags the newest position of `node` that `radio` received (any radio's, with nil) as its
	/// latest, in place of `flagged`, the rows flagged now.
	///
	/// No fetch where nothing can be wrong (review V56-6, V57-2): a node the radio hasn't observed
	/// isn't listed for it, so its flag is left for the radios that have; and with every radio, a
	/// node one radio observes has had its flag set only for that radio or by the ingest.
	private func flagLatestPosition(of node: NodeInfoEntity, radio: Int64?, flagged: [PositionEntity], observedBy: [Int64]) throws {
		if let radio, !observedBy.contains(radio) { return }
		if radio == nil, observedBy.count == 1, flagged.count == 1 { return }
		let nodeNum = node.num
		var descriptor = FetchDescriptor<PositionEntity>(
			predicate: ShownRows.positions(#Predicate<PositionEntity> { $0.nodePosition?.num == nodeNum }, radio: radio),
			sortBy: [SortDescriptor(\PositionEntity.time, order: .reverse)]
		)
		descriptor.fetchLimit = 1
		let newest = try modelContext.fetch(descriptor).first
		for row in flagged where row !== newest && row.latest {
			row.latest = false
		}
		if let newest, !newest.latest { newest.latest = true }
		if node.latestPositionCache !== newest { node.latestPositionCache = newest }
	}

	/// Each of `nodeNums`' values across every radio's observation: the latest last heard, and
	/// whether any radio keeps it (favorite or ignored). With a radio shown, a node row holds that
	/// radio's values only, and pruning and the node cap mustn't delete a node another radio keeps
	/// or heard recently (D-21).
	func valuesAcrossRadios(of nodeNums: [Int64]) -> [Int64: (lastHeard: Date?, kept: Bool)] {
		guard !nodeNums.isEmpty else { return [:] }
		let descriptor = FetchDescriptor<NodeObservationEntity>(predicate: #Predicate { nodeNums.contains($0.nodeNum) })
		let observations = (try? modelContext.fetch(descriptor)) ?? []
		var result: [Int64: (lastHeard: Date?, kept: Bool)] = [:]
		for observation in observations {
			let current = result[observation.nodeNum] ?? (lastHeard: nil, kept: false)
			let lastHeard = [current.lastHeard, observation.lastHeard].compactMap { $0 }.max()
			result[observation.nodeNum] = (lastHeard, current.kept || observation.favorite || observation.ignored)
		}
		return result
	}

	/// Records `radioNum` on the rows `packet` stored (`receivedBy`), after its handlers ran, or
	/// on the rows another radio stored for it when they were skipped (T041). Doesn't save: the
	/// debounced save at the end of `processFromRadio` does.
	func markReceived(packet: MeshPacket, radioNum: Int64) {
		guard radioNum != 0, packet.id != 0, packet.from != 0, case let .decoded(data) = packet.payloadVariant else { return }
		let fromNum = Int64(packet.from)
		let packetId = Int64(packet.id)
		do {
			switch data.portnum {
			case .textMessageApp, .detectionSensorApp, .alertApp, .replyApp, .rangeTestApp:
				let key = MessageEntity.key(fromNum: fromNum, messageId: packetId)
				var descriptor = FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.messageKey == key })
				descriptor.fetchLimit = 1
				try tag(descriptor, radio: radioNum, \.receivedBy) { $0.messageKey == key }
			case .positionApp:
				var descriptor = FetchDescriptor<PositionEntity>(predicate: #Predicate { $0.nodePosition?.num == fromNum && $0.packetId == packetId })
				descriptor.fetchLimit = 1
				try tag(descriptor, radio: radioNum, \.receivedBy) { $0.packetId == packetId && $0.nodePosition?.num == fromNum }
			case .telemetryApp:
				// The reading was just stored, so it's tied to its node by number.
				var descriptor = FetchDescriptor<TelemetryEntity>(predicate: #Predicate { $0.nodeNum == fromNum && $0.packetId == packetId })
				descriptor.fetchLimit = 1
				try tag(descriptor, radio: radioNum, \.receivedBy) { $0.packetId == packetId && $0.nodeNum == fromNum }
			case .paxcounterApp:
				var descriptor = FetchDescriptor<PaxCounterEntity>(predicate: #Predicate { $0.paxNode?.num == fromNum && $0.packetId == packetId })
				descriptor.fetchLimit = 1
				try tag(descriptor, radio: radioNum, \.receivedBy) { $0.packetId == packetId && $0.paxNode?.num == fromNum }
			case .waypointApp:
				guard let waypoint = try? Waypoint(serializedBytes: data.payload), waypoint.id != 0 else { return }
				let waypointId = Int64(waypoint.id)
				var descriptor = FetchDescriptor<WaypointEntity>(predicate: #Predicate { $0.id == waypointId })
				descriptor.fetchLimit = 1
				try tag(descriptor, radio: radioNum, \.receivedBy) { $0.id == waypointId }
			default:
				return
			}
		} catch {
			Logger.data.error("💥 [MultiRadio] Received-by tag failed: \(error.localizedDescription, privacy: .public)")
		}
		saveIfRetiring()
	}

	/// Adds `radio` to the rows `descriptor` finds, and to this context's unsaved rows that
	/// `matches` (a fetch only sees what's saved, and a reused position row's new packet id isn't).
	private func tag<T: PersistentModel>(
		_ descriptor: FetchDescriptor<T>,
		radio: Int64,
		_ receivedBy: ReferenceWritableKeyPath<T, String>,
		matches: (T) -> Bool
	) throws {
		var rows = try modelContext.fetch(descriptor)
		let pending = (modelContext.insertedModelsArray + modelContext.changedModelsArray).lazy.compactMap { $0 as? T }
		for row in pending where !rows.contains(where: { $0 === row }) && !row.isDeleted && matches(row) {
			rows.append(row)
		}
		for row in rows {
			let tagged = ReceivedBy.adding(radio, to: row[keyPath: receivedBy])
			if tagged != row[keyPath: receivedBy] { row[keyPath: receivedBy] = tagged }
		}
	}
}

extension NodeObservationEntity {

	/// Writes `node`'s per-radio fields for `radio` from `all`, the node's observations
	/// (`MeshPackets.showRadio`). `voting` are the radios whose favorite / ignore count with every
	/// radio shown (T164).
	static func show(_ all: [NodeObservationEntity], on node: NodeInfoEntity, radio: Int64?, voting: Set<Int64>, firstRadio: Int64) {
		guard let radio else {
			if all.count == 1, let only = all.first {
				only.show(on: node)
			} else if all.count > 1 {
				applyAggregate(all, to: node, firstRadio: firstRadio)
				let voters = all.filter { voting.contains($0.radioNum) }
				node.favorite = voters.contains { $0.favorite }
				node.ignored = voters.contains { $0.ignored }
				node.isKeyManuallyVerified = voters.contains { $0.isKeyManuallyVerified }
			}
			return
		}
		if let own = all.first(where: { $0.radioNum == radio }) {
			own.show(on: node)
		} else {
			resetPerRadioFields(of: node)
		}
	}

	/// Copies this observation onto its node, as the one radio's view of it.
	func show(on node: NodeInfoEntity) {
		node.firstHeard = firstHeard
		node.lastHeard = lastHeard
		node.hopsAway = hopsAway
		node.snr = snr
		node.rssi = rssi
		node.viaMqtt = viaMqtt
		node.channel = channel
		node.favorite = favorite
		node.ignored = ignored
		node.isKeyManuallyVerified = isKeyManuallyVerified
		node.heardOnCurrentLora = heardOnCurrentLora
	}

	/// A node the shown radio hasn't observed: the fields a node new to it starts with on `main`,
	/// apart from when it was heard, which pruning and the node cap read (`valuesAcrossRadios`).
	/// It isn't listed, and the radio's first packet from it writes its last heard.
	static func resetPerRadioFields(of node: NodeInfoEntity) {
		node.hopsAway = 0
		node.snr = 0
		node.rssi = 0
		node.viaMqtt = false
		node.channel = 0
		node.favorite = false
		node.ignored = false
		node.isKeyManuallyVerified = false
		node.heardOnCurrentLora = nil
	}
}
