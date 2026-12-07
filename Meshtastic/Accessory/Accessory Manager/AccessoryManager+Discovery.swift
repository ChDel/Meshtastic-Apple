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
		// In the background, only for a radio that dropped there (T472). The other waits go on, and
		// scanning starts again in the foreground.
		if pausesScanningInBackground {
			pauseScanningInBackground()
			return
		}
		if scanPausedInBackground {
			scanPausedInBackground = false
			Logger.transport.notice("🔎 [Discovery] Scanning resumes: \(self.isInBackgroundForScanning ? "a radio dropped in the background" : "the app is in the foreground", privacy: .public) (T472)")
		}
		// Feature 022: discovery also runs while radios are connected, to add another one.
		// The connection state then stays as it is.
		if activeConnection == nil {
			updateState(.discovering)
			// No first radio: the remembered radios come back as they're seen, as at launch. Not
			// after the user's Disconnect, nor Clear App Data, a restore or an update, which disconnect
			// the first radio the same way (the other radios' waits go on, T472), nor during a switch
			// or an update, when nothing connects on its own.
			if !userRequestedConnectionCancellation, !isSwitchingDevices, !otaInProgress {
				Task { await awaitRememberedRadios() }
			}
		}

		discoveryTask = Task { @MainActor in
			for await event in self.discoverAllDevices() {
				do {
					try Task.checkCancellation()
					switch event {
					case .deviceFound(let newDevice), .deviceUpdated(let newDevice):
						self.discoveryFound(newDevice)
					case .deviceLost(let deviceId):
						self.discoveryLost(deviceId)
					case .deviceReportedRssi(let deviceId, let newRssi):
						self.discoveryReportedRssi(deviceId, rssi: newRssi)
					}
				} catch {
					break
				}
			}
		}
	}

	/// Discovery found `newDevice`, or reports it again with what's new about it.
	func discoveryFound(_ newDevice: Device) {
		// A port left alone that's back with another identity is tried again (T473).
		noteReported(newDevice)
		// One of the user's radios no device of which is known, recognised by the name it advertises
		// over Bluetooth, before anything below asks which radio it is (T474).
		recogniseByName(newDevice)
		// Update existing device or add new
		if let index = devices.firstIndex(where: { $0.id == newDevice.id }) {
			// This device already exists.
			var existing = devices[index]
			existing.name = newDevice.name
			existing.transportType = newDevice.transportType
			existing.identifier = newDevice.identifier
			existing.connectionState = newDevice.connectionState
			existing.rssi = newDevice.rssi
			if newDevice.plugIdentity != nil {
				existing.plugIdentity = newDevice.plugIdentity
			}
			devices[index] = existing
		} else if listsDevicesFound {
			devices.append(newDevice)
			devicesFoundUnlisted.remove(newDevice.id)
		} else {
			// Listed once the app is in front again (T474).
			devicesFoundUnlisted.insert(newDevice.id)
			Logger.transport.debug("🔎 [Discovery] Found a new device but not in the foreground, not adding to our list: peripheral \(newDevice.name)")
		}

		// Never auto-connect while a device switch is mid-flight: the switch's own
		// connect must be the only one running, or its database clear/restore
		// races a second node dump (nodes bleeding between radios). With several
		// radios, nor ever: each comes back on its own wait, the preferred one too
		// (T472); until the store's radios are known, the app can't tell. On any
		// device the preferred radio has connected on (T473).
		if knownRadiosLoaded, !reconnectsEveryRadio,
		   shouldAutomaticallyConnectToPreferredPeripheralAfterError, !userRequestedConnectionCancellation,
		   !autoReconnectSuspendedForSession,
		   !isSwitchingDevices,
		   UserDefaults.autoconnectOnDiscovery, isPreferredRadiosDevice(newDevice.id) {
			Logger.transport.debug("🔎 [Discovery] Found preferred peripheral \(newDevice.name)")
			connectToPreferredDevice(device: newDevice)
		} else {
			logPreferredCheckFailure(newDevice.id)
		}
		logUnknownDevice(newDevice)

		// Update the list of discovered devices on the main thread for presentation
		// in the user interface
		devices = devices.sorted { $0.name < $1.name }

		// Feature 022 (T156): kept after discovery stops, so a remembered TCP radio found by
		// Bonjour can still be connected.
		recentlyDiscoveredDevices[newDevice.id] = newDevice
		radioSeen(newDevice.id)
		logSighting(newDevice.id)
	}

	/// Discovery saw device `deviceId` advertising, at `rssi`.
	func discoveryReportedRssi(_ deviceId: UUID, rssi: Int) {
		// Found while the app wasn't in front: listed now that it is (T474). Bluetooth reports a
		// radio it knows only by its signal from then on.
		listDeviceFoundUnlisted(deviceId)
		// Seen advertising: a radio waiting to come back connects now.
		radioSeen(deviceId)
		logSighting(deviceId)
		let now = ContinuousClock.now
		guard Self.showsDiscoveryRssi(rssi, at: now, after: shownDiscoveryRssi[deviceId]) else { return }
		shownDiscoveryRssi[deviceId] = ShownRssi(rssi: rssi, at: now)
		updateDevice(deviceId: deviceId, key: \.rssi, value: rssi)
	}

	/// Whether a device discovery finds is listed (`devices`) as it's found: in front, as on `main`;
	/// always on the Mac, whose scan never pauses (T472), so a radio first heard while Mesh Multi's
	/// windows are hidden is listed too (T474). One found otherwise is listed once the app is in
	/// front (`devicesFoundUnlisted`).
	var listsDevicesFound: Bool {
		#if targetEnvironment(macCatalyst)
		return true
		#else
		return !isInBackground || ProcessInfo.processInfo.isiOSAppOnMac
		#endif
	}

	/// Lists device `deviceId`, found while the app wasn't in front, now that it is (T474).
	func listDeviceFoundUnlisted(_ deviceId: UUID) {
		guard listsDevicesFound, devicesFoundUnlisted.contains(deviceId) else { return }
		devicesFoundUnlisted.remove(deviceId)
		guard let found = recentlyDiscoveredDevices[deviceId], !devices.contains(where: { $0.id == deviceId }) else { return }
		devices = (devices + [found]).sorted { $0.name < $1.name }
	}

	/// The app is in front again: the devices discovery found meanwhile are listed (T474).
	func listDevicesFoundUnlisted() {
		for deviceId in devicesFoundUnlisted.sorted(by: { $0.uuidString < $1.uuidString }) {
			listDeviceFoundUnlisted(deviceId)
		}
	}

	/// Recognises Bluetooth device `device`, which none of the user's radios is known by, as one of
	/// them by the name it advertises (T474): the firmware names it after the radio's short name and
	/// the last four hex digits of its node number, which are the end of its MAC address
	/// (`RadioBluetoothName`). A radio whose store row lost its Bluetooth id, overwritten by a USB
	/// connect before T473, is found again so. Until its MyInfo confirms it, the device is the
	/// radio's for this session only (`nameMatchedDevices`): its wait connects it, its row counts it
	/// as seen and connects it, and with one radio discovery's auto-connect does. A connect of it
	/// on its own that finds another radio is refused unless that's one of the user's radios
	/// (`mayConnectOnItsOwn`), and the device isn't matched by name again (`nameMatchesRefused`). A
	/// radio the user disconnected gets no wait on it (W-02).
	func recogniseByName(_ device: Device) {
		guard device.transportType == .ble, knownNodeNums[device.id] == nil, !nameMatchesRefused.contains(device.id),
			  let radioNum = RadioBluetoothName.radio(advertisedAs: device.name, among: radioShortNames) else { return }
		nameMatchedDevices[device.id] = radioNum
		knownNodeNums[device.id] = radioNum
		let name = knownRadios.first { $0.nodeNum == radioNum }?.name ?? radioNum.toHex()
		Logger.transport.notice("🔎 [Discovery] Found \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)), recognised by its Bluetooth name as \(name, privacy: .public) (\(radioNum.toHex(), privacy: .public)) (T474)")
		// Waiting to come back on its other devices: it waits on this one too.
		guard !waitedDevices(of: radioNum).isEmpty, !UserDefaults.standard.radiosDisconnectedByUser.contains(radioNum) else { return }
		scheduleAdditionalRadioReconnect(device, radio: radioNum)
	}

	/// A MyInfo on device `deviceId`, recognised by its Bluetooth name, reported radio `reportedNum`
	/// (T474): the device is that radio's now, as any connect records it, or, when its name matched
	/// another radio, not matched by name again this session.
	func forgetNameMatch(of deviceId: UUID, reported reportedNum: Int64) {
		guard let matched = nameMatchedDevices.removeValue(forKey: deviceId), matched != reportedNum else { return }
		nameMatchesRefused.insert(deviceId)
		Logger.transport.notice("🔎 [Discovery] \(deviceId.uuidString, privacy: .public), recognised by its Bluetooth name as \(matched.toHex(), privacy: .public), is \(reportedNum.toHex(), privacy: .public); not matched by name again (T474)")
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
	/// no radio connected it goes on, as on `main`. With several radios in the background, also
	/// unless a radio that dropped there waits for it (`pausesScanningInBackground`, T472).
	func stopDiscoveryWhenUnneeded() {
		if pausesScanningInBackground {
			pauseScanningInBackground()
			return
		}
		guard connectScreens.isEmpty, connectedRadioCount > 0, !awaitsFirstRadio, additionalRadioReconnects.isEmpty else { return }
		stopDiscovery()
	}

	// MARK: - Scanning in the background (T472)

	/// The app is in the background, for scanning: its scenes are, or iOS launched it there and no
	/// scene has come to the foreground yet. Never on the Mac, where the app stays in use while a
	/// window is open, whether it's in front or not.
	var isInBackgroundForScanning: Bool {
		#if targetEnvironment(macCatalyst)
		return false
		#else
		return !ProcessInfo.processInfo.isiOSAppOnMac && (isInBackground || launchedInBackground)
		#endif
	}

	/// Whether discovery's scan pauses (T472): with several radios, in the background, unless a radio
	/// that was connected there, or when the app went there, waits for it, as `main` scans in the
	/// background only after its radio dropped there (`radiosConnectedWhenBackgrounded`). A radio that
	/// dropped in the foreground, or never connected, is looked for again in the foreground. So is
	/// a wait whose radio isn't known, which keeps scanning going. A Connect screen left open doesn't
	/// count: in the background it doesn't show. With one radio never: `main`'s own rule applies
	/// (`appDidEnterBackground`).
	nonisolated static func pausesScanning(inBackground: Bool, severalRadios: Bool, waiting: [Int64?], connectedInBackground: Set<Int64>) -> Bool {
		guard inBackground, severalRadios else { return false }
		return waiting.allSatisfy { radio in radio.map { !connectedInBackground.contains($0) } ?? false }
	}

	/// `pausesScanning` for the radios waiting now, by the radio last known on each wait's device.
	var pausesScanningInBackground: Bool {
		Self.pausesScanning(
			inBackground: isInBackgroundForScanning,
			severalRadios: reconnectsEveryRadio,
			waiting: additionalRadioReconnects.keys.map { knownNodeNums[$0] },
			connectedInBackground: radiosConnectedWhenBackgrounded
		)
	}

	/// Stops the scan, or keeps it from starting, while `pausesScanningInBackground`. The radios'
	/// waits go on: a radio seen once scanning starts again connects then.
	private func pauseScanningInBackground() {
		if discoveryTask != nil || !scanPausedInBackground {
			Logger.transport.notice("🔎 [Discovery] Scanning pauses in the background: \(self.additionalRadioReconnects.count) radios waiting, none dropped there (T472)")
		}
		scanPausedInBackground = true
		if discoveryTask != nil {
			stopDiscovery()
		}
	}

	/// Several radios (`hasSeveralRadios`): each one the user hasn't disconnected comes back on its
	/// own wait (`scheduleAdditionalRadioReconnect`), the preferred radio and the first one after a
	/// drop too, and discovery doesn't auto-connect the preferred radio (T472). With one radio,
	/// discovery does, as on `main`.
	var reconnectsEveryRadio: Bool {
		hasSeveralRadios
	}

	/// The first radio is away and discovery would connect it when it sees it (the auto-connect of
	/// the preferred radio above, `connectToPreferredDevice`), with one radio only (T472): after a
	/// drop, not after the user's Disconnect, and not when the preferred radio is connected
	/// alongside, as it is after Disconnect on the first radio (review V42-1), also on another device
	/// it's known by (W-03). A connect of it that's failing still counts as away: its teardown checks
	/// this while the attempt is registered (review V43-1).
	var awaitsFirstRadio: Bool {
		guard !reconnectsEveryRadio, !isConnected, !isPreferredRadioConnectedAlongside, let preferredId = UUID(uuidString: PreferredRadio.peripheralId) else { return false }
		return additionalRadios[preferredId] == nil && UserDefaults.autoconnectOnDiscovery
			&& shouldAutomaticallyConnectToPreferredPeripheralAfterError && !userRequestedConnectionCancellation
			&& !autoReconnectSuspendedForSession && !reconnectSuspendedRadios.contains(preferredId)
	}

	/// The store's radios were loaded for the first time this launch (`refreshKnownRadios`): with one
	/// radio, discovery's auto-connect of the preferred radio, which waited for this, connects it if
	/// discovery already found it, as Bluetooth reports a radio found only once (T472). Also when
	/// discovery found it with the app in the background, which doesn't list it (`devices`).
	func preferredAutoConnectDecided() {
		guard !reconnectsEveryRadio, !isSwitchingDevices, awaitsFirstRadio, let found = preferredRadioDeviceFound(includingBackground: true) else { return }
		connectToPreferredDevice(device: found)
	}

	/// Whether device `deviceId` is the preferred radio's, for discovery's auto-connect with one
	/// radio: its preferred device, as on `main`, or another it has connected on, its Bluetooth
	/// peripheral while the preferred device is the serial port it was last plugged into, say (T473).
	/// A serial port or manual TCP address it was last known on counts too, but whatever answers
	/// there now connects only if it's that radio or another of the user's radios the user hasn't
	/// disconnected (`mayConnectOnItsOwn`), its preferred device included, unlike `main`.
	func isPreferredRadiosDevice(_ deviceId: UUID) -> Bool {
		if deviceId.uuidString == PreferredRadio.peripheralId { return true }
		let preferredNum = PreferredRadio.nodeNum
		return preferredNum != 0 && knownNodeNums[deviceId] == preferredNum
	}

	/// The device discovery lists that its auto-connect would connect the preferred radio on, with
	/// one radio: its preferred device first, as on `main`, else another of its devices (T473).
	/// With `includingBackground`, also one discovery found with the app in the background, which
	/// isn't listed. Not a port or address left alone until it's unplugged (`devicesLeftUntilLost`).
	func preferredRadioDeviceFound(includingBackground: Bool = false) -> Device? {
		let background = includingBackground ? recentlyDiscoveredDevices.values.sorted { $0.id.uuidString < $1.id.uuidString } : []
		let found = devices + background
		let tried = found.filter { !isLeftAlone($0.id) }
		return tried.first { $0.id.uuidString == PreferredRadio.peripheralId } ?? tried.first { isPreferredRadiosDevice($0.id) }
	}

	/// Whether radio `radioNum`, last on `peripheralId`, is the preferred radio: by that device, as on
	/// `main`, or by its number, as it can come back on another device it has connected on (T473).
	func isPreferredRadio(_ radioNum: Int64, peripheralId: String) -> Bool {
		(!peripheralId.isEmpty && peripheralId == PreferredRadio.peripheralId) || (radioNum != 0 && radioNum == PreferredRadio.nodeNum)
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
	/// id), as discovery reports it found or updated (T469). With one radio only: with several, each
	/// comes back on its own wait, which logs its own reasons (T472). For one of the preferred
	/// radio's devices (`isPreferredRadiosDevice`, T473), every condition that failed, as named in the
	/// check; for another of the user's radios, only that it isn't the preferred radio's. Each reason
	/// once per radio and launch. Kept by macOS.
	func logPreferredCheckFailure(_ deviceId: UUID) {
		let preferredId = PreferredRadio.peripheralId
		guard knownRadiosLoaded, !reconnectsEveryRadio, knownNodeNums[deviceId] != nil || preferredId == deviceId.uuidString else { return }
		var failed: [String] = []
		if !isPreferredRadiosDevice(deviceId) {
			failed.append("it isn't a device of the preferred radio, \(preferredId.isEmpty ? "none" : preferredId) (\(PreferredRadio.nodeNum.toHex()))")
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
	/// preferred radio, with one radio), or when a reconnect loop waits for it, which logs its own
	/// reasons.
	func reasonNotConnecting(seen deviceId: UUID) -> String? {
		guard let radioNum = knownNodeNums[deviceId], !isRadioConnected(deviceId), !isRadioConnected(nodeNum: radioNum) else { return nil }
		guard UserDefaults.autoconnectOnDiscovery else { return "Automatically Connect is off in App Settings" }
		if deviceIdsBeingRemoved.contains(deviceId) || radiosBeingRemoved.contains(radioNum) { return "it's being removed" }
		if reconnectSuspendedRadios.contains(deviceId) || isPairingLost(ofRadio: radioNum) { return "its pairing was lost this session" }
		if isLeftAlone(deviceId) { return "nothing there it may connect on its own answered; tried again once it's unplugged and back" }
		if radiosReleasedForUpdate.contains(deviceId) { return "it's out for a firmware update" }
		if additionalRadioReconnects[deviceId] != nil || isBeingBroughtBack(radioNum) { return nil }
		if !reconnectsEveryRadio, isPreferredRadiosDevice(deviceId) {
			if !knownRadiosLoaded { return "the store's radios aren't loaded yet" }
			if userRequestedConnectionCancellation { return "it's the preferred radio, and Disconnect was used this session" }
			if autoReconnectSuspendedForSession || !shouldAutomaticallyConnectToPreferredPeripheralAfterError { return "it's the preferred radio, and reconnecting it stopped after an error or an update" }
			if isSwitchingDevices || otaInProgress { return "a radio switch or a firmware update is running" }
			if isPreferredRadioConnectedAlongside { return "the preferred radio's number, \(PreferredRadio.nodeNum.toHex()), is connected alongside" }
			if isConnected || isConnecting || hasFirstConnectInProgress { return "another radio is the first radio" }
			return nil
		}
		return "no wait for it: the user disconnected it, and only Connect brings it back"
	}

	/// Discovery lost device `deviceId`: it's no longer listed. A serial port or manual TCP address
	/// left alone (`devicesLeftUntilLost`), unplugged, say, is tried on its own again once it's found
	/// again (T473).
	func discoveryLost(_ deviceId: UUID) {
		devices = devices.filter { $0.id != deviceId }
		recentlyDiscoveredDevices.removeValue(forKey: deviceId)
		shownDiscoveryRssi.removeValue(forKey: deviceId)
		devicesFoundUnlisted.remove(deviceId)
		if stopLeavingAlone(deviceId) {
			Logger.transport.notice("🔎 [Discovery] Lost \(deviceId.uuidString, privacy: .public), left alone until now: tried on its own again once it's back (T473)")
		}
	}

	/// Discovery reports `device` found or updated: a port left alone that comes with another
	/// identity than it had then (`Device.plugIdentity`) was unplugged and plugged in again, also
	/// while discovery wasn't running to see it go, or holds something else now. It's tried on its
	/// own again; with the same identity, as when discovery only started again, it stays left
	/// alone (T473).
	func noteReported(_ device: Device) {
		guard devicesLeftUntilLost.contains(device.id), let identity = device.plugIdentity,
			  identity != leftAlonePlugIdentities[device.id], stopLeavingAlone(device.id) else { return }
		Logger.transport.notice("🔎 [Discovery] \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) was plugged in again: tried on its own again (T473)")
	}

	/// Whether nothing connects device `deviceId` on its own now (`devicesLeftUntilLost`, T473): it
	/// was left alone, and discovery lists it with the identity it had then, or not at all. Listed
	/// with another, it was unplugged and plugged in again.
	func isLeftAlone(_ deviceId: UUID) -> Bool {
		guard devicesLeftUntilLost.contains(deviceId) else { return false }
		guard let current = (devices.first { $0.id == deviceId } ?? recentlyDiscoveredDevices[deviceId])?.plugIdentity else { return true }
		return current == leftAlonePlugIdentities[deviceId]
	}

	/// Device `deviceId` is no longer left alone. Returns whether it was.
	@discardableResult
	func stopLeavingAlone(_ deviceId: UUID) -> Bool {
		leftAlonePlugIdentities.removeValue(forKey: deviceId)
		guard devicesLeftUntilLost.remove(deviceId) != nil else { return false }
		objectWillChange.send()
		return true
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
		devicesFoundUnlisted.removeAll()
		devices.removeAll()
		discoveryTask?.cancel()
		discoveryTask = nil
		devices.removeAll()
	}

}
