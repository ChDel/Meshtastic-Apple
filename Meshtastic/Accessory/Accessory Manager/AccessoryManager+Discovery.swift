//
//  AccessoryManager+Discovery.swift
//  Meshtastic
//
//  Created by Jake Bordens on 7/23/25.
//

import Foundation
import OSLog

extension AccessoryManager {

	private func discoverAllDevices() -> AsyncStream<DiscoveryEvent> {
		AsyncStream { continuation in
			let tasks = transports.map { transport in
				Task {
					Logger.transport.info("🔎 [Discovery] Discovery stream started for transport \(String(describing: transport.type), privacy: .public)")
					for await event in await transport.discoverDevices() {
						continuation.yield(event)
					}
					Logger.transport.info("🔎 [Discovery] Discovery stream closed for transport \(String(describing: transport.type), privacy: .public)")
				}
			}
			continuation.onTermination = { _ in 
				Logger.transport.info("🔎 [Discovery] Cancelling discovery for all transports.")
				tasks.forEach { $0.cancel() }
			}
		}
	}

	func startDiscovery() {
		if discoveryTask != nil {
			Logger.transport.debug("🔎 [Discovery] Existing discovery task is active.")
			return
		}
		if otaInProgress { return }
		// Feature 022: discovery also runs while radios are connected, to add another one.
		// The connection state then stays as it is.
		if activeConnection == nil {
			updateState(.discovering)
			// No first radio: the remembered radios come back as they're seen, as at launch. Not
			// after the user's Disconnect, also while a radio stands in for the radio disconnected
			// (T469), nor during a switch or an update, when nothing connects on its own.
			if !preferredRadioDisconnectedByUser, !isSwitchingDevices, !otaInProgress {
				Task { await awaitRememberedRadios() }
			}
		}

		discoveryTask = Task { @MainActor in
			for await event in self.discoverAllDevices() {
				do {
					try Task.checkCancellation()
					switch event {
					case .deviceFound(let newDevice), .deviceUpdated(let newDevice):
						// Update existing device or add new
						if let index = self.devices.firstIndex(where: { $0.id == newDevice.id }) {
							// This device already exists.
							var existing = self.devices[index]
							existing.name = newDevice.name
							existing.transportType = newDevice.transportType
							existing.identifier = newDevice.identifier
							existing.connectionState = newDevice.connectionState
							existing.rssi = newDevice.rssi
							self.devices[index] = existing
						} else {
							// This is a new device, add it to our list if we are in the foreground
							if !(self.isInBackground) {
								self.devices.append(newDevice)
							} else {
								Logger.transport.debug("🔎 [Discovery] Found a new device but not in the foreground, not adding to our list: peripheral \(newDevice.name)")
							}
						}
						
						// Never auto-connect while a device switch is mid-flight: the switch's own
						// connect must be the only one running, or its database clear/restore
						// races a second node dump (nodes bleeding between radios).
						if self.shouldAutomaticallyConnectToPreferredPeripheralAfterError, !userRequestedConnectionCancellation,
						   !self.autoReconnectSuspendedForSession,
						   !self.isSwitchingDevices,
						   UserDefaults.autoconnectOnDiscovery, PreferredRadio.peripheralId == newDevice.id.uuidString {
							Logger.transport.debug("🔎 [Discovery] Found preferred peripheral \(newDevice.name)")
							self.connectToPreferredDevice(device: newDevice)
						} else {
							self.logPreferredCheckFailure(newDevice.id)
						}
						self.logUnknownDevice(newDevice)
						
						// Update the list of discovered devices on the main thread for presentation
						// in the user interface
						self.devices = devices.sorted { $0.name < $1.name }

						// Feature 022 (T156): kept after discovery stops, so a remembered TCP radio found by
						// Bonjour can still be connected.
						self.recentlyDiscoveredDevices[newDevice.id] = newDevice
						self.radioSeen(newDevice.id)
						self.logSighting(newDevice.id)
						
					case .deviceLost(let deviceId):
						devices = devices.filter { $0.id != deviceId }
						recentlyDiscoveredDevices.removeValue(forKey: deviceId)
						shownDiscoveryRssi.removeValue(forKey: deviceId)
					
					case .deviceReportedRssi(let deviceId, let newRssi):
						// Seen advertising: a radio waiting to come back connects now.
						radioSeen(deviceId)
						logSighting(deviceId)
						let now = ContinuousClock.now
						guard Self.showsDiscoveryRssi(newRssi, at: now, after: shownDiscoveryRssi[deviceId]) else { break }
						shownDiscoveryRssi[deviceId] = ShownRssi(rssi: newRssi, at: now)
						updateDevice(deviceId: deviceId, key: \.rssi, value: newRssi)
					}
				} catch {
					break
				}
			}
		}
	}

	/// An RSSI discovery showed for a radio, and when.
	struct ShownRssi: Equatable, Sendable {
		let rssi: Int
		let at: ContinuousClock.Instant
	}

	/// How far a radio's RSSI must move, or how long must pass, before discovery shows a new
	/// value (review V39). Scanning reports every advertisement, several a second per radio, and
	/// each write to `devices` redraws every view that observes the manager, in every window.
	/// A move shows after `discoveryRssiMinInterval` at the soonest: a weak, distant radio's RSSI
	/// often swings by the step between advertisements (review V40-3).
	nonisolated static let discoveryRssiStep = 5
	nonisolated static let discoveryRssiMinInterval: Duration = .seconds(2)
	nonisolated static let discoveryRssiInterval: Duration = .seconds(5)

	/// Whether a sighting's RSSI is worth showing, `last` being the one shown before.
	nonisolated static func showsDiscoveryRssi(_ rssi: Int, at now: ContinuousClock.Instant, after last: ShownRssi?) -> Bool {
		guard let last else { return true }
		let elapsed = now - last.at
		return elapsed >= discoveryRssiInterval
			|| (elapsed >= discoveryRssiMinInterval && abs(rssi - last.rssi) >= discoveryRssiStep)
	}

	/// Stops discovery once nothing needs it (reviews V39, V40-2): no Connect screen shows, a radio
	/// is connected, and no radio waits for discovery to bring it back: the first radio
	/// (`awaitsFirstRadio`), or another that dropped or is remembered (review V45-2, V45-3). With
	/// no radio connected it goes on, as on `main`.
	func stopDiscoveryWhenUnneeded() {
		guard connectScreens.isEmpty, connectedRadioCount > 0, !awaitsFirstRadio, additionalRadioReconnects.isEmpty else { return }
		stopDiscovery()
	}

	/// The first radio is away and discovery would connect it when it sees it (the auto-connect of
	/// the preferred radio above, `connectToPreferredDevice`): after a drop, not after the user's
	/// Disconnect, and not when the preferred radio is connected alongside, as it is after
	/// Disconnect on the first radio (review V42-1), also on another device it's known by (W-03).
	/// A connect of it that's failing still counts as away: its teardown checks this while the
	/// attempt is registered (review V43-1).
	var awaitsFirstRadio: Bool {
		guard !isConnected, !isPreferredRadioConnectedAlongside, let preferredId = UUID(uuidString: PreferredRadio.peripheralId) else { return false }
		return additionalRadios[preferredId] == nil && UserDefaults.autoconnectOnDiscovery
			&& shouldAutomaticallyConnectToPreferredPeripheralAfterError && !preferredRadioDisconnectedByUser
			&& !autoReconnectSuspendedForSession && !reconnectSuspendedRadios.contains(preferredId)
	}

	/// The preferred radio is connected alongside, on its own device or another it's known by: over
	/// Bluetooth while its serial port is back, say (W-03). Discovery doesn't connect it as the
	/// first radio then, which would connect it twice: a link that connects as the first radio
	/// isn't checked for being a second one (T154 is for a radio joining alongside).
	var isPreferredRadioConnectedAlongside: Bool {
		let preferredNum = PreferredRadio.nodeNum
		return preferredNum != 0 && additionalRadios.values.contains { $0.identifiedNodeNum == preferredNum }
	}

	/// Logs which of discovery's preferred-radio auto-connect conditions kept it from connecting
	/// device `deviceId`, one of the user's radios (known by its number, or the preferred radio's
	/// id), as discovery reports it found or updated (T469). For the preferred radio's id, every
	/// condition that failed, as named in the check; for another of the user's radios, only that
	/// it isn't the preferred radio's id. Each reason once per radio and launch. Kept by macOS.
	func logPreferredCheckFailure(_ deviceId: UUID) {
		let preferredId = PreferredRadio.peripheralId
		guard knownNodeNums[deviceId] != nil || preferredId == deviceId.uuidString else { return }
		var failed: [String] = []
		if preferredId != deviceId.uuidString {
			failed.append("it isn't the preferred id, \(preferredId.isEmpty ? "none" : preferredId) (\(PreferredRadio.nodeNum.toHex()))")
		} else {
			if !shouldAutomaticallyConnectToPreferredPeripheralAfterError { failed.append("shouldAutomaticallyConnectToPreferredPeripheralAfterError is false") }
			if userRequestedConnectionCancellation { failed.append("userRequestedConnectionCancellation is true") }
			if autoReconnectSuspendedForSession { failed.append("autoReconnectSuspendedForSession is true") }
			if isSwitchingDevices { failed.append("isSwitchingDevices is true") }
			if !UserDefaults.autoconnectOnDiscovery { failed.append("autoconnectOnDiscovery is off") }
		}
		let reason = failed.joined(separator: "; ")
		guard !failed.isEmpty, loggedPreferredCheckFailures[deviceId, default: []].insert(reason).inserted else { return }
		let name = devices.first { $0.id == deviceId }?.name ?? "?"
		let radioNum = knownNodeNums[deviceId]?.toHex() ?? "number unknown"
		Logger.transport.notice("🔎 [Discovery] Found \(name, privacy: .public) (\(deviceId.uuidString, privacy: .public), \(radioNum, privacy: .public)); the preferred-radio auto-connect doesn't connect it: \(reason, privacy: .public)")
	}

	/// Logs, once per launch, a device discovery found that isn't one of the user's radios by its
	/// id (not in `knownNodeNums`) nor the preferred radio's id (T469): one of theirs that discovery
	/// reports under another id than the store has, a changed Bluetooth identifier or another
	/// transport, shows here. `knownNodeNums` is filled from the store a moment after launch; the
	/// line says how many devices it knew.
	func logUnknownDevice(_ device: Device) {
		guard knownNodeNums[device.id] == nil, PreferredRadio.peripheralId != device.id.uuidString,
			  loggedUnknownDevices.insert(device.id).inserted else { return }
		Logger.transport.notice("🔎 [Discovery] Found \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public), \(device.transportType.rawValue, privacy: .public)), not a device any of the user's radios is known by (\(self.knownNodeNums.count) known)")
	}

	/// Logs what discovery seeing device `deviceId` (found, or advertising again) means for it
	/// (T469). A radio a reconnect loop waits for: that it was seen, once per launch; its loop takes
	/// it from there and logs its own reasons. One of the user's radios it doesn't connect: why
	/// (`reasonNotConnecting`), each reason once per radio and launch. Not on every advertisement:
	/// debug lines aren't kept on the Mac, and without this a radio left off reads the same in a
	/// log as one out of range.
	func logSighting(_ deviceId: UUID) {
		if additionalRadioReconnects[deviceId] != nil, loggedWaitedSightings.insert(deviceId).inserted {
			let name = devices.first { $0.id == deviceId }?.name ?? "?"
			Logger.transport.notice("🔎 [Discovery] Sees \(name, privacy: .public) (\(deviceId.uuidString, privacy: .public)), which a reconnect waits for")
		}
		guard knownNodeNums[deviceId] != nil, let reason = reasonNotConnecting(seen: deviceId),
			  loggedSightingReasons[deviceId, default: []].insert(reason).inserted else { return }
		let name = devices.first { $0.id == deviceId }?.name ?? "?"
		Logger.transport.notice("🔎 [Discovery] Sees \(name, privacy: .public) (\(deviceId.uuidString, privacy: .public)) but won't connect it: \(reason, privacy: .public)")
	}

	/// Why discovery seeing device `deviceId`, one of the user's radios, doesn't connect it. Nil when
	/// it's connected or connecting on any device, when discovery's auto-connect connects it (the
	/// preferred radio), or when a reconnect loop waits for it, which logs its own reasons.
	func reasonNotConnecting(seen deviceId: UUID) -> String? {
		guard let radioNum = knownNodeNums[deviceId], !isRadioConnected(deviceId), !isRadioConnected(nodeNum: radioNum) else { return nil }
		guard UserDefaults.autoconnectOnDiscovery else { return "Automatically Connect is off in App Settings" }
		if deviceIdsBeingRemoved.contains(deviceId) || radiosBeingRemoved.contains(radioNum) { return "it's being removed" }
		if reconnectSuspendedRadios.contains(deviceId) { return "its pairing was lost this session" }
		if radiosReleasedForUpdate.contains(deviceId) { return "it's out for a firmware update" }
		let preferredId = PreferredRadio.peripheralId
		if preferredId == deviceId.uuidString {
			if preferredRadioDisconnectedByUser { return "it's the preferred radio, and Disconnect was used this session" }
			if autoReconnectSuspendedForSession || !shouldAutomaticallyConnectToPreferredPeripheralAfterError { return "it's the preferred radio, and reconnecting it stopped after an error or an update" }
			if isSwitchingDevices || otaInProgress { return "a radio switch or a firmware update is running" }
			if isPreferredRadioConnectedAlongside { return "the preferred radio's number, \(PreferredRadio.nodeNum.toHex()), is connected alongside" }
			if isConnected || isConnecting || hasFirstConnectInProgress { return "another radio is the first radio" }
			return nil
		}
		if additionalRadioReconnects[deviceId] != nil || isBeingBroughtBack(radioNum) { return nil }
		if radioNum == PreferredRadio.nodeNum {
			return "it's the preferred radio by number, which discovery connects only on \(preferredId.isEmpty ? "no device" : preferredId)"
		}
		return "no reconnect waits for it and it isn't the preferred radio (\(preferredId.isEmpty ? "none" : preferredId)), so it isn't remembered: after a Disconnect, or as a radio only ever connected first"
	}

	/// A Connect screen shows: discovery goes on while it does.
	func connectScreenAppeared(_ id: UUID) {
		connectScreens.insert(id)
	}

	/// A Connect screen has gone: discovery stops if nothing else needs it.
	func connectScreenDisappeared(_ id: UUID) {
		connectScreens.remove(id)
		stopDiscoveryWhenUnneeded()
	}

	func stopDiscovery() {
		devices.removeAll()
		discoveryTask?.cancel()
		discoveryTask = nil
		devices.removeAll()
	}

}
