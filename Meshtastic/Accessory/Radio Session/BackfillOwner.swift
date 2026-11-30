//
//  BackfillOwner.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation

/// The radio a store's rows from before feature 022 belong to, for the backfill that gives them
/// their radio columns (T193). Recorded at launch, before any connect can change the preferred
/// radio: a switch to another radio moves `PreferredRadio` before that radio connects, and the old
/// rows must still go to the radio they came from. Only while such rows wait for it
/// (`recordAtLaunch`, T462): `UserRadios` counts the owner as one of the user's radios, so a
/// preferred radio that never got data (its first connect failed) mustn't become it. A restore
/// records the restored backup's radio. Cleared once nothing is left to backfill, unless its radio
/// counts only as the owner and holds messages (`MeshPackets.keepsBackfillOwner`).
enum BackfillOwner {
	private static let nodeNumKey = "multiRadio.backfillOwnerNum"
	private static let peripheralIdKey = "multiRadio.backfillOwnerPeripheral"

	struct Radio: Equatable {
		let nodeNum: Int64
		let peripheralId: String
	}

	/// The recorded radio, or the preferred one when none is recorded.
	static func current(in store: UserDefaults = .standard) -> Radio {
		if let num = (store.object(forKey: nodeNumKey) as? NSNumber)?.int64Value, num != 0 {
			return Radio(nodeNum: num, peripheralId: store.string(forKey: peripheralIdKey) ?? "")
		}
		return Radio(nodeNum: PreferredRadio.nodeNum, peripheralId: PreferredRadio.peripheralId)
	}

	/// Records the preferred radio as the owner, unless one is recorded already.
	static func recordIfNeeded(in store: UserDefaults = .standard) {
		guard store.object(forKey: nodeNumKey) == nil, PreferredRadio.nodeNum != 0 else { return }
		store.set(NSNumber(value: PreferredRadio.nodeNum), forKey: nodeNumKey)
		store.set(PreferredRadio.peripheralId, forKey: peripheralIdKey)
	}

	/// Whether an owner is recorded.
	static func isRecorded(in store: UserDefaults = .standard) -> Bool {
		store.object(forKey: nodeNumKey) != nil
	}

	/// The recorded radio's number, 0 when none is recorded: the store's own radio as `UserRadios`
	/// counts it (T462). Not the preferred radio `current()` falls back to, which can be one whose
	/// first connect failed before it got any data.
	static func recordedNodeNum(in store: UserDefaults = .standard) -> Int64 {
		(store.object(forKey: nodeNumKey) as? NSNumber)?.int64Value ?? 0
	}

	/// At launch, holding the handshake gate after the store upgrade: records `preferred` (the
	/// preferred radio) as the owner, unless one is recorded already, and only when rows from
	/// before feature 022 wait for it (`rowsWaiting`, `MeshPackets.hasRowsForBackfillOwner`, T462).
	static func recordAtLaunch(
		rowsWaiting: Bool,
		preferred: Int64 = PreferredRadio.nodeNum,
		peripheralId: String = PreferredRadio.peripheralId,
		in store: UserDefaults = .standard
	) {
		guard rowsWaiting, !isRecorded(in: store) else { return }
		record(preferred, peripheralId: peripheralId, in: store)
	}

	/// Records `nodeNum` as the owner, in place of any recorded one: a restore replaced the store
	/// with that radio's backup, so its rows are that radio's (T462).
	static func record(_ nodeNum: Int64, peripheralId: String?, in store: UserDefaults = .standard) {
		guard nodeNum != 0 else { return }
		store.set(NSNumber(value: nodeNum), forKey: nodeNumKey)
		store.set(peripheralId ?? "", forKey: peripheralIdKey)
	}

	/// The store was renumbered (the 2.8 node number change): an owner recorded under the old
	/// number is the same radio under the new one (T213). Otherwise the backfill would credit the
	/// old rows to a number no radio has.
	static func renumber(from oldNum: Int64, to newNum: Int64, in store: UserDefaults = .standard) {
		guard (store.object(forKey: nodeNumKey) as? NSNumber)?.int64Value == oldNum else { return }
		store.set(NSNumber(value: newNum), forKey: nodeNumKey)
	}

	static func clear(in store: UserDefaults = .standard) {
		store.removeObject(forKey: nodeNumKey)
		store.removeObject(forKey: peripheralIdKey)
	}
}
