//
//  OfflineRadioRow.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import SwiftUI

/// One of the user's radios that's off (feature 022, W-02): on its window's Connect tab, and in
/// the Mac's Connect window, which can also open its window. Connect connects it as picking it
/// from the radios found does, through whichever of its devices discovery sees (W-03); Remove
/// Radio asks first, through the list's confirmation (`askToRemoveRadio`).
struct OfflineRadioRow: View {
	@EnvironmentObject private var accessoryManager: AccessoryManager
	@EnvironmentObject private var router: Router
	@Environment(\.windowRadio) private var windowRadio
	@Environment(\.selectWindowRadio) private var selectWindowRadio
	@Environment(\.askToRemoveRadio) private var askToRemoveRadio
	let radio: OfflineRadio
	@Binding var isSwitchingRadio: Bool
	/// Opens its window (the Mac's Connect window); also once Connect connects it.
	var open: (() -> Void)?
	/// Why Connect failed, for the list to show: this row goes away as the connect starts, so it
	/// can't show it itself (review V27, minor 2). Nil where the window shows its radio's error
	/// already (`linkStatus(for:)`'s last error, on the Connect tab).
	var connectFailed: ((String) -> Void)?
	@State private var isStartingConnect = false

	/// Whichever of its devices discovery lists now or is saved, the one it's listed by first
	/// (W-03).
	private var listedDevice: Device? {
		accessoryManager.connectTarget(for: radio)
	}

	/// The device Connect connects: a listed one, else its Bluetooth peripheral, which connects
	/// once the radio is in range (T472).
	private var device: Device? {
		listedDevice ?? accessoryManager.bluetoothTarget(for: radio)
	}

	private var isAtRadioLimit: Bool {
		accessoryManager.connectedRadioCount > 0 && !accessoryManager.canConnectAnotherRadio
	}

	/// What it's doing now (T472): no Reconnecting… while nothing is being tried.
	private var status: Text {
		switch accessoryManager.status(of: radio) {
		case .notSeenYet:
			return Text("Not seen yet")
		case .couldNotConnect(let reason):
			return Text("Couldn't connect: \(reason)", comment: "An off radio's row: its last connect failed, and why")
		case .notConnected:
			return device == nil ? Text("Not connected · Looking for it…") : Text("Not connected")
		}
	}

	var body: some View {
		HStack(spacing: 12) {
			Image(systemName: "antenna.radiowaves.left.and.right.slash")
				.font(.title2)
				.foregroundStyle(.secondary)
				.accessibilityHidden(true)
			VStack(alignment: .leading, spacing: 2) {
				Text(radio.name)
					.font(.headline)
				HStack(spacing: 6) {
					if let device {
						TransportIcon(transportType: device.transportType)
					}
					status
						.font(.caption)
						.foregroundStyle(.secondary)
						.lineLimit(2)
				}
			}
			Spacer()
			// Borderless, so each is its own click target in a list row.
			if let open {
				Button("Open", action: open)
					.buttonStyle(.borderless)
					.accessibilityLabel(Text("Open \(radio.name)"))
			}
			Button("Connect", action: connect)
				.buttonStyle(.borderless)
				.disabled(device == nil || isStartingConnect || isAtRadioLimit)
				.accessibilityLabel(Text("Connect \(radio.name)"))
			if let askToRemoveRadio, accessoryManager.canRemoveRadio(radio.nodeNum) {
				Button("Remove", role: .destructive) {
					askToRemoveRadio(RadioToRemove(nodeNum: radio.nodeNum, name: radio.name))
				}
				.buttonStyle(.borderless)
				.accessibilityLabel(Text("Remove \(radio.name)"))
			}
		}
		.padding(.vertical, 4)
	}

	private func connect() {
		guard let device else { return }
		// Not listed: reached by its peripheral id, given up after a while (T472).
		let connectTimeout = listedDevice == nil ? AccessoryManager.additionalReconnectTimeout : nil
		isStartingConnect = true
		Task {
			defer { isStartingConnect = false }
			do {
				try await accessoryManager.connectPickedRadio(device, radioNum: radio.nodeNum, connectTimeout: connectTimeout, isSwitchingRadio: $isSwitchingRadio, router: router, windowRadio: windowRadio, selectWindowRadio: selectWindowRadio)
				if accessoryManager.isRadioConnected(device.id) {
					open?()
				}
			} catch {
				connectFailed?(error.localizedDescription)
			}
		}
	}
}
