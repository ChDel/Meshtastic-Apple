//
//  ShownRadio.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation
import os

/// The radio whose data the app shows (D-21). With one radio at a time the app works as on
/// `main`: after a switch from A to B it shows only what B has, although A's data stays in the
/// store. Every radio's data shows together only with several radios connected.
///
/// - one radio connected: that radio;
/// - none connected: the last one (`PreferredRadio`), as `main` shows the last radio's store;
/// - several connected: nil, every radio's data.
///
/// Read from any thread (`nodeNum`): the ingest and the queries both need it. Views observe
/// `shared` to redraw when it changes. Set by `AccessoryManager` (`updateShownRadio`).
final class ShownRadio: ObservableObject, @unchecked Sendable {
	static let shared = ShownRadio()

	private static let state = OSAllocatedUnfairLock<Int64?>(initialState: nil)

	/// Off until the app turns it on at launch: only the app's connections set the radio, not an
	/// `AccessoryManager` a test makes.
	@MainActor static var followsConnections = false

	/// For tests: the radio within one task, without touching the app-wide value other tests see.
	@TaskLocal static var override: Int64?? = .none

	/// The radio, nil for every radio's data.
	static var nodeNum: Int64? {
		if let override { return override }
		return state.withLock { $0 }
	}

	/// For views: the same value, published on the main actor.
	@MainActor @Published private(set) var radio: Int64?

	/// The radio for `connected` (the connected radios' node numbers) and `preferred` (the last
	/// radio connected, 0 for none).
	static func radio(connected: [Int64], preferred: Int64) -> Int64? {
		let known = Set(connected.filter { $0 != 0 })
		switch known.count {
		case 0: return preferred == 0 ? nil : preferred
		case 1: return known.first
		default: return nil
		}
	}

	/// Sets the radio. Returns true when it changed.
	@MainActor @discardableResult
	func set(_ nodeNum: Int64?) -> Bool {
		let changed = Self.state.withLock { current -> Bool in
			guard current != nodeNum else { return false }
			current = nodeNum
			return true
		}
		if radio != nodeNum { radio = nodeNum }
		return changed
	}
}
