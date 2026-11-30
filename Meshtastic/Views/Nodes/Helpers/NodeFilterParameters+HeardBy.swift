//
//  NodeFilterParameters+HeardBy.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import SwiftData
import SwiftUI

// MARK: - Heard-by filter (feature 022, T087)

extension NodeFilterParameters {

	/// Looks up the nodes the listed radio has heard (`listedRadio`), for
	/// `matches(…, heardByNodeNums:)`. Nil when the filter is off, or when the radio is no longer
	/// one of the user's radios, so a stale choice never empties the lists. Only assigned when it
	/// changed.
	func refreshHeardByNodeNums(in context: ModelContext) {
		let radio = Self.listedRadio(chosen: heardByRadio, in: context)
		let nodeNums = radio == 0 ? nil : Self.nodeNums(heardBy: radio, in: context)
		if nodeNums != heardByNodeNums {
			setHeardByNodeNums(nodeNums, radio: radio)
		}
	}

	/// The radio whose nodes the lists and the map show: with one radio shown and the store
	/// holding several of the user's radios (`UserRadios`, counting the shown one), that radio's
	/// (D-21), as `main` shows the connected radio's store. Otherwise the Heard By choice, 0 for
	/// every node. A store with one radio shows every node, as on `main`: nodes stored before
	/// feature 022 have no observation until the backfill runs, which it does once a second radio
	/// joins. A stray radio row from an older version doesn't make it several (T462). With one row
	/// or none it's one count.
	static func listedRadio(chosen: Int64, in context: ModelContext) -> Int64 {
		if let shown = ShownRadio.nodeNum, UserRadios.areSeveral(in: context, counting: shown) {
			return shown
		}
		return chosen
	}

	/// Every node `radioNum` has an observation of, plus the radio itself. Nil when `radioNum`
	/// isn't one of the user's radios (no `MyInfoEntity`).
	static func nodeNums(heardBy radioNum: Int64, in context: ModelContext) -> Set<Int64>? {
		let radioDescriptor = FetchDescriptor<MyInfoEntity>(predicate: #Predicate { $0.myNodeNum == radioNum })
		guard ((try? context.fetchCount(radioDescriptor)) ?? 0) > 0 else { return nil }
		var descriptor = FetchDescriptor<NodeObservationEntity>(predicate: #Predicate { $0.radioNum == radioNum })
		descriptor.propertiesToFetch = [\.nodeNum]
		var nodeNums = Set(((try? context.fetch(descriptor)) ?? []).map(\.nodeNum))
		nodeNums.insert(radioNum)
		return nodeNums
	}
}

/// Keeps `NodeFilterParameters.heardByNodeNums` current for a list or map: looked up when the
/// chosen or shown radio changes and every 15 s while the filter is on, as the radio hears more
/// nodes.
struct HeardByRefresh: ViewModifier {
	@Environment(\.modelContext) private var context
	@ObservedObject var filters: NodeFilterParameters
	@ObservedObject private var shownRadio = ShownRadio.shared

	func body(content: Content) -> some View {
		content.task(id: [filters.heardByRadio, shownRadio.radio ?? 0]) {
			while !Task.isCancelled {
				filters.refreshHeardByNodeNums(in: context)
				guard filters.heardByNodeNums != nil else { return }
				try? await Task.sleep(for: .seconds(15))
			}
		}
	}
}

extension View {
	func refreshesHeardBy(_ filters: NodeFilterParameters) -> some View {
		modifier(HeardByRefresh(filters: filters))
	}
}

/// "Heard By" picker for the node, map and contact filters. Only shown with several radios
/// connected: with one radio at a time the lists show that radio's nodes (D-21). It lists the
/// user's radios: a stray radio row from an older version isn't one (`UserRadios`, T462).
struct NodeHeardByFilterPicker: View {
	@EnvironmentObject var accessoryManager: AccessoryManager
	@Environment(\.modelContext) private var context
	@ObservedObject var filters: NodeFilterParameters
	@ObservedObject private var shownRadio = ShownRadio.shared
	@Query(sort: \MyInfoEntity.myNodeNum) private var radios: [MyInfoEntity]
	/// The user's radios (`UserRadios`), looked up by the picker's task rather than while it
	/// renders. It adds the radios only a merged backup knows, which have observations only.
	@State private var userRadios: Set<Int64> = []

	var body: some View {
		let stored = radios.map(\.myNodeNum).filter { $0 != 0 }
		let radioNums = radios.filter { isListed($0) }.map(\.myNodeNum)
		if radioNums.count > 1 && shownRadio.radio == nil {
			Picker(selection: $filters.heardByRadio) {
				Text("Any Radio").tag(Int64(0))
				ForEach(radioNums, id: \.self) { radioNum in
					Text(radioName(radioNum)).tag(radioNum)
				}
			} label: {
				Label("Heard By", systemImage: "antenna.radiowaves.left.and.right")
			}
			.listRowSeparator(.visible)
			.onAppear {
				// A radio the user has since removed would otherwise stay selected, unlisted.
				if filters.heardByRadio != 0 && !stored.contains(filters.heardByRadio) {
					filters.heardByRadio = 0
				}
			}
			.task(id: stored) {
				guard let found = try? UserRadios.nodeNums(in: context) else { return }
				userRadios = found
				// Nor a stray radio row chosen before it stopped being listed.
				let chosen = filters.heardByRadio
				if chosen != 0, !found.contains(chosen), accessoryManager.connectedSession(forRadio: chosen) == nil {
					filters.heardByRadio = 0
				}
			}
		}
	}

	/// One of the user's radios, without a fetch: connected with this version or now, or one
	/// `UserRadios` counts (a merged backup's radio, with observations).
	private func isListed(_ radio: MyInfoEntity) -> Bool {
		let num = radio.myNodeNum
		guard num != 0 else { return false }
		return radio.lastConnected != nil || userRadios.contains(num) || accessoryManager.connectedSession(forRadio: num) != nil
	}

	/// From the queried radios' relationships, not a fetch: this runs while the picker renders.
	private func radioName(_ radioNum: Int64) -> String {
		if let device = accessoryManager.connectedSession(forRadio: radioNum)?.device {
			return device.shortName ?? device.longName ?? device.name
		}
		let user = radios.first { $0.myNodeNum == radioNum }?.myInfoNode?.user
		return user?.longName ?? user?.shortName ?? radioNum.toHex()
	}
}
