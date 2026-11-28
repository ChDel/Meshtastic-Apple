//
//  MessageEntity.swift
//  Meshtastic
//
//  SwiftData model for messages.
//

import Foundation
import SwiftData

@Model
final class MessageEntity {
	var ackError: Int32 = 0
	var ackSNR: Float = 0.0
	var ackTimestamp: Int32 = 0
	var admin: Bool = false
	var adminDescription: String?
	var channel: Int32 = 0
	var isEmoji: Bool = false
	/// The mesh packet id. Only unique per sender, so uniqueness lives on `messageKey`
	/// (feature 022); replies and tapbacks still refer to messages by this id.
	var messageId: Int64 = 0
	var messagePayload: String? = ""
	var messagePayloadMarkdown: String?
	var messagePayloadTranslated: String?
	var messagePayloadTranslatedMarkdown: String?
	var messageTimestamp: Int32 = 0
	var pkiEncrypted: Bool = false
	var portNum: Int32 = 0
	var publicKey: Data?
	var read: Bool = false
	var realACK: Bool = false
	var receivedACK: Bool = false
	var relayNode: Int64 = 0
	var relays: Int16 = 0
	var replyID: Int64 = 0
	var rssi: Int32 = 0
	var showTranslatedMessage: Bool = false
	var snr: Float = 0.0
	/// True when the radio verified this received broadcast's XEdDSA signature (MeshPacket.xeddsa_signed, field 22).
	/// Firmware only ever sets this on broadcasts — never on DMs — so it can be trusted on its own.
	var xeddsaSigned: Bool = false

	// MARK: Multi-radio (feature 022)
	// Optional: rows stored before these existed have nil until the backfill reaches them, and
	// every reader must cope with that.

	/// Sender's node number, flat so queries don't join through `fromUser`.
	var fromNum: Int64?
	/// Recipient's node number (the broadcast address for channel messages).
	var toNum: Int64?
	/// Node number of the local radio this message belongs to: the radio that received it, or the
	/// one it was sent through. Scopes direct messages to the radio in the conversation.
	var localNodeNum: Int64?
	/// The local radios that received this message or sent it (`ReceivedBy`, D-21). A channel
	/// message heard by several radios is stored once; with one radio at a time the channel shows
	/// only that radio's. Empty when not known yet, which shows for every radio.
	var receivedBy: String = ""
	/// The channel's key (`ChannelIdentity.key`), so channel messages group across radios whose
	/// slot indexes differ. Nil for direct messages.
	var channelKey: String?
	/// `"\(fromNum):\(messageId)"`: a packet id is only unique per sender. Set on every insert
	/// (ingest and send), so a sent message and its mesh echo merge on it. Nil on rows the
	/// backfill hasn't reached yet; SQLite allows any number of NULLs under the unique index.
	@Attribute(.unique) var messageKey: String?
	/// A `SystemEvent` raw value. 0 is a real message; anything else is a row an earlier build
	/// wrote into a conversation itself (T377). None are written now; the backfill removes them.
	var systemEvent: Int32 = 0
	/// For a `.channelChanged` row: the channel's key before the change. No longer written.
	var previousChannelKey: String?

	var fromUser: UserEntity?
	var toUser: UserEntity?

	init() {}

	static func key(fromNum: Int64, messageId: Int64) -> String {
		"\(fromNum):\(messageId)"
	}

	/// Rows earlier builds wrote into a conversation themselves (T377).
	enum SystemEvent: Int32 {
		/// One of the user's radios moved a channel slot to a different channel. A conversation
		/// follows its channel now, as on `main` (#2942), so these are removed
		/// (`MultiRadioBackfill.removeChangeRows`).
		case channelChanged = 1
	}

	/// True for a row an earlier build wrote itself rather than a message sent or received.
	var isSystemEvent: Bool { systemEvent != 0 }
}

extension MessageEntity {
	/// The row's identity in a message list: its `messageKey` (sender and packet id), or, for a row
	/// the backfill hasn't keyed yet, the same key worked out from the row. Two senders' messages
	/// that share a packet id are two rows; a sent message and its mesh echo are one (review V55-1).
	var listID: String {
		messageKey ?? Self.key(fromNum: fromNum ?? fromUser?.num ?? 0, messageId: messageId)
	}

	/// Drops later occurrences of a repeated `listID`, preserving order.
	///
	/// Uniqueness (`messageKey`) is enforced per save: a sent message (main context) and its mesh
	/// echo (ingest actor) can coexist briefly before the constraint merges them. The message lists
	/// key their `ForEach` on `listID`, and handing SwiftUI duplicate ids corrupts the List's
	/// collection-view batch update, which crashes. First occurrence wins: in the lists'
	/// chronological order that's the row the user already sees.
	static func deduplicatedByListID(_ messages: [MessageEntity]) -> [MessageEntity] {
		var seen = Set<String>()
		seen.reserveCapacity(messages.count)
		return messages.filter { seen.insert($0.listID).inserted }
	}
}
