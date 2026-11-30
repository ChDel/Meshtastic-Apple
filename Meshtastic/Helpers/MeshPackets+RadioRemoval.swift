//
//  MeshPackets+RadioRemoval.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation
import OSLog
import SwiftData

// MARK: - Resetting or removing one of several radios (feature 022, D-18, T147)

/// What happens to one radio's data when the store holds other radios too.
enum RadioDataRemoval: Sendable, Equatable {
	/// After a NodeDB or factory reset of the radio: its node list is gone from the radio, so
	/// its per-radio records go, and its messages if the user chose so.
	case reset(preserveFavorites: Bool, deleteMessages: Bool)
	/// Remove This Radio: as a reset with messages deleted, and the radio itself is forgotten.
	case remove
}

/// What `removeRadioData` deleted.
struct RadioDataRemovalResult: Equatable, Sendable {
	var messages = 0
	var nodes = 0
	var observations = 0
	var receptions = 0
}

/// One of the user's radios whose data is in the store.
struct StoredRadio: Equatable, Sendable {
	let nodeNum: Int64
	let name: String
}

/// Which `MyInfoEntity` rows are the user's radios, from any context: every radio connected with
/// this version (`lastConnected`), every radio with observations (a merged backup's), and the
/// store's own radio while it has a row (the recorded `BackfillOwner`: the radio the rows from
/// before feature 022 belong to, recorded at launch only while they wait for it). Before its
/// first connect since the update the store's own radio has neither, yet a store upgraded from
/// `main` is its data: a new radio connecting makes the store hold two (D-21, T462). A store from
/// an older version can hold stray rows of radios it never kept data for; those don't count, so a
/// single-radio user stays a single-radio user (T462). A stray row is never the store's own radio,
/// and an owner left over after Clear App Data has no row. The preferred radio `BackfillOwner`
/// falls back to when none is recorded doesn't count: it can be a radio whose first connect failed
/// before it got any data.
///
/// Decided by predicates and counts, so it's what's saved (and the context's own unsaved
/// changes): a long-lived context's copy of a row can predate its first connect. `owner` stands
/// in for the recorded owner, which is read from the app's defaults when it's nil.
enum UserRadios {

	/// The user's radios' node numbers.
	static func nodeNums(in context: ModelContext, owner: Int64? = nil) throws -> Set<Int64> {
		let owner = owner ?? BackfillOwner.recordedNodeNum()
		let connected = try connectedNums(in: context)
		let others = try notConnectedNums(in: context).subtracting(connected).filter { num in
			try num == owner || hasObservations(num, in: context)
		}
		return connected.union(others)
	}

	/// The user's radios' rows.
	static func myInfos(in context: ModelContext, owner: Int64? = nil) throws -> [MyInfoEntity] {
		let nums = try nodeNums(in: context, owner: owner)
		guard !nums.isEmpty else { return [] }
		return try context.fetch(FetchDescriptor<MyInfoEntity>()).filter { nums.contains($0.myNodeNum) }
	}

	/// Whether the store holds more than one of the user's radios, counting `radioNum`: a radio
	/// connected now, which the rule doesn't count yet while its first connect since the update
	/// runs. One row or none answers from a single count, since this runs for every channel row.
	/// A fetch that fails answers no, as one radio.
	static func areSeveral(in context: ModelContext, counting radioNum: Int64? = nil, owner: Int64? = nil) -> Bool {
		guard ((try? context.fetchCount(FetchDescriptor<MyInfoEntity>())) ?? 0) > 1 else { return false }
		var nums = (try? connectedNums(in: context)) ?? []
		if let radioNum, radioNum != 0 {
			nums.insert(radioNum)
		}
		guard nums.count < 2 else { return true }
		let owner = owner ?? BackfillOwner.recordedNodeNum()
		for num in ((try? notConnectedNums(in: context)) ?? []).subtracting(nums) {
			guard num == owner || (try? hasObservations(num, in: context)) == true else { continue }
			nums.insert(num)
			if nums.count > 1 { return true }
		}
		return false
	}

	/// Whether `radioNum` is one of the user's radios only as the store's own radio: it has a row,
	/// but hasn't connected with this version and has no observations. That's a store from `main`
	/// whose backfill found no remote nodes, and also a radio whose first connect failed before it
	/// got any data (`MeshPackets.keepsBackfillOwner` tells them apart). A fetch that fails
	/// answers yes.
	static func countsOnlyAsOwner(_ radioNum: Int64, in context: ModelContext) -> Bool {
		guard radioNum != 0 else { return false }
		var connected = FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum && $0.lastConnected != nil })
		connected.fetchLimit = 1
		var notConnected = FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum && $0.lastConnected == nil })
		notConnected.fetchLimit = 1
		do {
			guard try context.fetchCount(connected) == 0, try context.fetchCount(notConnected) > 0 else { return false }
			return try !hasObservations(radioNum, in: context)
		} catch {
			return true
		}
	}

	/// Whether messages are credited to `radioNum` (`localNodeNum`): ones it received or sent, or
	/// ones from before feature 022 that the backfill gave it as the store's own radio. A radio's
	/// own readings and position don't count: a first connect stores them before anything else, so
	/// a radio whose first connect failed then has them too. Not for a view's render: with none,
	/// the table is read through. A fetch that fails answers yes.
	static func holdsMessages(of radioNum: Int64, in context: ModelContext) -> Bool {
		guard radioNum != 0 else { return false }
		var messages = FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.localNodeNum == radioNum })
		messages.fetchLimit = 1
		return ((try? context.fetchCount(messages)) ?? 1) > 0
	}

	private static func connectedNums(in context: ModelContext) throws -> Set<Int64> {
		let rows = FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum != 0 && $0.lastConnected != nil })
		return Set(try context.fetch(rows).map(\.myNodeNum))
	}

	private static func notConnectedNums(in context: ModelContext) throws -> Set<Int64> {
		let rows = FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum != 0 && $0.lastConnected == nil })
		return Set(try context.fetch(rows).map(\.myNodeNum))
	}

	private static func hasObservations(_ radioNum: Int64, in context: ModelContext) throws -> Bool {
		var observed = FetchDescriptor<NodeObservationEntity>(predicate: #Predicate { $0.radioNum == radioNum })
		observed.fetchLimit = 1
		return try context.fetchCount(observed) > 0
	}
}

extension MeshPackets {

	/// The user's radios whose data is in the store (`UserRadios`).
	func storedRadios() -> [StoredRadio] {
		((try? UserRadios.myInfos(in: modelContext)) ?? []).map { myInfo in
			let num = myInfo.myNodeNum
			let user = myInfo.myInfoNode?.user
			return StoredRadio(nodeNum: num, name: user?.longName ?? user?.shortName ?? myInfo.bleName ?? num.toHex())
		}
		.sorted { $0.nodeNum < $1.nodeNum }
	}

	/// Whether `BackfillOwner` stays recorded for `radioNum` once nothing is left to backfill (T462):
	/// the user's radios count it only as the store's own radio (`UserRadios.countsOnlyAsOwner`)
	/// and messages are credited to it (`UserRadios.holdsMessages`), as in a store from `main`
	/// whose backfill found no remote nodes. Let go, it would count as a stray row and its messages
	/// would show with another radio's. A radio without messages is let go, so one whose first
	/// connect failed doesn't stay one of the user's radios; a store from `main` without messages
	/// or remote nodes then shows its radio's own readings and positions with another radio's.
	/// Read with this actor's own pending writes; only at a join, never while a view renders.
	func keepsBackfillOwner(_ radioNum: Int64) -> Bool {
		UserRadios.countsOnlyAsOwner(radioNum, in: modelContext) && UserRadios.holdsMessages(of: radioNum, in: modelContext)
	}

	/// Whether the store holds data of a radio other than `radioNum` that `storedRadios` doesn't
	/// count (review V27-3), so removing `radioNum` mustn't clear the store:
	/// - rows still waiting for the backfill whose radio is another (`backfillOwner`);
	/// - messages on another radio's number from a radio that hasn't connected since the update
	///   and has no observations (T230).
	/// A stray `MyInfoEntity` without data still doesn't count. A fetch that fails counts as data.
	func holdsUncountedData(ofRadiosOtherThan radioNum: Int64, backfillOwner: Int64) -> Bool {
		if backfillOwner != 0, backfillOwner != radioNum, hasPendingBackfill() {
			return true
		}
		do {
			let others = Set(try modelContext.fetch(FetchDescriptor<MyInfoEntity>()).map(\.myNodeNum)).subtracting([0, radioNum])
			for num in others {
				var owned = FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.localNodeNum == num })
				owned.fetchLimit = 1
				if try modelContext.fetchCount(owned) > 0 {
					return true
				}
			}
			return false
		} catch {
			Logger.data.error("💥 [MultiRadio] Checking other radios' data before removing \(radioNum.toHex(), privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
			return true
		}
	}

	/// Whether `radioNum` is the radio the store's rows from before feature 022 belong to
	/// (`backfillOwner`) and some still wait for the backfill (review V28-3). The store is its data:
	/// removing it clears the store, or its old rows would stay with no radio and go to the next
	/// radio to join. `storedRadios` counts it only while it has a row (`UserRadios`), which a
	/// radio connecting for the first time hasn't got yet. A ghost after Clear App Data has nothing
	/// pending, and a stray radio row isn't the owner.
	func ownsPendingBackfill(_ radioNum: Int64, backfillOwner: Int64) -> Bool {
		radioNum != 0 && backfillOwner == radioNum && hasPendingBackfill()
	}

	/// Removes radio `radioNum`'s data from a store that holds other radios too (D-18). The
	/// caller has already disconnected it; a store holding only this radio is cleared as before
	/// (`clearDatabase`) instead.
	/// - Its observations and receptions go.
	/// - Nodes stay when another of the user's radios is on its network (`MeshNetwork`). When it
	///   is on a network of its own, the nodes only it heard go, favorites kept for a reset that
	///   preserves them and for a removal.
	/// - With messages deleted (always for a removal): all its direct messages, and its channel
	///   messages on channels none of the other radios has. A channel another radio has keeps its
	///   whole history, including what only this radio heard.
	/// - A removal also deletes its `MyInfoEntity` and channels, so it is no longer one of the
	///   user's radios and isn't reconnected, and its own node unless another radio hears it.
	/// `preferredRadio` is the radio whose channel slots and observations come first for what
	/// stays (the preferred radio, already handed on when this one was it, review V13 R13-2).
	@discardableResult
	func removeRadioData(_ radioNum: Int64, _ removal: RadioDataRemoval, preferredRadio: Int64 = PreferredRadio.nodeNum) -> RadioDataRemovalResult {
		var result = RadioDataRemovalResult()
		let deleteMessages: Bool
		let keepFavorites: Bool
		switch removal {
		case let .reset(preserveFavorites, messages):
			deleteMessages = messages
			keepFavorites = preserveFavorites
		case .remove:
			deleteMessages = true
			keepFavorites = true
		}

		do {
			let others = Set(storedRadios().map(\.nodeNum)).subtracting([radioNum])
			let myInfos = try modelContext.fetch(FetchDescriptor<MyInfoEntity>())
			// Each radio's mesh as saved (review V25-1): this context's LoRa settings and primary
			// channel can predate a change the main context saved, and the mesh decides which
			// nodes go.
			if modelContext.hasChanges {
				try modelContext.save()
			}
			let networks = MultiRadioBackfill.savedNetworks(container: modelContext.container)
			let network = networks[radioNum]
			let sharesNetwork = network != nil && others.contains { networks[$0] == network }
			let ownRadios = Set(myInfos.map(\.myNodeNum)).union([radioNum])

			if deleteMessages {
				result.messages = try deleteMessagesOfRadio(radioNum, keepingChannelsOf: others, moveKept: removal == .remove, preferredRadio: preferredRadio)
				try modelContext.save()
			}

			let ownObservations = try modelContext.fetch(FetchDescriptor<NodeObservationEntity>(predicate: #Predicate { $0.radioNum == radioNum }))
			let heardByRadio = Set(ownObservations.map(\.nodeNum))
			let otherObservations = try modelContext.fetch(FetchDescriptor<NodeObservationEntity>(predicate: #Predicate { $0.radioNum != radioNum }))
			let heardByOthers = Set(otherObservations.map(\.nodeNum))

			if !sharesNetwork {
				let onlyThisRadio = Array(heardByRadio.subtracting(heardByOthers).subtracting(ownRadios))
				let nodes = try modelContext.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { onlyThisRadio.contains($0.num) }))
				let removed = nodes.filter { !(keepFavorites && $0.favorite) }
				// Telemetry and neighbor links are tied to a node by number, so its delete rule
				// doesn't reach them.
				TelemetryEntity.deleteAll(forNodes: removed.map(\.num), in: modelContext)
				NeighborLinkEntity.deleteAll(forNodes: removed.map(\.num), in: modelContext)
				for node in removed {
					modelContext.delete(node)
					result.nodes += 1
				}
				try modelContext.save()
			}

			for observation in ownObservations {
				modelContext.delete(observation)
			}
			result.observations = ownObservations.count
			try modelContext.save()

			let receptions = try modelContext.fetch(FetchDescriptor<PacketReceptionEntity>(predicate: #Predicate { $0.radioNum == radioNum }))
			for reception in receptions {
				modelContext.delete(reception)
			}
			result.receptions = receptions.count
			try modelContext.save()

			if removal == .remove {
				for myInfo in myInfos where myInfo.myNodeNum == radioNum {
					modelContext.delete(myInfo)
				}
				try modelContext.save()
				if !heardByOthers.contains(radioNum) {
					var own = FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == radioNum })
					own.fetchLimit = 1
					if let node = try modelContext.fetch(own).first {
						TelemetryEntity.deleteAll(forNodes: [radioNum], in: modelContext)
						NeighborLinkEntity.deleteAll(forNodes: [radioNum], in: modelContext)
						modelContext.delete(node)
						try modelContext.save()
					}
				}
			}

			// The nodes this radio heard that stay now show the other radios' view.
			try reaggregate(Array(heardByRadio.intersection(heardByOthers)), from: otherObservations, preferredRadio: preferredRadio)
			try modelContext.save()
			lookupRadiosReadAt = .distantPast
			Logger.data.info("🗑️ [MultiRadio] Removed radio \(radioNum.toHex(), privacy: .public)'s data (\(String(describing: removal), privacy: .public)): \(result.messages) messages, \(result.nodes) nodes, \(result.observations) observations, \(result.receptions) receptions; shares a network: \(sharesNetwork)")
		} catch {
			modelContext.rollback()
			Logger.data.error("💥 [MultiRadio] Removing radio \(radioNum.toHex(), privacy: .public)'s data failed: \(error.localizedDescription, privacy: .public)")
		}
		return result
	}

	/// Deletes `radioNum`'s direct messages, and its channel messages whose channel none of
	/// `others` has. Returns how many went. Doesn't save.
	///
	/// With `moveKept` (a removal), each kept channel message is moved onto a remaining radio that
	/// has its channel: that radio, its slot for the channel, and the key if the row had none
	/// (T222). Left on a radio that's gone, it would show in whatever channel has its slot number
	/// once one radio is left, or in no channel at all.
	private func deleteMessagesOfRadio(_ radioNum: Int64, keepingChannelsOf others: Set<Int64>, moveKept: Bool = false, preferredRadio: Int64) throws -> Int {
		// Keys from each radio's LoRa settings, and the keys stored on its channels: a radio only
		// a merged backup knows may have no LoRa settings in the store, but its channels keep
		// their keys (T177). Both as saved (review V25-1): this context's channels can predate a
		// rename, key change or QR import the main context saved, and these decide which
		// messages stay and where they move.
		let container = modelContext.container
		func radioKeys(of radio: Int64) -> [Int32: String] {
			MultiRadioBackfill.storedChannelKeys(for: radio, container: container).merging(
				MultiRadioBackfill.computedChannelKeys(for: radio, container: container)
			) { _, computed in computed }
		}
		let ownKeys = radioKeys(of: radioNum)
		var sharedKeys: Set<String> = []
		// Where each shared channel lives on the remaining radios: the preferred radio's slot
		// first, then the lowest radio number's.
		var slotForKey: [String: (radio: Int64, index: Int32)] = [:]
		let preferred = preferredRadio
		for other in others.sorted(by: { ($0 == preferred ? 0 : 1, $0) < ($1 == preferred ? 0 : 1, $1) }) {
			let keys = radioKeys(of: other)
			for (index, key) in keys.sorted(by: { $0.key < $1.key }) where slotForKey[key] == nil {
				slotForKey[key] = (other, index)
			}
			sharedKeys.formUnion(keys.values)
		}
		let messages = try modelContext.fetch(FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.localNodeNum == radioNum }))
		var deleted = 0
		for message in messages {
			// A channel-change row from an earlier build was about this radio's slot.
			if message.isSystemEvent {
				modelContext.delete(message)
				deleted += 1
				continue
			}
			let toNum = message.toNum ?? (message.toUser == nil ? MultiRadioBackfill.broadcastNum : 0)
			if toNum == MultiRadioBackfill.broadcastNum {
				// A row without a key is placed by its slot on this radio.
				if let key = message.channelKey ?? ownKeys[message.channel], sharedKeys.contains(key) {
					if moveKept, let slot = slotForKey[key] {
						message.localNodeNum = slot.radio
						message.channel = slot.index
						message.channelKey = key
					}
					continue
				}
			}
			modelContext.delete(message)
			deleted += 1
		}
		return deleted
	}

	/// Radio `radioNum`'s heard-on-current-LoRa answer for `nodeNum`, with pending writes saved
	/// first, so Remove Them's re-check sees a node the radio heard moments ago, whose answer is
	/// still waiting in the debounced save (review V37). Nil when the radio has no observation of it.
	func loraAnswer(of nodeNum: Int64, radioNum: Int64) -> RadioLoraAnswers.Answer? {
		flushDebouncedSaves()
		let observation = (try? observations(ofNode: nodeNum, radioNum: radioNum))?.first { $0.radioNum == radioNum }
		return observation.map { RadioLoraAnswers.Answer(heard: $0.heardOnCurrentLora, viaMqtt: $0.viaMqtt) }
	}

	/// The app side of the unheard notice's Remove Them for one node, once radio `radioNum` has
	/// been asked to drop it (T400): `removeRadioData`'s rule for a radio on a network of its own,
	/// for one node. A shared network doesn't keep the node, as it does there: a node the radio
	/// doesn't hear on its settings isn't part of that mesh (T403). On this actor, which writes
	/// the observations, so it works from them as they are now (review V36-1).
	/// - Another of the user's radios has observed the node: it stays in the app (D-18), for the
	///   radios that still have it. `radioNum`'s observation goes, with its heard-on-current-LoRa
	///   answer; the node is rewritten from the others' observations.
	/// - Otherwise it goes, with its user and its observations, as Delete Node does (T146).
	/// Saves. Returns whether the node stayed; false too when it's gone already.
	@discardableResult
	func removeUnheardNode(_ nodeNum: Int64, ofRadio radioNum: Int64, preferredRadio: Int64 = PreferredRadio.nodeNum) throws -> Bool {
		// Pending writes first (saves are debounced): an observation not saved yet is found and
		// goes with the rest, rather than being saved later and bringing the node back.
		if modelContext.hasChanges {
			try modelContext.save()
		}
		var byNum = FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == nodeNum })
		byNum.fetchLimit = 1
		guard let node = try modelContext.fetch(byNum).first else { return false }
		let observations = try modelContext.fetch(FetchDescriptor<NodeObservationEntity>(predicate: #Predicate { $0.nodeNum == nodeNum }))
		let others = observations.filter { $0.radioNum != radioNum }
		let stays = !others.isEmpty
		if !stays {
			if let user = node.user {
				modelContext.delete(user)
			}
			for observation in observations {
				modelContext.delete(observation)
			}
			TelemetryEntity.deleteAll(forNodes: [nodeNum], in: modelContext)
			NeighborLinkEntity.deleteAll(forNodes: [nodeNum], in: modelContext)
			modelContext.delete(node)
		} else {
			for observation in observations where observation.radioNum == radioNum {
				modelContext.delete(observation)
			}
			node.heardOnCurrentLora = nil
			NodeObservationEntity.reaggregate(node, from: others, preferredRadio: preferredRadio)
		}
		try modelContext.save()
		postHeardOnCurrentLoraChange()
		return stays
	}

	/// Rewrites the node fields of `nodeNums` from the observations left in `observations`.
	private func reaggregate(_ nodeNums: [Int64], from observations: [NodeObservationEntity], preferredRadio: Int64) throws {
		guard !nodeNums.isEmpty else { return }
		let byNode = Dictionary(grouping: observations, by: \.nodeNum)
		let nodes = try modelContext.fetch(FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { nodeNums.contains($0.num) }))
		for node in nodes {
			guard let remaining = byNode[node.num] else { continue }
			NodeObservationEntity.reaggregate(node, from: remaining, preferredRadio: preferredRadio)
		}
	}
}

extension NodeObservationEntity {
	/// Rewrites `node`'s fields from the observations left once one radio's went: a radio removed
	/// (D-18), or the unheard notice taking a node out of one radio's view (review V35). Nothing
	/// with none left.
	static func reaggregate(_ node: NodeInfoEntity, from remaining: [NodeObservationEntity], preferredRadio: Int64) {
		guard !remaining.isEmpty else { return }
		// One radio shown (D-21): the node is its view, or reset when it no longer has one.
		if let shown = ShownRadio.nodeNum {
			if let own = remaining.first(where: { $0.radioNum == shown }) {
				own.show(on: node)
			} else {
				resetPerRadioFields(of: node)
			}
			return
		}
		// What's left may be merged backups' observations from months ago: they only take over
		// the path when they're current next to what the node last showed, and never move the
		// node's last heard back (T176 for one left, T195 for several).
		let shown = node.lastHeard
		let newest = remaining.compactMap(\.lastHeard).max() ?? .distantPast
		if let shown, newest < shown.addingTimeInterval(-currentWindow) { return }
		if remaining.count > 1 {
			let firstHeard = node.firstHeard
			applyAggregate(remaining, to: node, firstRadio: preferredRadio)
			if let shown, (node.lastHeard ?? .distantPast) < shown { node.lastHeard = shown }
			if let firstHeard, (node.firstHeard ?? .distantFuture) > firstHeard { node.firstHeard = firstHeard }
			return
		}
		if let only = remaining.first {
			node.hopsAway = only.hopsAway
			node.snr = only.snr
			node.rssi = only.rssi
			node.viaMqtt = only.viaMqtt
			if only.radioNum == preferredRadio { node.channel = only.channel }
		}
	}
}
