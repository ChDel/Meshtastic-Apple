//
//  ChannelEntityExtension.swift
//  Meshtastic
//
//  Copyright(c) Garth Vander Houwen 11/7/22.
//
import Foundation
@preconcurrency import SwiftData
import MeshtasticProtobufs

extension ChannelEntity {
	/// The query for this channel's conversation. Feature 022: with more than one radio, the
	/// channel's messages are grouped by its key; with one, it's the slot query it always was.
	/// The key is read as saved: this object can be the main context's copy from before a preset
	/// change saved elsewhere. With one radio the query doesn't use the key, so it isn't read
	/// (review V24-3).
	///
	/// An archived conversation (a negative index) is on none of the user's radios: `main`'s
	/// archive (#2942) is the messages stored under its key, and a channel none of several radios
	/// has (`ChannelArchive`, T461) is the messages with its channel key.
	@MainActor
	func messageQuery(context: ModelContext) -> ChannelMessageQuery {
		guard self.index >= 0 else {
			return ChannelMessageQuery(channelIndex: self.index, channelKey: self.channelKey, radioNum: 0, multiRadio: self.channelKey != nil)
		}
		let radioNum = self.myInfoChannel?.myNodeNum ?? 0
		let multiRadio = ChannelMessageQuery.isMultiRadio(in: context)
		let saved = !multiRadio || radioNum == 0 ? nil : MultiRadioBackfill.storedChannelKeys(for: radioNum, container: context.container)[self.index]
		return ChannelMessageQuery(
			channelIndex: self.index,
			channelKey: saved ?? self.channelKey,
			radioNum: radioNum,
			multiRadio: multiRadio
		)
	}

	/// What a channel-list row shows: the newest message and the unread count, from one query
	/// (review V24-3: the row used to build it three times per render). The preview is the
	/// conversation's own newest message: by slot number alone, a radio that moved to LongTurbo
	/// previewed the LongFast message another radio sent (T382).
	@MainActor
	func listSummary(context: ModelContext) -> (latest: MessageEntity?, unread: Int) {
		let query = messageQuery(context: context)
		let batch = (try? ChannelMessageQuery.fetch(query.messages(), limit: 10, in: context)) ?? []
		let latest = batch.first { $0.toUser == nil }
		guard latest != nil else { return (nil, 0) }
		let candidates = (try? context.fetch(FetchDescriptor<MessageEntity>(predicate: query.unreadCandidates()))) ?? []
		return (latest, candidates.filter { $0.toUser == nil }.count)
	}

	/// True when deleting this channel's conversation also removes messages another of the
	/// user's radios shows: another radio has the same channel. A stray radio row from an older
	/// version isn't one of them (`UserRadios`, T462).
	@MainActor
	func sharesMessagesWithOtherRadios(context: ModelContext) -> Bool {
		let query = messageQuery(context: context)
		guard query.multiRadio, let key = query.channelKey else { return false }
		let radio = query.radioNum
		// As saved, like the query's own key.
		let saved = ModelContext(context.container)
		let radios = (try? UserRadios.nodeNums(in: saved)) ?? []
		let channels = (try? saved.fetch(FetchDescriptor<ChannelEntity>())) ?? []
		return channels.contains { channel in
			guard let other = channel.myInfoChannel?.myNodeNum, other != radio, radios.contains(other) else { return false }
			return channel.channelKey == key
		}
	}

	@MainActor
	func unreadMessages(context: ModelContext) -> Int {
		let query = messageQuery(context: context)
		let descriptor = FetchDescriptor<MessageEntity>(predicate: query.unreadCandidates())
		let messages = (try? context.fetch(descriptor)) ?? []
		return messages.filter { $0.toUser == nil }.count
	}

	@MainActor
	var unreadMessages: Int { unreadMessages(context: PersistenceController.shared.context) }

	var protoBuf: Channel {
		var channel = Channel()
		channel.index = self.index
		channel.settings.name = self.name ?? ""
		channel.settings.psk = self.psk ?? Data()
		channel.role = Channel.Role(rawValue: Int(self.role)) ?? Channel.Role.secondary
		channel.settings.moduleSettings.positionPrecision = UInt32(self.positionPrecision)
		channel.settings.moduleSettings.isMuted = self.mute
		return channel
	}

	/// Channel names reserved for module traffic (legacy remote admin, GPIO, serial, MQTT).
	/// Channels with these names carry module protocol data, so the Messages channel list
	/// hides them and the channel editor warns when one is entered.
	static let reservedModuleNames = ["admin", "gpio", "serial", "mqtt"]

	static func isReservedModuleName(_ name: String) -> Bool {
		reservedModuleNames.contains(name.lowercased())
	}
}
