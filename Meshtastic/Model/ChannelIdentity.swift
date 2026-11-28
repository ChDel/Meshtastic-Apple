//
//  ChannelIdentity.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import CryptoKit
import Foundation
import MeshtasticProtobufs

/// Feature 021: a channel's key, which groups its messages across the user's radios, whose slot
/// numbers for it differ. It is the channel as `main` identifies it (`ChannelIdentity`, #2942):
/// its effective name and its effective key, written so it can be stored and compared, as
/// `c3:<key digest>:<name>`. As on `main`, the region and the other LoRa settings aren't part of
/// it: a blank name takes the preset's name, so a preset change makes it another channel, and a
/// region change doesn't.
///
/// One rule is added to `ChannelIdentity(name:psk:usePreset:modemPreset:)`: a secondary channel
/// without a key uses the primary channel's, as the firmware does (`Channels::getKey`), so two
/// radios' keyless secondaries under different primary keys stay different channels.
///
/// Holds a short digest of the key, not the key itself, so it can be logged and indexed
/// without spreading the channel secret around.
extension ChannelIdentity {
	/// Prefix that versions the key format, so a change can be told apart in stored data. Earlier
	/// builds wrote `c1:<key digest>:<name>` and `c2:<mesh>:<key digest>:<name>` (T379), which
	/// `currentKey(fromLegacy:)` converts.
	static let keyVersion = "c3"

	/// A stable key for grouping: equal for any two channel slots that are the same channel.
	static func key(name: String?, psk: Data?, isSecondary: Bool, primaryPSK: Data? = nil, usePreset: Bool, modemPreset: Int32) -> String {
		let ownKey = psk ?? Data()
		let usedKey = isSecondary && ownKey.isEmpty ? primaryPSK : ownKey
		let identity = ChannelIdentity(name: name, psk: usedKey, usePreset: usePreset, modemPreset: modemPreset)
		return [keyVersion, digest(of: identity.psk), identity.name].joined(separator: ":")
	}

	/// The current key for one stored in an earlier format; nil for any other. The formats share
	/// the key digest and the name, so it's a rewrite: `c2` loses its mesh.
	static func currentKey(fromLegacy key: String) -> String? {
		if key.hasPrefix("c1:") {
			return "\(keyVersion):\(key.dropFirst(3))"
		}
		guard key.hasPrefix("c2:") else { return nil }
		let fields = key.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
		return "\(keyVersion):\(fields.count == 3 ? fields[2] : key.dropFirst(3))"
	}

	/// True for a key stored in an earlier format.
	static func isLegacy(_ key: String) -> Bool {
		currentKey(fromLegacy: key) != nil
	}

	private static func digest(of channelKey: Data) -> String {
		guard !channelKey.isEmpty else { return "open" }
		return SHA256.hash(data: channelKey).prefix(8).map { String(format: "%02x", $0) }.joined()
	}
}

extension ChannelEntity {
	/// This slot's channel key (`ChannelIdentity.key`). The LoRa settings come from the radio the
	/// channel belongs to, and `primaryPSK` is that radio's primary channel key, which a
	/// secondary without one uses.
	func identityKey(primaryPSK: Data?, usePreset: Bool, modemPreset: Int32) -> String {
		ChannelIdentity.key(
			name: name,
			psk: psk,
			isSecondary: role == Int32(Channel.Role.secondary.rawValue),
			primaryPSK: primaryPSK,
			usePreset: usePreset,
			modemPreset: modemPreset
		)
	}
}
