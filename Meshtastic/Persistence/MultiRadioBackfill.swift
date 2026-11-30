//
//  MultiRadioBackfill.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation
import OSLog
import SwiftData

/// Fills the feature-022 columns on rows stored before they existed (plan.md › Schema changes 7).
///
/// Every store written by an older build belongs to exactly one radio: the switch flow keeps one
/// radio's data at a time. That radio (`ownRadio`) is the local radio for every old message and
/// the observer of every old node, so the backfill can fill:
/// - messages: `fromNum`, `toNum`, `messageKey`, `localNodeNum`, and `channelKey` for channel
///   messages;
/// - channels: `channelKey`, from the owning radio's LoRa settings;
/// - observations: one `NodeObservationEntity` per node, copied from the node's own fields,
///   while no other radio has observations.
///
/// It also converts what earlier builds stored about channels: keys in the `c1` and `c2` formats,
/// on channels and messages, and channel-change rows, which are removed (`runChannelUpgradeChunk`).
///
/// - `receivedBy` on messages, positions, telemetry, PAX, waypoints and trace routes (D-21): the
///   radios whose reception of the packet is still recorded, the message's own radio, or else
///   `ownRadio`.
///
/// It works in chunks and is resumable: a row counts as done once it has its marker (`fromNum`
/// for messages, `channelKey` for channels, an observation for nodes, `receivedBy`), so an
/// interrupted pass picks up where it stopped. Packet ids on old positions and telemetry are
/// unknown and stay 0.
enum MultiRadioBackfill {
	/// The mesh broadcast address, stored as `toNum` on channel messages.
	static let broadcastNum: Int64 = 0xFFFF_FFFF

	struct ChunkResult: Equatable {
		var channels = 0
		var messages = 0
		var observations = 0
		/// Messages whose channel key was converted from an earlier format.
		var rekeyed = 0
		/// Channel-change rows removed (`removeChangeRows`).
		var changeRows = 0
		/// Rows given the radios that received them (`receivedBy`, D-21).
		var receivedBy = 0

		var total: Int { channels + messages + observations + rekeyed + changeRows + receivedBy }
	}

	/// Runs one chunk of each step and saves. Returns what it filled; zero means done.
	///
	/// `othersObserved` is whether another radio had observations when a multi-chunk drain began
	/// (T220): the drain lets packets through between chunks, and a joining radio's first packet
	/// would otherwise stop the observations for the rest of the nodes. Nil checks now.
	@discardableResult
	static func runChunk(in context: ModelContext, ownRadio: Int64, chunkSize: Int = 500, othersObserved: Bool? = nil) throws -> ChunkResult {
		var result = ChunkResult()
		// Channels and LoRa settings to compute keys from, read before this chunk changes
		// anything: as saved, unless `context` holds unsaved work it must see (a backup merge's
		// staging context). The drain's context is the packet actor's long-lived one, whose
		// copies can predate a change another context saved (review V25, note).
		let reader = context.hasChanges ? context : ModelContext(context.container)
		result.channels = try backfillChannels(in: context)
		// Only read here, for filling old messages: storing keys from the drain could write an old
		// key back (review V24-2). Stored keys are kept up to date by `refreshChannelKeys`.
		let channelKeys = try ownRadio == 0 ? [:] : channelKeysByIndex(for: ownRadio, in: reader, updateStored: false)
		result.messages = try backfillMessages(in: context, ownRadio: ownRadio, channelKeys: channelKeys, limit: chunkSize)
		result.rekeyed = try rekeyLegacyMessages(in: context, limit: chunkSize)
		result.changeRows = try removeChangeRows(in: context, limit: chunkSize)
		if ownRadio != 0 {
			result.observations = try backfillObservations(in: context, ownRadio: ownRadio, limit: chunkSize, othersObserved: othersObserved)
			result.receivedBy = try backfillReceivedBy(in: context, ownRadio: ownRadio, limit: chunkSize)
		}
		if context.hasChanges {
			try context.save()
		}
		return result
	}

	// MARK: - Channels

	/// Computes `channelKey` for every channel that lacks one, or has one in an earlier format, and
	/// whose radio has LoRa settings. A radio only a merged backup knows can have none here, when
	/// its backup had none (T177): its channels' keys in an earlier format are rewritten instead,
	/// as its messages' are.
	static func backfillChannels(in context: ModelContext) throws -> Int {
		// Channels are few, so the format test runs in Swift rather than as a string predicate.
		let pending = try context.fetch(FetchDescriptor<ChannelEntity>()).filter { channel in
			channel.channelKey.map(ChannelIdentity.isLegacy) ?? true
		}
		var filled = 0
		for channel in pending {
			if let myInfo = channel.myInfoChannel, let lora = myInfo.myInfoNode?.loRaConfig {
				let primaryPSK = myInfo.channels.first { $0.index == 0 }?.psk
				channel.channelKey = channel.identityKey(primaryPSK: primaryPSK, usePreset: lora.usePreset, modemPreset: lora.modemPreset)
			} else if let current = channel.channelKey.flatMap(ChannelIdentity.currentKey(fromLegacy:)) {
				channel.channelKey = current
			} else {
				continue
			}
			filled += 1
		}
		return filled
	}

	/// The radio's channel keys by slot index, from its current channel and LoRa settings (a key
	/// changes when the user edits a channel's name or key, or a preset change renames a channel
	/// with a blank name). With `updateStored`, stored `channelKey`s that differ are corrected.
	static func channelKeysByIndex(for radioNum: Int64, in context: ModelContext, updateStored: Bool = true) throws -> [Int32: String] {
		try updateChannelKeys(for: radioNum, in: context, updateStored: updateStored).keys
	}

	/// `channelKeysByIndex`, also returning how many stored keys it changed, so the caller can tell
	/// the message lists to reload: with several radios a conversation is its channel key's
	/// messages. Doesn't save.
	@discardableResult
	static func updateChannelKeys(for radioNum: Int64, in context: ModelContext, updateStored: Bool = true) throws -> (keys: [Int32: String], changed: Int) {
		let myInfos = try context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum }))
		guard let myInfo = myInfos.first, let lora = myInfo.myInfoNode?.loRaConfig else { return ([:], 0) }
		let primaryPSK = myInfo.channels.first { $0.index == 0 }?.psk
		var keys: [Int32: String] = [:]
		var changed = 0
		for channel in myInfo.channels {
			let key = channel.identityKey(primaryPSK: primaryPSK, usePreset: lora.usePreset, modemPreset: lora.modemPreset)
			if updateStored, channel.channelKey != key {
				channel.channelKey = key
				changed += 1
			}
			keys[channel.index] = key
		}
		return (keys, changed)
	}

	// MARK: - Fresh reads

	// The main context is long-lived and doesn't take in what other contexts save: a channel or
	// LoRa object it loaded before the packet actor stored a preset change keeps the old values.
	// Keys read or computed there can be the channel before the change, so the conversation
	// shows the wrong channel's messages, "Via" offers radios on the old mesh, and a refresh
	// committed there writes the old key back and records the change twice. These read and
	// write in a throwaway context, which loads from the store (see AccessoryManager+FromRadio).

	/// `radioNum`'s stored channel keys by slot, as saved.
	static func storedChannelKeys(for radioNum: Int64, container: ModelContainer) -> [Int32: String] {
		let context = ModelContext(container)
		let myInfos = (try? context.fetch(FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum }))) ?? []
		var keys: [Int32: String] = [:]
		for channel in myInfos.first?.channels ?? [] {
			if let key = channel.channelKey { keys[channel.index] = key }
		}
		return keys
	}

	/// `radioNum`'s channel keys computed from its saved channels and LoRa settings.
	static func computedChannelKeys(for radioNum: Int64, container: ModelContainer) -> [Int32: String] {
		(try? channelKeysByIndex(for: radioNum, in: ModelContext(container), updateStored: false)) ?? [:]
	}

	/// Each radio's mesh, from its saved LoRa settings and primary channel (review V25-1).
	static func savedNetworks(container: ModelContainer) -> [Int64: MeshNetwork] {
		let context = ModelContext(container)
		let myInfos = (try? context.fetch(FetchDescriptor<MyInfoEntity>())) ?? []
		var networks: [Int64: MeshNetwork] = [:]
		for myInfo in myInfos {
			if let network = MeshNetwork(radio: myInfo) { networks[myInfo.myNodeNum] = network }
		}
		return networks
	}

	/// `updateChannelKeys` from what's saved, then saved. Returns how many stored keys changed.
	@discardableResult
	static func updateSavedChannelKeys(for radioNum: Int64, container: ModelContainer) throws -> Int {
		let context = ModelContext(container)
		let changed = try updateChannelKeys(for: radioNum, in: context).changed
		if context.hasChanges {
			try context.save()
		}
		return changed
	}

	// MARK: - Channel data from earlier builds

	/// One chunk of converting what earlier builds stored about channels, then saved: keys in an
	/// earlier format (`backfillChannels`, `rekeyLegacyMessages`), and channel-change rows
	/// (`removeChangeRows`). Returns how many rows it changed; zero means done. Unlike `runChunk`,
	/// it needs no radio to attribute rows to, so it runs at every launch (`upgradeChannelData`).
	@discardableResult
	static func runChannelUpgradeChunk(in context: ModelContext, limit: Int = 2000) throws -> Int {
		var changed = try backfillChannels(in: context)
		changed += try rekeyLegacyMessages(in: context, limit: limit)
		changed += try removeChangeRows(in: context, limit: limit)
		if context.hasChanges {
			try context.save()
		}
		return changed
	}

	/// Converts up to `limit` messages whose channel key is in an earlier format to the current
	/// one (`ChannelIdentity.currentKey(fromLegacy:)`): `c2` keys lose their mesh, the rest stays.
	///
	/// A string-prefix predicate can't be translated to SQL (the fetch throws an Objective-C
	/// exception and aborts the app), so the fetch only filters out rows without a key and sorts
	/// by key instead. Every key starts with its version, and `c1:` and `c2:` sort before `c3:`, so
	/// any old rows left come first; the prefix itself is checked in Swift. One row is read first,
	/// so a store with none left costs a single-row fetch.
	static func rekeyLegacyMessages(in context: ModelContext, limit: Int) throws -> Int {
		var descriptor = FetchDescriptor<MessageEntity>(
			predicate: #Predicate { $0.channelKey != nil },
			sortBy: [SortDescriptor(\.channelKey)]
		)
		descriptor.fetchLimit = 1
		guard try context.fetch(descriptor).first?.channelKey.map(ChannelIdentity.isLegacy) == true else { return 0 }
		descriptor.fetchLimit = limit
		let pending = try context.fetch(descriptor).prefix { message in
			message.channelKey.map(ChannelIdentity.isLegacy) ?? false
		}
		for message in pending {
			message.channelKey = message.channelKey.flatMap(ChannelIdentity.currentKey(fromLegacy:))
		}
		return pending.count
	}

	/// Deletes up to `limit` channel-change rows. Earlier builds kept a slot's conversation when
	/// its radio moved the slot to another channel, with a row marking the change (T377). A
	/// conversation follows its channel now, as on `main` (#2942), so the rows would only mislead.
	static func removeChangeRows(in context: ModelContext, limit: Int) throws -> Int {
		let eventRaw = MessageEntity.SystemEvent.channelChanged.rawValue
		var descriptor = FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.systemEvent == eventRaw })
		descriptor.fetchLimit = limit
		let rows = try context.fetch(descriptor)
		for row in rows {
			context.delete(row)
		}
		return rows.count
	}

	// MARK: - Messages

	/// Fills up to `limit` messages that have no `fromNum` yet. A message whose sender is gone
	/// gets `fromNum` 0 (the marker that it was visited) and no `messageKey`.
	static func backfillMessages(in context: ModelContext, ownRadio: Int64, channelKeys: [Int32: String], limit: Int) throws -> Int {
		var descriptor = FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.fromNum == nil })
		descriptor.fetchLimit = limit
		let pending = try context.fetch(descriptor)
		for message in pending {
			let fromNum = message.fromUser?.num ?? 0
			message.fromNum = fromNum
			if let toNum = message.toUser?.num {
				message.toNum = toNum
			} else {
				message.toNum = broadcastNum
				if message.channelKey == nil {
					message.channelKey = channelKeys[message.channel]
				}
			}
			if message.localNodeNum == nil, ownRadio != 0 {
				message.localNodeNum = ownRadio
			}
			if message.messageKey == nil, fromNum != 0 {
				message.messageKey = MessageEntity.key(fromNum: fromNum, messageId: message.messageId)
			}
		}
		return pending.count
	}

	// MARK: - Observations

	/// Whether any radio other than `ownRadio` has an observation.
	static func otherRadiosHaveObservations(than ownRadio: Int64, in context: ModelContext) throws -> Bool {
		var others = FetchDescriptor<NodeObservationEntity>(predicate: #Predicate { $0.radioNum != ownRadio })
		others.fetchLimit = 1
		return try !context.fetch(others).isEmpty
	}

	/// Creates the store radio's observation of up to `limit` nodes that don't have one, copied
	/// from the node's fields (which, in a one-radio store, are that radio's view).
	///
	/// Once another radio has observations, the node's fields are that radio's view or the
	/// aggregate, and a copy would claim `ownRadio` heard nodes it never did, so nothing is
	/// created (T142). `MyInfoEntity` rows can't tell this: old stores may hold stray ones.
	static func backfillObservations(in context: ModelContext, ownRadio: Int64, limit: Int, othersObserved: Bool? = nil) throws -> Int {
		guard !(try othersObserved ?? otherRadiosHaveObservations(than: ownRadio, in: context)) else { return 0 }
		let existing = try context.fetch(FetchDescriptor<NodeObservationEntity>(predicate: #Predicate { $0.radioNum == ownRadio }))
		let observed = Set(existing.map(\.nodeNum))
		// Nodes are few (capped), so one sorted fetch of all of them is cheaper than paging with
		// a predicate SwiftData can't express (NOT IN a set).
		let nodes = try context.fetch(FetchDescriptor<NodeInfoEntity>(sortBy: [SortDescriptor(\.num)]))
		var filled = 0
		for node in nodes where node.num != ownRadio && !observed.contains(node.num) {
			guard filled < limit else { break }
			let observation = NodeObservationEntity(radioNum: ownRadio, nodeNum: node.num)
			observation.firstHeard = node.firstHeard
			observation.lastHeard = node.lastHeard
			observation.hopsAway = node.hopsAway
			observation.snr = node.snr
			observation.rssi = node.rssi
			observation.viaMqtt = node.viaMqtt
			observation.channel = node.channel
			observation.favorite = node.favorite
			observation.ignored = node.ignored
			observation.isKeyManuallyVerified = node.isKeyManuallyVerified
			observation.sessionPasskey = node.sessionPasskey
			observation.sessionExpiration = node.sessionExpiration
			context.insert(observation)
			filled += 1
		}
		return filled
	}

	// MARK: - Received by (D-21)

	/// Gives up to `limit` rows of each kind without `receivedBy` the radios that received them.
	/// A row stored before feature 022 is `ownRadio`'s (one radio per store). A later one is the
	/// radios whose reception of its packet is still recorded (30 days), with a message's own radio
	/// (`localNodeNum`), or else `ownRadio`.
	static func backfillReceivedBy(in context: ModelContext, ownRadio: Int64, limit: Int) throws -> Int {
		var filled = 0

		var messageDescriptor = FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.receivedBy == "" })
		messageDescriptor.fetchLimit = limit
		let messages = try context.fetch(messageDescriptor)
		let messageRadios = try receptionRadios(for: messages.map { ($0.fromNum ?? $0.fromUser?.num ?? 0, $0.messageId) }, in: context)
		for message in messages {
			var value = ""
			let fromNum = message.fromNum ?? message.fromUser?.num ?? 0
			for radio in [message.localNodeNum ?? 0] + (messageRadios[MessageEntity.key(fromNum: fromNum, messageId: message.messageId)] ?? []) {
				value = ReceivedBy.adding(radio, to: value)
			}
			message.receivedBy = value.isEmpty ? ReceivedBy.token(ownRadio) : value
		}
		filled += messages.count

		var positionDescriptor = FetchDescriptor<PositionEntity>(predicate: #Predicate { $0.receivedBy == "" })
		positionDescriptor.fetchLimit = limit
		let positions = try context.fetch(positionDescriptor)
		let positionRadios = try receptionRadios(for: positions.map { ($0.nodePosition?.num ?? 0, $0.packetId) }, in: context)
		for position in positions {
			let key = MessageEntity.key(fromNum: position.nodePosition?.num ?? 0, messageId: position.packetId)
			position.receivedBy = value(radios: position.packetId == 0 ? [] : positionRadios[key] ?? [], ownRadio: ownRadio)
		}
		filled += positions.count

		var telemetryDescriptor = FetchDescriptor<TelemetryEntity>(predicate: #Predicate { $0.receivedBy == "" })
		telemetryDescriptor.fetchLimit = limit
		let telemetry = try context.fetch(telemetryDescriptor)
		let telemetryRadios = try receptionRadios(for: telemetry.map { ($0.ownerNodeNum ?? 0, $0.packetId) }, in: context)
		for reading in telemetry {
			let key = MessageEntity.key(fromNum: reading.ownerNodeNum ?? 0, messageId: reading.packetId)
			reading.receivedBy = value(radios: reading.packetId == 0 ? [] : telemetryRadios[key] ?? [], ownRadio: ownRadio)
		}
		filled += telemetry.count

		var paxDescriptor = FetchDescriptor<PaxCounterEntity>(predicate: #Predicate { $0.receivedBy == "" })
		paxDescriptor.fetchLimit = limit
		let pax = try context.fetch(paxDescriptor)
		let paxRadios = try receptionRadios(for: pax.map { ($0.paxNode?.num ?? 0, $0.packetId) }, in: context)
		for count in pax {
			let key = MessageEntity.key(fromNum: count.paxNode?.num ?? 0, messageId: count.packetId)
			count.receivedBy = value(radios: count.packetId == 0 ? [] : paxRadios[key] ?? [], ownRadio: ownRadio)
		}
		filled += pax.count

		var waypointDescriptor = FetchDescriptor<WaypointEntity>(predicate: #Predicate { $0.receivedBy == "" })
		waypointDescriptor.fetchLimit = limit
		let waypoints = try context.fetch(waypointDescriptor)
		for waypoint in waypoints {
			waypoint.receivedBy = ReceivedBy.token(ownRadio)
		}
		filled += waypoints.count

		var routeDescriptor = FetchDescriptor<TraceRouteEntity>(predicate: #Predicate { $0.receivedBy == "" })
		routeDescriptor.fetchLimit = limit
		let routes = try context.fetch(routeDescriptor)
		let radios = Set(try context.fetch(FetchDescriptor<MyInfoEntity>()).map(\.myNodeNum))
		for route in routes {
			// A route the app sent is its radio's, and one traced to a radio that radio's; one
			// heard on the mesh, the store's radio's.
			let radio: Int64
			if route.sent, radios.contains(route.fromNum) {
				radio = route.fromNum
			} else if route.tracedBy, radios.contains(route.toNum) {
				radio = route.toNum
			} else {
				radio = ownRadio
			}
			route.receivedBy = ReceivedBy.token(radio)
		}
		filled += routes.count
		return filled
	}

	private static func value(radios: [Int64], ownRadio: Int64) -> String {
		var value = ""
		for radio in radios { value = ReceivedBy.adding(radio, to: value) }
		return value.isEmpty ? ReceivedBy.token(ownRadio) : value
	}

	/// The radios with a recorded reception of each (sender, packet id), keyed `sender:packet`.
	private static func receptionRadios(for packets: [(Int64, Int64)], in context: ModelContext) throws -> [String: [Int64]] {
		let packetIds = Array(Set(packets.map(\.1).filter { $0 != 0 }))
		guard !packetIds.isEmpty else { return [:] }
		let descriptor = FetchDescriptor<PacketReceptionEntity>(predicate: #Predicate { packetIds.contains($0.packetId) })
		var result: [String: [Int64]] = [:]
		for reception in try context.fetch(descriptor) {
			result[MessageEntity.key(fromNum: reception.fromNum, messageId: reception.packetId), default: []].append(reception.radioNum)
		}
		return result
	}
}
