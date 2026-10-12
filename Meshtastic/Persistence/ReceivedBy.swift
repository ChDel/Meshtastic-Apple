//
//  ReceivedBy.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation
import SwiftData

/// The `receivedBy` column of rows stored once for several radios: messages, positions,
/// telemetry, PAX, waypoints and trace routes (D-21, T452). Each radio is written as
/// `",<node number>,"` with the commas shared, so `",1,2,"` is radios 1 and 2 and a query can
/// match one radio with `contains(token(radio))`. Empty means not known yet: rows from before
/// feature 021 until the backfill reaches them. Those show for every radio.
enum ReceivedBy {
	/// What a query matches for `radio`.
	static func token(_ radio: Int64) -> String {
		",\(radio),"
	}

	/// `value` with `radio` added, unchanged when it's there already or `radio` is 0.
	static func adding(_ radio: Int64, to value: String) -> String {
		guard radio != 0, !contains(radio, in: value) else { return value }
		return value.isEmpty ? token(radio) : value + "\(radio),"
	}

	static func contains(_ radio: Int64, in value: String) -> Bool {
		value.contains(token(radio))
	}

	/// The radios in `value`.
	static func radios(in value: String) -> [Int64] {
		value.split(separator: ",").compactMap { Int64($0) }
	}

	/// True when `value` is empty or names `radio`: the row shows for `radio`.
	static func shows(_ value: String, for radio: Int64) -> Bool {
		value.isEmpty || contains(radio, in: value)
	}

	/// True when no radio but `radio` received the row (or none is known).
	static func onlyBy(_ radio: Int64, _ value: String) -> Bool {
		radios(in: value).allSatisfy { $0 == radio }
	}

	/// `value` with radio `old` renamed `new` (the 2.8 node number change, `NodeRenumber`).
	static func renumbering(_ value: String, from old: Int64, to new: Int64) -> String {
		guard contains(old, in: value) else { return value }
		let radios = radios(in: value).map { $0 == old ? new : $0 }
		var result = ""
		for radio in radios { result = adding(radio, to: result) }
		return result
	}
}

// MARK: - Queries

/// Limits a query to the rows the shown radio received (`ShownRadio`, D-21), and rows not tagged
/// yet. With every radio shown (several connected) the query is returned as it is. Read when the
/// query is built, so a query built before a switch keeps its radio until it's built again.
enum ShownRows {
	static func positions(_ base: Predicate<PositionEntity>) -> Predicate<PositionEntity> {
		positions(base, radio: ShownRadio.nodeNum)
	}

	/// `base` limited to the rows `radio` received; `base` with nil.
	static func positions(_ base: Predicate<PositionEntity>, radio: Int64?) -> Predicate<PositionEntity> {
		guard let radio else { return base }
		let token = ReceivedBy.token(radio)
		return #Predicate<PositionEntity> { base.evaluate($0) && ($0.receivedBy == "" || $0.receivedBy.contains(token)) }
	}

	static func telemetry(_ base: Predicate<TelemetryEntity>) -> Predicate<TelemetryEntity> {
		guard let radio = ShownRadio.nodeNum else { return base }
		let token = ReceivedBy.token(radio)
		return #Predicate<TelemetryEntity> { base.evaluate($0) && ($0.receivedBy == "" || $0.receivedBy.contains(token)) }
	}

	static func pax(_ base: Predicate<PaxCounterEntity>) -> Predicate<PaxCounterEntity> {
		guard let radio = ShownRadio.nodeNum else { return base }
		let token = ReceivedBy.token(radio)
		return #Predicate<PaxCounterEntity> { base.evaluate($0) && ($0.receivedBy == "" || $0.receivedBy.contains(token)) }
	}

	static func waypoints(_ base: Predicate<WaypointEntity>) -> Predicate<WaypointEntity> {
		guard let radio = ShownRadio.nodeNum else { return base }
		let token = ReceivedBy.token(radio)
		return #Predicate<WaypointEntity> { base.evaluate($0) && ($0.receivedBy == "" || $0.receivedBy.contains(token)) }
	}

	static func traceRoutes(_ base: Predicate<TraceRouteEntity>) -> Predicate<TraceRouteEntity> {
		guard let radio = ShownRadio.nodeNum else { return base }
		let token = ReceivedBy.token(radio)
		return #Predicate<TraceRouteEntity> { base.evaluate($0) && ($0.receivedBy == "" || $0.receivedBy.contains(token)) }
	}

	static func messages(_ base: Predicate<MessageEntity>) -> Predicate<MessageEntity> {
		guard let radio = ShownRadio.nodeNum else { return base }
		let token = ReceivedBy.token(radio)
		return #Predicate<MessageEntity> { base.evaluate($0) && ($0.receivedBy == "" || $0.receivedBy.contains(token)) }
	}

	/// For rows already fetched: true when the shown radio received `receivedBy`.
	static func shows(_ receivedBy: String) -> Bool {
		guard let radio = ShownRadio.nodeNum else { return true }
		return ReceivedBy.shows(receivedBy, for: radio)
	}
}
