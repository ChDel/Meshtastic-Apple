//
//  ChannelMessageQuery.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation
import SwiftData

/// Queries for one channel's conversation (feature 022, T083/T084).
///
/// A conversation belongs to its channel, not to the slot the channel sits in, as on `main`
/// (#2942). With one radio that's `main`'s query by slot: its reconcile moves a channel's messages
/// when the channel changes slot, and archives them when it leaves the radio. A slot number is
/// only meaningful on one radio, though: two radios can hold the same channel in different slots,
/// or different channels in the same slot. So with more than one radio (`multiRadio`) and a known
/// `channelKey`, the conversation is every message with that key, whichever radio heard it, plus
/// this radio's rows in the slot the backfill hasn't keyed yet. Without a key yet, it's this
/// radio's messages in this slot. With one radio shown (`ShownRadio`, D-21) a conversation holds
/// only the rows that radio received. Messages `main`'s reconcile archived (a negative slot) are
/// in the Archived list, not in a channel that has their key again, until `ChannelArchive` moves
/// them back.
///
/// A negative `channelIndex` is an archived conversation, on none of the user's radios, so no
/// radio or shown radio scopes it: `main`'s archive (no key) is the rows stored under its key, and
/// a channel none of several radios has (`ChannelArchive`, with its key) is the rows with its key.
///
/// Channel-change rows from earlier builds (`MessageEntity.SystemEvent`) are left out until the
/// backfill removes them.
struct ChannelMessageQuery {
	let channelIndex: Int32
	let channelKey: String?
	/// The radio whose channel list this channel is from.
	let radioNum: Int64
	let multiRadio: Bool

	/// Rows with the channel key `key`, outside `main`'s archive.
	private static func withKey(_ key: String) -> Predicate<MessageEntity> {
		let key: String? = key
		return #Predicate<MessageEntity> { $0.channelKey == key && $0.channel >= 0 }
	}

	/// An archived conversation's rows, nil for a channel on a radio.
	private var archive: Predicate<MessageEntity>? {
		guard channelIndex < 0 else { return nil }
		guard let key = channelKey else {
			let channelIndex = channelIndex
			return #Predicate<MessageEntity> { $0.channel == channelIndex }
		}
		return Self.withKey(key)
	}

	/// This radio's rows in the slot that have no key yet (the backfill hasn't reached them).
	private func unkeyedInSlot() -> Predicate<MessageEntity> {
		let channelIndex = channelIndex
		let radioNum = radioNum
		return #Predicate<MessageEntity> {
			$0.channelKey == nil && $0.channel == channelIndex && ($0.localNodeNum ?? radioNum) == radioNum
		}
	}

	/// The channel's messages, or only its unread ones.
	func messages(unreadOnly: Bool = false) -> Predicate<MessageEntity> {
		let channelIndex = channelIndex
		let radioNum = radioNum
		if let archive {
			let base = #Predicate<MessageEntity> {
				$0.toUser == nil && $0.isEmoji == false && $0.systemEvent == 0 && (!unreadOnly || $0.read == false)
			}
			return #Predicate<MessageEntity> { archive.evaluate($0) && base.evaluate($0) }
		}
		guard multiRadio else {
			return #Predicate<MessageEntity> {
				$0.channel == channelIndex && $0.toUser == nil && $0.isEmoji == false && $0.systemEvent == 0
				&& (!unreadOnly || $0.read == false)
			}
		}
		guard let key = channelKey else {
			return ShownRows.messages(#Predicate<MessageEntity> {
				$0.channel == channelIndex && ($0.localNodeNum ?? radioNum) == radioNum
				&& $0.toUser == nil && $0.isEmoji == false && $0.systemEvent == 0 && (!unreadOnly || $0.read == false)
			})
		}
		// Composed from parts: as one expression it's too much for the type checker.
		let base = #Predicate<MessageEntity> {
			$0.toUser == nil && $0.isEmoji == false && $0.systemEvent == 0 && (!unreadOnly || $0.read == false)
		}
		let byKey = Self.withKey(key)
		let unkeyed = unkeyedInSlot()
		return ShownRows.messages(#Predicate<MessageEntity> {
			base.evaluate($0) && (byKey.evaluate($0) || unkeyed.evaluate($0))
		})
	}

	/// Reactions to `messageIDs`. Grouped by key, a reaction can arrive through another radio in
	/// another slot, so the slot isn't part of the match.
	func tapbacks(to messageIDs: [Int64]) -> Predicate<MessageEntity> {
		let channelIndex = channelIndex
		let radioNum = radioNum
		if let archive {
			return #Predicate<MessageEntity> { message in
				archive.evaluate(message)
				&& message.isEmoji == true
				&& messageIDs.contains(message.replyID)
			}
		}
		guard multiRadio else {
			return #Predicate<MessageEntity> { message in
				message.channel == channelIndex
				&& message.isEmoji == true
				&& messageIDs.contains(message.replyID)
			}
		}
		guard channelKey != nil else {
			return ShownRows.messages(#Predicate<MessageEntity> { message in
				message.channel == channelIndex
				&& (message.localNodeNum ?? radioNum) == radioNum
				&& message.isEmoji == true
				&& messageIDs.contains(message.replyID)
			})
		}
		return ShownRows.messages(#Predicate<MessageEntity> { message in
			message.toUser == nil
			&& message.isEmoji == true
			&& messageIDs.contains(message.replyID)
		})
	}

	/// Unread messages on the channel, without the `toUser == nil` test, which the badge counts do
	/// in Swift (see `MyInfoEntity.unreadMessages` for why).
	func unreadCandidates() -> Predicate<MessageEntity> {
		let channelIndex = channelIndex
		let radioNum = radioNum
		if let archive {
			return #Predicate<MessageEntity> { archive.evaluate($0) && $0.isEmoji == false && $0.read == false }
		}
		guard multiRadio else {
			return #Predicate<MessageEntity> { msg in
				msg.channel == channelIndex && msg.isEmoji == false && msg.read == false
			}
		}
		guard let key = channelKey else {
			return ShownRows.messages(#Predicate<MessageEntity> { msg in
				msg.channel == channelIndex && (msg.localNodeNum ?? radioNum) == radioNum
				&& msg.isEmoji == false && msg.read == false
			})
		}
		// Change rows were stored read, so they never count here.
		let base = #Predicate<MessageEntity> { $0.isEmoji == false && $0.read == false }
		let byKey = Self.withKey(key)
		let unkeyed = unkeyedInSlot()
		return ShownRows.messages(#Predicate<MessageEntity> {
			base.evaluate($0) && (byKey.evaluate($0) || unkeyed.evaluate($0))
		})
	}

	/// True when the store knows more than one of the user's radios (`UserRadios`): a stray radio
	/// row from an older version doesn't count (T462).
	static func isMultiRadio(in context: ModelContext) -> Bool {
		UserRadios.areSeveral(in: context)
	}

	/// Newest first, then by id.
	static func fetch(_ predicate: Predicate<MessageEntity>, limit: Int?, in context: ModelContext) throws -> [MessageEntity] {
		var descriptor = FetchDescriptor<MessageEntity>(
			predicate: predicate,
			sortBy: [
				SortDescriptor(\MessageEntity.messageTimestamp, order: .reverse),
				SortDescriptor(\MessageEntity.messageId, order: .reverse)
			]
		)
		if let limit {
			descriptor.fetchLimit = limit
		}
		return try context.fetch(descriptor)
	}

	/// Of `radios` (in order), the ones that have the channel `key`, each with its slot for it.
	/// Computed from what's saved: `context` may be the main context, whose LoRa settings can
	/// predate a preset change, and then offered a radio that's on another mesh now.
	static func slots(for key: String, among radios: [Int64], in context: ModelContext) -> [ChannelSlot] {
		radios.compactMap { radio in
			let keys = MultiRadioBackfill.computedChannelKeys(for: radio, container: context.container)
			guard let index = keys.filter({ $0.value == key }).keys.min() else { return nil }
			return ChannelSlot(radio: radio, index: index)
		}
	}
}

/// One radio's slot for a channel.
struct ChannelSlot: Hashable {
	let radio: Int64
	let index: Int32
}
