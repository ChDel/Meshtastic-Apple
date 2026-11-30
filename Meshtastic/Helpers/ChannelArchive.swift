//
//  ChannelArchive.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation
import MeshtasticProtobufs
import OSLog
@preconcurrency import SwiftData

/// The Archived list with several radios (feature 022, T461, D-23).
///
/// With one radio, `main`'s reconcile archives a channel's conversation when the channel leaves
/// the radio, by moving its messages under a negative key (#2942). With several radios it stays
/// off, since its records and moves are one radio's slots, and a conversation is every message
/// with the channel's key (`ChannelMessageQuery`). So here the archive is worked out, not stored:
/// a channel none of the user's radios has, connected or not, is archived. Its conversation is the
/// messages with its key, and it is back in the channel as soon as one of the radios has the
/// channel again. Nothing is moved.
///
/// `main`'s archives from before the second radio go back into their channel once one of the
/// radios has it again (`MeshPackets.restoreArchivedConversations`), so a channel's history isn't
/// split between the channel and the Archived list.
///
/// Back to one radio, `main`'s reconcile takes over again, once what several radios left is
/// settled per channel (`MeshPackets.prepareChannelConversations`, T462).
enum ChannelArchive {

	/// A channel none of the user's radios has, with messages under its key.
	struct Entry: Hashable, Sendable {
		let key: String

		/// The name in the key: the name the channel had.
		var name: String { ChannelArchive.name(ofKey: key) }
	}

	/// The name in a channel key (`c3:<key digest>:<name>`), or the key when it has none.
	static func name(ofKey key: String) -> String {
		let fields = key.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
		return fields.count == 3 ? String(fields[2]) : key
	}

	/// One channel on one of the user's radios: its slot, `main`'s token for it (what `main`'s
	/// archive records hold) and its channel key. The token is nil only for a radio without LoRa
	/// settings in the store (a merged backup's or recovered store's radio may have none) whose
	/// saved key doesn't carry the channel's effective name (T462).
	struct RadioSlot: Equatable, Sendable {
		let radio: Int64
		let index: Int32
		let token: String?
		let key: String
	}

	// MARK: - The channels on the user's radios

	/// Every channel key on the user's radios: every radio the app keeps, connected or not
	/// (owner, 2026-11-29), so a radio that's off doesn't archive its channels, and not a stray
	/// radio row from an older version (`UserRadios`, T462). Each channel's key as saved and as
	/// computed from the saved settings, as `IntentMessageConverters.channelKeys` does: a radio
	/// only a merged backup knows may have no LoRa settings (the merge copies them only when the
	/// store's node has none and the backup has them), and a key not saved yet is still the
	/// channel's. Read in a fresh context (see `MultiRadioBackfill`'s fresh reads).
	static func keysOnRadios(container: ModelContainer) throws -> Set<String> {
		let context = ModelContext(container)
		var keys: Set<String> = []
		for radio in try UserRadios.myInfos(in: context) {
			let lora = radio.myInfoNode?.loRaConfig
			let primaryPSK = radio.channels.first { $0.index == 0 }?.psk
			for channel in radio.channels where channel.role != Int32(Channel.Role.disabled.rawValue) {
				if let saved = channel.channelKey {
					keys.insert(saved)
				}
				if let lora {
					keys.insert(channel.identityKey(primaryPSK: primaryPSK, usePreset: lora.usePreset, modemPreset: lora.modemPreset))
				}
			}
		}
		return keys
	}

	/// Every enabled channel on the user's radios, as saved, and on `radioNum`, which is connected
	/// and counts before its first connect since the update has finished (`UserRadios`).
	/// `loRaConfig` stands in for `radioNum`'s saved LoRa settings when a save hasn't reached the
	/// store yet. A radio whose channel set can't be read for sure yet (no primary channel) has
	/// none, as with `main`'s reconcile (`ChannelConversations.slots`). A radio without LoRa
	/// settings in the store (one only a merged backup knows may have none) has its channels with
	/// their saved keys (T462). `owner` stands in for `BackfillOwner` (`UserRadios`).
	static func radioSlots(container: ModelContainer, radioNum: Int64? = nil, loRaConfig: Config.LoRaConfig? = nil, owner: Int64? = nil) -> [RadioSlot] {
		let context = ModelContext(container)
		let counted = (try? UserRadios.nodeNums(in: context, owner: owner)) ?? []
		let radios = ((try? context.fetch(FetchDescriptor<MyInfoEntity>())) ?? []).filter {
			$0.myNodeNum != 0 && (counted.contains($0.myNodeNum) || $0.myNodeNum == radioNum)
		}
		var result: [RadioSlot] = []
		for radio in radios {
			let override = radio.myNodeNum == radioNum ? loRaConfig : nil
			let saved = radio.myInfoNode?.loRaConfig
			let usePreset = override?.usePreset ?? saved?.usePreset
			let modemPreset = override.map { Int32($0.modemPreset.rawValue) } ?? saved?.modemPreset ?? 0
			guard let usePreset else {
				result += savedSlots(of: radio)
				continue
			}
			guard let slots = ChannelConversations.slots(channels: radio.channels, usePreset: usePreset, modemPreset: modemPreset) else { continue }
			let keys = slotKeys(channels: radio.channels, usePreset: usePreset, modemPreset: modemPreset)
			for slot in slots {
				guard let key = keys[slot.index] else { continue }
				result.append(RadioSlot(radio: radio.myNodeNum, index: slot.index, token: slot.token, key: key))
			}
		}
		return result
	}

	/// The enabled slots of a radio without LoRa settings in the store, with their saved keys.
	/// `main`'s token is the channel's effective name with its own key. The saved key carries the
	/// effective name (the preset's for a blank name, worked out when it was saved), so the token
	/// is rebuilt from it; a keyless secondary's own key is empty in `main`'s token, as here.
	private static func savedSlots(of radio: MyInfoEntity) -> [RadioSlot] {
		let enabled = radio.channels.filter { $0.role != Int32(Channel.Role.disabled.rawValue) && (0..<8).contains($0.index) }
		guard enabled.contains(where: { $0.index == 0 }) else { return [] }
		var byIndex: [Int32: RadioSlot] = [:]
		for channel in enabled {
			guard let saved = channel.channelKey else { continue }
			let key = ChannelIdentity.currentKey(fromLegacy: saved) ?? saved
			let token = effectiveName(inKey: key).map { ChannelIdentity(name: $0, psk: channel.psk, usePreset: true, modemPreset: 0).token }
			byIndex[channel.index] = RadioSlot(radio: radio.myNodeNum, index: channel.index, token: token, key: key)
		}
		return byIndex.values.sorted { $0.index < $1.index }
	}

	/// `radioNum`'s slots as `main` reads them, and each slot's channel key, for settling by key
	/// when the caller's context can't give `main`'s slots yet (T462). Read as saved, in a fresh
	/// context: from the radio's channels and LoRa settings (`loRaConfig` stands in for a LoRa save
	/// that hasn't reached the store), else, with no LoRa settings saved (a radio only a merged
	/// backup knows may have none), from its saved keys, with `main`'s token rebuilt from each
	/// (`savedSlots`).
	/// Nil when the channel set can't be read for sure: no primary channel, or an enabled slot
	/// without a saved key that carries the channel's name.
	static func settleSlots(ofRadio radioNum: Int64, container: ModelContainer, loRaConfig: Config.LoRaConfig? = nil) -> (slots: [ChannelConversationSlot], keys: [Int32: String])? {
		guard radioNum != 0 else { return nil }
		let context = ModelContext(container)
		var descriptor = FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum })
		descriptor.fetchLimit = 1
		guard let radio = try? context.fetch(descriptor).first else { return nil }
		let saved = radio.myInfoNode?.loRaConfig
		if let usePreset = loRaConfig?.usePreset ?? saved?.usePreset {
			let modemPreset = loRaConfig.map { Int32($0.modemPreset.rawValue) } ?? saved?.modemPreset ?? 0
			guard let slots = ChannelConversations.slots(channels: radio.channels, usePreset: usePreset, modemPreset: modemPreset) else { return nil }
			return (slots, slotKeys(channels: radio.channels, usePreset: usePreset, modemPreset: modemPreset))
		}
		let enabled = Set(radio.channels.filter { $0.role != Int32(Channel.Role.disabled.rawValue) && (0..<8).contains($0.index) }.map(\.index))
		var slots: [ChannelConversationSlot] = []
		var keys: [Int32: String] = [:]
		for slot in savedSlots(of: radio) {
			guard let token = slot.token else { return nil }
			slots.append(ChannelConversationSlot(index: slot.index, token: token, name: name(ofKey: slot.key)))
			keys[slot.index] = slot.key
		}
		guard !slots.isEmpty, Set(keys.keys) == enabled else { return nil }
		return (slots, keys)
	}

	/// The effective name in a channel key in the current format; nil for anything else.
	private static func effectiveName(inKey key: String) -> String? {
		let fields = key.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
		guard fields.count == 3, fields[0] == ChannelIdentity.keyVersion, !fields[2].isEmpty else { return nil }
		return String(fields[2])
	}

	/// Each enabled slot's channel key, from the same channels and LoRa settings as `main`'s slots
	/// (`ChannelConversations.slots`).
	static func slotKeys(channels: [ChannelEntity], usePreset: Bool, modemPreset: Int32) -> [Int32: String] {
		let primaryPSK = channels.first { $0.index == 0 }?.psk
		var keys: [Int32: String] = [:]
		for channel in channels where channel.role != Int32(Channel.Role.disabled.rawValue) && (0..<8).contains(channel.index) {
			keys[channel.index] = channel.identityKey(primaryPSK: primaryPSK, usePreset: usePreset, modemPreset: modemPreset)
		}
		return keys
	}

	// MARK: - The Archived list

	/// The channels none of the user's radios has that still hold messages, by name. Empty with
	/// one radio, where `main`'s reconcile archives, and when the radios' channels can't be read.
	static func entries(in context: ModelContext) -> [Entry] {
		guard ChannelMessageQuery.isMultiRadio(in: context) else { return [] }
		do {
			return try entries(excluding: try keysOnRadios(container: context.container), in: context)
		} catch {
			Logger.data.error("💥 Could not list archived channels: \(error.localizedDescription, privacy: .public)")
			return []
		}
	}

	/// The keys of channel messages that aren't in `onRadios`. SwiftData has no distinct fetch, so
	/// it's one single-row fetch per key: each finds a message whose key isn't one already known.
	/// Rows without a key (the backfill hasn't reached them) and `main`'s archive (a negative slot)
	/// are left out, as are reactions alone. At most `limit` keys.
	///
	/// A predicate SQLite can't run aborts the app rather than throwing, so this one only uses
	/// forms the app already runs: `channelKey ?? ""` in it aborted the tests (T461).
	static func entries(excluding onRadios: Set<String>, in context: ModelContext, limit: Int = 64) throws -> [Entry] {
		// Optional elements, so the store compares the optional column itself, as
		// `MeshPackets.pruneMessageHistory` does (`??` has no SQL form).
		var known: [String?] = onRadios.map { $0 }
		var found: [Entry] = []
		while found.count < limit {
			let excluded = known
			// Composed from parts, as `ChannelMessageQuery` does; with nothing to exclude, no list.
			let outsideKnown = excluded.isEmpty
				? #Predicate<MessageEntity> { $0.channelKey != nil }
				: #Predicate<MessageEntity> { $0.channelKey != nil && !excluded.contains($0.channelKey) }
			var descriptor = FetchDescriptor<MessageEntity>(predicate: #Predicate<MessageEntity> {
				$0.channel >= 0 && $0.isEmoji == false && $0.systemEvent == 0 && outsideKnown.evaluate($0)
			})
			descriptor.fetchLimit = 1
			guard let key = try context.fetch(descriptor).first?.channelKey else { break }
			found.append(Entry(key: key))
			known.append(key)
		}
		return found.sorted {
			let order = $0.name.localizedStandardCompare($1.name)
			return order == .orderedSame ? $0.key < $1.key : order == .orderedAscending
		}
	}

	/// Stand-ins handed to the conversation screen, one per key, so a selection keeps its identity
	/// across list refreshes. Never inserted into a context, like `main`'s
	/// (`ChannelConversations.archivedChannel(for:)`).
	@MainActor private static var channels: [String: ChannelEntity] = [:]

	/// An unsaved channel carrying an archived channel's key and name. Its index is negative, so
	/// it reads as archived everywhere (`MessageDestination.isArchived`), and far below `main`'s
	/// archive keys, which count down from -1. Its conversation is the messages with its key
	/// (`ChannelMessageQuery`).
	@MainActor
	static func channel(for entry: Entry) -> ChannelEntity {
		if let channel = channels[entry.key] {
			return channel
		}
		let index = Int32.min + Int32(channels.count)
		let channel = ChannelEntity()
		channel.id = index
		channel.index = index
		channel.name = entry.name
		channel.channelKey = entry.key
		channel.role = Int32(Channel.Role.secondary.rawValue)
		channels[entry.key] = channel
		return channel
	}
}

// MARK: - Writes

extension MeshPackets {

	/// Moves `main`'s archived conversations back into their channel once one of the user's
	/// radios has it again (T461, owner's call 2026-11-29). With several radios `main`'s reconcile
	/// is off, so an archive from before the second radio would otherwise stay in the Archived
	/// list while its channel's conversation carried on without it. An archive is matched on
	/// `main`'s token, or on the channel key that an archive made going back to one radio holds
	/// instead (T462).
	///
	/// Each message goes to the slot its own radio has the channel in, else to the slot of the
	/// first radio that has it (`preferredRadio` first), with the channel's key, so every radio
	/// with the channel shows it. The radio it belongs to (`localNodeNum`) stays the one that
	/// received or sent it. Returns how many messages moved.
	@discardableResult
	func restoreArchivedConversations(slots: [ChannelArchive.RadioSlot], preferredRadio: Int64) -> Int {
		guard !invalidated, !slots.isEmpty else { return 0 }
		do {
			let archives = try modelContext.fetch(FetchDescriptor<ChannelConversationEntity>(predicate: #Predicate { $0.key < 0 }))
			guard !archives.isEmpty else { return 0 }
			let moved = try moveArchivesBack(archives, into: slots, preferredRadio: preferredRadio)
			guard modelContext.hasChanges else { return 0 }
			try modelContext.save()
			Logger.data.info("💬 Moved \(moved, privacy: .public) archived message(s) back into their channel")
			if moved > 0 {
				Task { @MainActor in
					NotificationCenter.default.post(name: .meshMessagesDidChange, object: nil)
				}
			}
			return moved
		} catch {
			modelContext.rollback()
			Logger.data.error("💥 Could not move archived conversations back: \(error.localizedDescription, privacy: .public)")
			return 0
		}
	}

	/// Moves the messages of each of `archives` whose channel one of `slots` has (by `main`'s
	/// token or by channel key) into that slot, and deletes its record. Each message goes to the
	/// slot its own radio has the channel in, else to the first one with it (`preferredRadio`
	/// first). Doesn't save. Returns how many messages moved.
	private func moveArchivesBack(_ archives: [ChannelConversationEntity], into slots: [ChannelArchive.RadioSlot], preferredRadio: Int64) throws -> Int {
		let ordered = slots.sorted {
			($0.radio == preferredRadio ? 0 : 1, $0.radio, $0.index) < ($1.radio == preferredRadio ? 0 : 1, $1.radio, $1.index)
		}
		var moved = 0
		for archive in archives where archive.key < 0 {
			let token = archive.token
			let matches = ordered.filter { $0.token == token || $0.key == token }
			guard let first = matches.first else { continue }
			let archiveKey = archive.key
			for message in try modelContext.fetch(FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.channel == archiveKey })) {
				let target = matches.first { $0.radio == message.localNodeNum } ?? first
				message.channel = target.index
				message.channelKey = target.key
				moved += 1
			}
			modelContext.delete(archive)
		}
		return moved
	}

	/// Deletes the conversation of a channel none of the user's radios has: every message with its
	/// key. Nothing goes when one of the radios has the channel again by now, since the messages
	/// are that channel's conversation then.
	func deleteArchivedChannel(key: String) {
		do {
			guard !(try ChannelArchive.keysOnRadios(container: modelContainer)).contains(key) else {
				Logger.data.info("💬 Not deleting an archived channel's messages: one of the radios has the channel again")
				return
			}
			let channelKey: String? = key
			let descriptor = FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.channelKey == channelKey && $0.channel >= 0 })
			// One by one, as deleteArchivedConversation does: messages have inverse relationships
			// that a batch delete has to nullify in the same save.
			for message in try modelContext.fetch(descriptor) {
				modelContext.delete(message)
			}
			try modelContext.save()
			Task { @MainActor in
				NotificationCenter.default.post(name: .meshMessagesDidChange, object: nil)
			}
		} catch {
			modelContext.rollback()
			Logger.data.error("💥 Could not delete an archived channel's messages: \(error.localizedDescription, privacy: .public)")
		}
	}
}

// MARK: - Back to one radio (T462)

extension MeshPackets {

	/// What `main`'s reconcile needs first with the store back to one radio, `radioNum` (T462).
	/// `slots` is its channel set as `main` reads it, `keys` each slot's channel key, from the same
	/// settings.
	///
	/// With `settleByKey` (the store's conversations were kept by key while it had several radios,
	/// `UserDefaults.channelConversationsKeptByKey`), `main`'s records still describe the slots
	/// from before the second radio, and messages are in whatever slot they were received in.
	/// Compared with today's slots, they would archive or move whole slots wrongly. So first:
	/// - each broadcast message and reaction with a key goes to the lowest slot with its key;
	/// - one whose key no slot has is archived as `main` archives, under a record whose token is
	///   the key (`main`'s token needs the channel's key, which isn't known any more), or under an
	///   archive of that key there is already;
	/// - an archive whose channel the radio has comes back into it;
	/// - the records are the radio's slots now.
	/// Messages without a key and direct messages stay where they are, as with `main`'s first
	/// reconcile.
	///
	/// Otherwise, an archive whose token is a key one of the slots has gets that slot's `main`
	/// token, so `main`'s reconcile brings it back like one of its own when the channel is added.
	///
	/// Returns the ids of the messages it archived; nil when it couldn't save, and then nothing
	/// changed.
	func prepareChannelConversations(radioNum: Int64, slots: [ChannelConversationSlot], keys: [Int32: String], settleByKey: Bool) -> [Int64]? {
		guard !invalidated else { return nil }
		// Pending writes first, so a failure here only rolls back its own changes.
		if modelContext.hasChanges {
			savePendingChanges(caller: "prepareChannelConversations")
		}
		do {
			var archivedMessageIDs: [Int64] = []
			if settleByKey {
				archivedMessageIDs = try settleConversationsByKey(radioNum: radioNum, slots: slots, keys: keys)
			} else {
				try matchKeyArchives(slots: slots, keys: keys)
			}
			guard modelContext.hasChanges else { return archivedMessageIDs }
			try modelContext.save()
			Task { @MainActor in
				NotificationCenter.default.post(name: .meshMessagesDidChange, object: nil)
			}
			return archivedMessageIDs
		} catch {
			modelContext.rollback()
			Logger.data.error("💥 Could not prepare channel conversations for one radio: \(error.localizedDescription, privacy: .public)")
			return nil
		}
	}

	/// The settling step of `prepareChannelConversations`. Doesn't save.
	private func settleConversationsByKey(radioNum: Int64, slots: [ChannelConversationSlot], keys: [Int32: String]) throws -> [Int64] {
		let records = try modelContext.fetch(FetchDescriptor<ChannelConversationEntity>())
		var slotForKey: [String: Int32] = [:]
		for slot in slots.sorted(by: { $0.index < $1.index }) {
			guard let key = keys[slot.index], slotForKey[key] == nil else { continue }
			slotForKey[key] = slot.index
		}

		// Broadcast messages and reactions with a key, outside the archive. toUser is checked in
		// Swift: a nil comparison on it in a #Predicate crashes.
		let keyed = try modelContext.fetch(FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.channel >= 0 && $0.channelKey != nil }))
			.filter { $0.toUser == nil && !$0.isSystemEvent }

		// A key no slot has goes under the newest archive of it there is (an earlier settle's),
		// else a new one. Archive keys count down below the lowest key, as `main`'s do.
		var archiveForKey: [String: Int32] = [:]
		for record in records.sorted(by: { $0.key < $1.key }) where record.key < 0 && archiveForKey[record.token] == nil {
			archiveForKey[record.token] = record.key
		}
		let gone = Set(keyed.compactMap(\.channelKey)).filter { slotForKey[$0] == nil && archiveForKey[$0] == nil }
		var nextArchiveKey = min(records.map(\.key).min() ?? 0, 0) - 1
		let now = Date.now
		for key in gone.sorted() {
			archiveForKey[key] = nextArchiveKey
			modelContext.insert(ChannelConversationEntity(key: nextArchiveKey, token: key, name: ChannelArchive.name(ofKey: key), archivedAt: now))
			nextArchiveKey -= 1
		}

		var moved = 0
		var archivedMessageIDs: [Int64] = []
		for message in keyed {
			guard let key = message.channelKey else { continue }
			if let index = slotForKey[key] {
				guard message.channel != index else { continue }
				message.channel = index
				moved += 1
			} else if let archiveKey = archiveForKey[key] {
				message.channel = archiveKey
				archivedMessageIDs.append(message.messageId)
			}
		}

		// Once the records are today's slots, `main`'s reconcile can't tell a channel that came
		// back, so an archive whose channel the radio has comes back here.
		let radioSlots = slots.compactMap { slot in
			keys[slot.index].map { ChannelArchive.RadioSlot(radio: radioNum, index: slot.index, token: slot.token, key: $0) }
		}
		let restored = try moveArchivesBack(records.filter { $0.key < 0 }, into: radioSlots, preferredRadio: radioNum)

		// The records are the radio's slots, updated in place where a key survives.
		var liveByKey: [Int32: ChannelConversationEntity] = [:]
		for record in records where record.key >= 0 {
			if liveByKey[record.key] == nil {
				liveByKey[record.key] = record
			} else {
				modelContext.delete(record)
			}
		}
		for slot in slots {
			if let record = liveByKey.removeValue(forKey: slot.index) {
				if record.token != slot.token { record.token = slot.token }
				if record.name != slot.name { record.name = slot.name }
				if record.archivedAt != nil { record.archivedAt = nil }
			} else {
				modelContext.insert(ChannelConversationEntity(key: slot.index, token: slot.token, name: slot.name))
			}
		}
		for record in liveByKey.values {
			modelContext.delete(record)
		}
		Logger.data.info("💬 Settled channel conversations by key for one radio: \(moved, privacy: .public) moved, \(archivedMessageIDs.count, privacy: .public) archived, \(restored, privacy: .public) back from the archive")
		return archivedMessageIDs
	}

	/// An archive whose token is the channel key of one of `slots` (one made by
	/// `settleConversationsByKey`) gets that slot's `main` token. With an archive of that token
	/// already, its messages join that one instead, so the channel's history isn't split. Doesn't
	/// save.
	private func matchKeyArchives(slots: [ChannelConversationSlot], keys: [Int32: String]) throws {
		var tokenForKey: [String: String] = [:]
		for slot in slots.sorted(by: { $0.index < $1.index }) {
			guard let key = keys[slot.index], tokenForKey[key] == nil else { continue }
			tokenForKey[key] = slot.token
		}
		guard !tokenForKey.isEmpty else { return }
		let archives = try modelContext.fetch(FetchDescriptor<ChannelConversationEntity>(
			predicate: #Predicate { $0.key < 0 },
			sortBy: [SortDescriptor(\.key)]
		))
		for archive in archives {
			guard let token = tokenForKey[archive.token] else { continue }
			if let existing = archives.first(where: { $0.token == token && $0.key != archive.key }) {
				let fromKey = archive.key
				let intoKey = existing.key
				for message in try modelContext.fetch(FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.channel == fromKey })) {
					message.channel = intoKey
				}
				modelContext.delete(archive)
			} else {
				archive.token = token
			}
		}
	}
}

// MARK: - Replies from notifications

extension ChannelConversations {

	/// `replyChannel(forMessageId:in:)` with several radios (T461): the slot that `viaRadio`, else
	/// the radio the message came in on, has the message's channel in now, found by its key.
	/// `main`'s reconcile, which moves a message along when its channel moves, is off then. Nil
	/// when that radio doesn't have the channel, which includes a channel none of the radios has
	/// (archived), so nothing goes out on whatever channel holds the old slot.
	static func replyChannel(forMessageId messageId: Int64, viaRadio: Int64?, in context: ModelContext) -> Int32? {
		guard let slot = replyChannel(forMessageId: messageId, in: context) else { return nil }
		guard ChannelMessageQuery.isMultiRadio(in: context) else { return slot }
		var descriptor = FetchDescriptor<MessageEntity>(predicate: #Predicate { $0.messageId == messageId })
		descriptor.fetchLimit = 1
		guard let message = try? context.fetch(descriptor).first, let key = message.channelKey,
			  let radio = viaRadio ?? message.localNodeNum else { return slot }
		let keys = IntentMessageConverters.channelKeys(ofRadio: radio, in: context)
		guard let index = keys.filter({ $0.value == key }).keys.min() else {
			Logger.services.info("💬 Not answering message \(messageId, privacy: .public) from a notification: \(radio.toHex(), privacy: .public) no longer has its channel")
			return nil
		}
		return index
	}
}
