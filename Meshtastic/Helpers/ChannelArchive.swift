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
enum ChannelArchive {

	/// A channel none of the user's radios has, with messages under its key.
	struct Entry: Hashable, Sendable {
		let key: String

		/// The name in the key (`c3:<key digest>:<name>`): the name the channel had.
		var name: String {
			let fields = key.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
			return fields.count == 3 ? String(fields[2]) : key
		}
	}

	/// One channel on one of the user's radios: its slot, `main`'s token for it (what `main`'s
	/// archive records hold) and its channel key.
	struct RadioSlot: Equatable, Sendable {
		let radio: Int64
		let index: Int32
		let token: String
		let key: String
	}

	// MARK: - The channels on the user's radios

	/// Every channel key on the user's radios: every radio the app keeps, connected or not
	/// (owner, 2026-11-29), so a radio that's off doesn't archive its channels. Each channel's key
	/// as saved and as computed from the saved settings, as `IntentMessageConverters.channelKeys`
	/// does: a radio only a merged backup knows has no LoRa settings, and a key not saved yet is
	/// still the channel's. Read in a fresh context (see `MultiRadioBackfill`'s fresh reads).
	static func keysOnRadios(container: ModelContainer) throws -> Set<String> {
		let context = ModelContext(container)
		var keys: Set<String> = []
		for radio in try context.fetch(FetchDescriptor<MyInfoEntity>()) {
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

	/// Every enabled channel on the user's radios, as saved. `loRaConfig` stands in for
	/// `radioNum`'s saved LoRa settings when a save hasn't reached the store yet. A radio whose
	/// channel set can't be read for sure yet (no primary channel or no LoRa settings) has none,
	/// as with `main`'s reconcile (`ChannelConversations.slots`).
	static func radioSlots(container: ModelContainer, radioNum: Int64? = nil, loRaConfig: Config.LoRaConfig? = nil) -> [RadioSlot] {
		let context = ModelContext(container)
		let radios = (try? context.fetch(FetchDescriptor<MyInfoEntity>())) ?? []
		var result: [RadioSlot] = []
		for radio in radios where radio.myNodeNum != 0 {
			let override = radio.myNodeNum == radioNum ? loRaConfig : nil
			let saved = radio.myInfoNode?.loRaConfig
			let usePreset = override?.usePreset ?? saved?.usePreset
			let modemPreset = override.map { Int32($0.modemPreset.rawValue) } ?? saved?.modemPreset ?? 0
			guard let usePreset,
				  let slots = ChannelConversations.slots(channels: radio.channels, usePreset: usePreset, modemPreset: modemPreset) else { continue }
			let primaryPSK = radio.channels.first { $0.index == 0 }?.psk
			for slot in slots {
				guard let channel = radio.channels.first(where: { $0.index == slot.index }) else { continue }
				let key = channel.identityKey(primaryPSK: primaryPSK, usePreset: usePreset, modemPreset: modemPreset)
				result.append(RadioSlot(radio: radio.myNodeNum, index: slot.index, token: slot.token, key: key))
			}
		}
		return result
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
	/// list while its channel's conversation carried on without it.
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
			let ordered = slots.sorted {
				($0.radio == preferredRadio ? 0 : 1, $0.radio, $0.index) < ($1.radio == preferredRadio ? 0 : 1, $1.radio, $1.index)
			}
			var moved = 0
			for archive in archives {
				let matches = ordered.filter { $0.token == archive.token }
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
