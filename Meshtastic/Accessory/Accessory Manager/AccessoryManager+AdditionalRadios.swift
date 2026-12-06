//
//  AccessoryManager+AdditionalRadios.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation
import MeshtasticProtobufs
import OSLog

// MARK: - Radios connected alongside the first one (feature 022)

// Every connected radio is a `RadioSession` and runs the same connect steps (D-17, plan.md ›
// Every radio the same). The one connected first is `AccessoryManager.activeConnection`; the
// others are in `additionalRadios`, by device id. This file keeps track of the others: which are
// connected, their events, disconnecting and reconnecting them, and the radios remembered from
// last time. A radio that's locked or needs a firmware update is asked about in
// `AccessoryManager+RadioAttention.swift`.

/// Lets one radio at a time run its config and node-DB handshake (T064).
///
/// Two dumps at once double the ingest load, and the first radio's connect recycles the
/// ingest actor at its end (`MeshPackets.recreateShared()`), which must not happen in the
/// middle of another radio's dump. Waiters are served in order.
@MainActor
final class HandshakeGate {
	private(set) var isBusy = false
	private var waiters: [CheckedContinuation<Void, Never>] = []

	func acquire() async {
		guard isBusy else {
			isBusy = true
			return
		}
		await withCheckedContinuation { waiters.append($0) }
	}

	func release() {
		if waiters.isEmpty {
			isBusy = false
		} else {
			waiters.removeFirst().resume()
		}
	}
}

extension AccessoryManager {

	/// At most this many radios at once, the first one included (D-10).
	static let maxConnectedRadios = 4

	/// Radios connected now: the first one plus the additional ones.
	var connectedRadioCount: Int {
		(activeConnection == nil ? 0 : 1) + additionalRadios.count
	}

	/// A radio is connected, or the first one is connecting, for another to connect alongside
	/// (review V11 W2). With none, a connect is the first radio's.
	var hasRadioToJoin: Bool {
		connectedRadioCount > 0 || hasFirstConnectInProgress
	}

	var canConnectAnotherRadio: Bool {
		connectedRadioCount < Self.maxConnectedRadios
	}

	/// True when `deviceId` is connected or connecting, the first radio or another.
	func isRadioConnected(_ deviceId: UUID) -> Bool {
		activeConnection?.device.id == deviceId || additionalRadios[deviceId] != nil || connectAttempts[deviceId] != nil
	}

	/// Every connected radio's device, starting with the first radio.
	var connectedRadios: [Device] {
		var result: [Device] = []
		if let first = activeConnection?.device { result.append(first) }
		return result + additionalRadioDevices
	}

	/// Recomputes the radio whose data the app shows (`ShownRadio`, D-21) from the connected
	/// radios and the ones the app is bringing back after a drop (review V56-5). Nil while the
	/// store holds one radio, so everything reads as on `main` (review V56-1). Before a radio is
	/// first shown, rows still without the radios that received them are tagged with the store's
	/// own radio, so none of its rows show for the new one (review V56-2). When it changes, the
	/// node rows are rewritten for it (`showRadio`).
	///
	/// Run shortly after the call, with what's connected then: a drop removes a radio's session a
	/// moment before its reconnect wait starts.
	func updateShownRadio() {
		guard ShownRadio.followsConnections else { return }
		shownRadioUpdate?.cancel()
		shownRadioGeneration &+= 1
		let generation = shownRadioGeneration
		shownRadioUpdate = Task { @MainActor [weak self] in
			try? await Task.sleep(for: .milliseconds(300))
			guard let self, !Task.isCancelled else { return }
			let packets = MeshPackets.shared
			let radio = await packets.radioToShow(present: self.connectedRadioNums + self.radiosComingBack, preferred: PreferredRadio.nodeNum)
			guard generation == self.shownRadioGeneration else { return }
			if let radio, radio != ShownRadio.nodeNum {
				await packets.tagRowsBeforeShowing(radio, recordedOwner: BackfillOwner.current().nodeNum)
			}
			guard generation == self.shownRadioGeneration, ShownRadio.shared.set(radio) else { return }
			Logger.data.info("🗄️ [MultiRadio] Showing \(radio.map { $0.toHex() } ?? "every radio", privacy: .public)")
			await packets.showRadio(radio)
		}
	}

	/// Radios the app is bringing back after a drop: the first one, while it reconnects on its
	/// own, and the others waiting in their reconnect loops. None while Automatically Connect is
	/// off, when nothing brings them back (T470). The preferred radio counts while discovery would
	/// connect it when it sees it, at launch too, as the remembered radios waiting there do: its
	/// Mac window shows its data, and it counts for the radio shown, as `main` shows its radio's
	/// data while it reconnects (D-22, review V57-1, T471).
	var radiosComingBack: [Int64] {
		guard bringsRadiosBack else { return [] }
		var radios = additionalRadioReconnects.keys.compactMap { knownNodeNums[$0] }
		if let first = firstRadioComingBack, activeConnection == nil,
		   shouldAutomaticallyConnectToPreferredPeripheralAfterError, !userRequestedConnectionCancellation {
			radios.append(first)
		}
		if let preferred = preferredRadioComingBack, !radios.contains(preferred) {
			radios.append(preferred)
		}
		return radios
	}

	/// Adds `device` alongside the connected radios (W-12): the others stay connected. The caller
	/// shows it (`selectWindowRadio`): the one window switches to it on iPhone and iPad; on the Mac
	/// it opens in its own window once connected. Throws when it can't connect.
	func addRadio(_ device: Device) async throws {
		try await connectAdditionalRadio(device)
	}

	/// Disconnects radio `deviceId` for the user, the first radio or another (D-19): it isn't
	/// brought back, and its window stays, showing it off with Connect (W-02). Without the first
	/// radio the others stay connected and none takes its place (T316).
	func disconnectRadio(_ deviceId: UUID) async {
		if activeConnection?.device.id == deviceId || connectAttempts[deviceId]?.isFirst == true {
			let standIn = standIn(for: deviceId)
			try? await disconnectFirstRadio(accessoryManager: self)
			restorePreferred(after: standIn)
		} else {
			// The preferred radio connected alongside, with no first radio (it dropped and came back
			// over another device, say): discovery doesn't connect it again as the first radio, and
			// another connected radio becomes the preferred one, as after Disconnect on the first
			// radio (review V12 Y3).
			let radioNum = radioStoppedByDisconnect(of: deviceId)
			let isPreferred = activeConnection == nil && radioNum != nil && radioNum == PreferredRadio.nodeNum
			if isPreferred {
				userRequestedConnectionCancellation = true
				firstRadioComingBack = nil
			}
			await disconnectAdditionalRadio(deviceId, byUser: true)
			if isPreferred, let other = connectedRadioAfterFirst {
				PreferredRadio.set(other)
			}
		}
	}

	/// Fills `knownNodeNums` from the store's radios, at launch (review V11 W7).
	func seedKnownNodeNums() async {
		for (peripheralId, nodeNum) in await MeshPackets.shared.radioPeripheralIds() {
			if let id = UUID(uuidString: peripheralId), knownNodeNums[id] == nil {
				knownNodeNums[id] = nodeNum
			}
		}
	}

	/// After the store was cleared or replaced (Clear App Data, a backup restore): the radios it
	/// no longer has are forgotten and their windows close (review V27-4), as Remove Radio does;
	/// the ones it has stay known. A radio connected or connecting stays as it is. The radios of
	/// the Mac's windows count too: a window keeps its radio's number when no device is known by
	/// it any more. Not while `AppState.isDatabaseResetting` is up: the Mac's radio windows are
	/// unmounted then, and wouldn't close (review V28-2).
	func forgetRadiosNotInStore() async {
		await refreshKnownRadios()
		let stored = Set(await MeshPackets.shared.radioPeripheralIds().map(\.1)).union(knownRadios.map(\.nodeNum))
		let radios = Set(knownNodeNums.values).union(appState?.radioWindowTracker.shownRadios ?? [])
		for radio in radios.subtracting(stored).sorted() {
			let deviceIds = Set(knownNodeNums.filter { $0.value == radio }.keys)
			guard !isRadioConnected(nodeNum: radio), !deviceIds.contains(where: { isRadioConnected($0) }) else { continue }
			for deviceId in deviceIds {
				knownNodeNums.removeValue(forKey: deviceId)
			}
			radioRemoved.send(RadioRemoval(nodeNum: radio, deviceIds: deviceIds))
			RadioRenumbers.forget(radio)
		}
		await seedKnownNodeNums()
	}

	/// Releases radio `deviceId` for a firmware update (review V11 W1): its link closes so the
	/// updater can reach it in update mode. Its window stays, it stays remembered, and the other
	/// radios are left as they are. `reclaimRadioAfterUpdate(_:)` brings it back. Until then it
	/// isn't shown as off with Connect, which would race the update (review V27-6).
	func releaseRadioForUpdate(_ deviceId: UUID) async throws {
		radiosReleasedForUpdate.insert(deviceId)
		if activeConnection?.device.id == deviceId {
			try await disconnect(forUpdate: true)
		} else {
			await disconnectAdditionalRadio(deviceId, forUpdate: true)
		}
	}

	/// After a firmware update of `device`, done or not (its sheet closed): the preferred radio
	/// comes back through discovery, as a single radio does (the updater restarts it); another
	/// through its reconnect. The first radio no longer holds its place, so a radio alongside that
	/// drops isn't held back if it doesn't come back (review V14 P4).
	func reclaimRadioAfterUpdate(_ device: Device) {
		radiosReleasedForUpdate.remove(device.id)
		if device.id.uuidString == PreferredRadio.peripheralId {
			firstRadioReleasedForUpdate = false
		}
		guard device.id.uuidString != PreferredRadio.peripheralId, !isRadioConnected(device.id) else { return }
		scheduleAdditionalRadioReconnect(device)
	}

	/// The Disconnect command for radio `radioNum` (T320): the same as Disconnect on its row.
	func disconnectRadio(nodeNum radioNum: Int64) async throws {
		guard let session = connectedSession(forRadio: radioNum) else { return }
		await disconnectRadio(session.device.id)
	}

	/// With the first radio disconnected by the user, the connected radio that stands in for it:
	/// the one window shows it (T314), and it's the preferred radio from then on (review V12 Y3).
	/// The first by name, so both are the same radio.
	var connectedRadioAfterFirst: Device? {
		additionalRadioDevices.first { $0.connectionState == .connected }
	}

	/// Whether `session` is the only radio connected: a connect that does the app's own work
	/// (device catalog, stale-node prune, unread badges, T309) is one with no other radio connected.
	/// With one radio that's every connect, as before.
	func isOnlyConnectedRadio(_ session: RadioSession?) -> Bool {
		guard let session else { return false }
		return (activeConnection == nil || activeConnection === session)
			&& additionalRadios.values.allSatisfy { $0 === session }
	}

	/// The additional radios' devices, by name.
	var additionalRadioDevices: [Device] {
		additionalRadios.values
			.map(\.device)
			.sorted { ($0.longName ?? $0.name) < ($1.longName ?? $1.name) }
	}

	/// `session` when it's one of the radios connected alongside the first one.
	func additionalRadio(for session: RadioSession) -> RadioSession? {
		additionalRadios[session.device.id].flatMap { $0 === session ? $0 : nil }
	}

	// MARK: - Connect

	/// Connects `device` alongside the first radio, through the same connect steps as the
	/// first one (D-17). With no radio connected this is a normal connect, and the radio becomes
	/// the first one. `connectTimeout` bounds the transport connect for automatic attempts; a
	/// user's tap waits as long as the transport does. Throws when the radio didn't connect.
	func connectAdditionalRadio(_ device: Device, connectTimeout: Duration? = nil) async throws {
		// With the first radio gone and others connected, it joins them; it doesn't take the first
		// radio's place, which stays the preferred radio's (review V11 W3).
		guard hasRadioToJoin else {
			try await connect(to: device)
			return
		}
		guard !isRadioConnected(device.id) else {
			throw AccessoryError.connectionFailed("This radio is already connected")
		}
		guard canConnectAnotherRadio else {
			throw AccessoryError.connectionFailed(String.localizedStringWithFormat("You can connect up to %d radios at once.".localized, Self.maxConnectedRadios))
		}
		Logger.transport.notice("🔗➕ [Additional] Connecting \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) alongside \(self.activeConnection?.device.name ?? "?", privacy: .public)")
		try await connect(to: device, asFirst: false, connectTimeout: connectTimeout)
		Logger.transport.info("🔗➕ [Additional] \(device.name, privacy: .public) connected; \(self.connectedRadioCount) radios connected")
	}

	/// `transport.connect(to:)`, given up after `timeout` when there is one. A BLE connect to an
	/// out-of-range radio otherwise waits indefinitely, holding the scan paused.
	func connectTransport(_ transport: any Transport, to device: Device, within timeout: Duration?) async throws -> any Connection {
		guard let timeout else {
			return try await transport.connect(to: device)
		}
		let connection = try await withThrowingTaskGroup(of: (any Connection)?.self) { group -> (any Connection)? in
			group.addTask { try await transport.connect(to: device) }
			group.addTask {
				try? await Task.sleep(for: timeout)
				return nil
			}
			let first = try await group.next() ?? nil
			group.cancelAll()
			if first == nil {
				// Timed out. The connect may still finish as it is cancelled; close anything it made.
				while let late = try? await group.next() {
					if let late {
						try? await late.disconnect(withError: nil, shouldReconnect: false)
					}
				}
			}
			return first
		}
		guard let connection else {
			if let bleTransport = transport as? BLETransport {
				await bleTransport.abandonPendingConnect(to: device.id)
			}
			throw AccessoryError.timeout
		}
		return connection
	}

	/// Runs the backfill for rows from before feature 022 when radio `radioNum` reports itself and
	/// isn't the radio those rows belong to (`BackfillOwner`), the first radio or another: a radio added
	/// alongside, or one the user switched to (T186, T193). Run by connect Step 3c, once the
	/// config is in and before the radio's node DB, and matched by node number (T203): a
	/// peripheral id changes on a new phone, a node number doesn't. The store's own radio doesn't
	/// wait for it, so a single-radio user's connect doesn't either. Its connect holds the
	/// handshake gate, so no node dump runs meanwhile, and the drain lets packets through between
	/// chunks. `othersObserved` is what its connect found before the radio's first packet (T230).
	/// Nothing on a stand-in for the store (`PersistenceController.isStandIn`, T463): it would
	/// find nothing waiting and forget the real store's owner.
	func backfillBeforeAnotherRadioJoins(radioNum: Int64, name: String, othersObserved: Bool? = nil) async {
		let packets = MeshPackets.shared
		guard !PersistenceController.isStandIn(packets.modelContainer) else { return }
		// Rows waiting for the radios that received them count too (review V56-2).
		var pending = await packets.hasPendingBackfill()
		if !pending { pending = await packets.hasPendingReceivedBy() }
		guard pending else {
			await clearBackfillOwnerIfDone(using: packets)
			return
		}
		let owner = BackfillOwner.current()
		guard owner.nodeNum != 0, radioNum != owner.nodeNum else { return }
		do {
			let filled = try await packets.drainMultiRadioBackfill(ownRadio: owner.nodeNum, othersObserved: othersObserved)
			Logger.data.info("🧭 [MultiRadio] Backfilled \(filled) rows for \(owner.nodeNum.toHex(), privacy: .public) before \(name, privacy: .public) joined")
			if await !packets.hasPendingBackfill(), await !packets.hasPendingReceivedBy() {
				await clearBackfillOwnerIfDone(using: packets)
			}
			// The store's own radio has its observations and tags now, and may no longer be the
			// recorded owner: the radio shown is worked out again, as after the launch backfill (T462).
			if filled > 0 {
				updateShownRadio()
			}
		} catch {
			Logger.data.error("💥 [MultiRadio] Backfill before \(name, privacy: .public) joined failed: \(error.localizedDescription, privacy: .public)")
		}
	}

	/// Forgets the store's own radio once nothing is left to backfill, unless it's one of the
	/// user's radios only as the owner and holds rows (`MeshPackets.keepsBackfillOwner`): a store
	/// from `main` whose backfill found no remote nodes gives its radio no observations, and before
	/// that radio's first connect since the update it would then count as a stray row, showing its
	/// rows with the new radio's and settling its channels away (T462). It's forgotten at a later
	/// join, once it has connected with this version. A radio recorded as the owner that never got
	/// data is forgotten now.
	private func clearBackfillOwnerIfDone(using packets: MeshPackets) async {
		guard await !packets.keepsBackfillOwner(BackfillOwner.recordedNodeNum()) else { return }
		BackfillOwner.clear()
	}

	/// A BLE restore (T190, review V45-4): the radios restored alongside the first one are
	/// remembered, and each is connected at once, as `main` restores its radio, through its own
	/// connect alongside the first radio's restore; the handshake gate takes them in turn. Once the
	/// first radio's restore has started, so none takes its place (D-19).
	func noteRestoredAlongside(_ devices: [Device]) async {
		await MeshPackets.shared.rememberRadios(peripheralIds: devices.map(\.id.uuidString))
		restoredRadiosToClaim.append(contentsOf: devices)
		claimRestoredRadios()
	}

	/// Starts the connects of the radios restored alongside, once the first radio's restore has
	/// started (`connect(to:)` calls this as it starts). One whose connect fails waits for
	/// discovery, as a radio that dropped does.
	func claimRestoredRadios() {
		guard hasRadioToJoin, !restoredRadiosToClaim.isEmpty else { return }
		let devices = restoredRadiosToClaim
		restoredRadiosToClaim.removeAll()
		for device in devices where !isRadioConnected(device.id) {
			Task { @MainActor [weak self] in
				guard let self else { return }
				do {
					try await self.connectAdditionalRadio(device, connectTimeout: Self.additionalReconnectTimeout)
				} catch {
					Logger.transport.info("🔗🔁 [Additional] Restoring \(device.name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
					self.scheduleAdditionalRadioReconnect(device)
				}
			}
		}
	}

	// MARK: - Disconnect

	/// The radio the user's Disconnect of device `deviceId` keeps from coming back by itself, at the
	/// next launch and as the preferred radio: the one on it (`radioNumsNow`). During a handshake on a
	/// serial port or manual TCP address, before the radio there has reported its number, the one
	/// last known there, unless that one is connected another way (review V17 U2).
	func radioStoppedByDisconnect(of deviceId: UUID) -> Int64? {
		radioNumsNow[deviceId] ?? knownNodeNums[deviceId].flatMap { isRadioConnected(nodeNum: $0) ? nil : $0 }
	}

	/// Disconnects one additional radio. The first radio and the others are unaffected.
	/// `byUser` also stops any automatic reconnect for it, now and at the next launch.
	func disconnectAdditionalRadio(_ deviceId: UUID, byUser: Bool = false, forUpdate: Bool = false) async {
		// The radio on it, not one its device was last known by: on a serial port or a manual TCP
		// address, another radio may be connecting there (`radioNumsNow`, W-03). Its reconnect at the
		// next launch also goes for the radio last known there during such a handshake.
		let radioNum = radioNumsNow[deviceId]
		let autoConnectRadio = radioStoppedByDisconnect(of: deviceId)
		// Its window learns it was the user (W-02); not when it's only released for a firmware
		// update, which also keeps it remembered (review V11 W1). Before the teardown, as for the
		// first radio (review V28-1).
		if byUser, !forUpdate {
			radioDisconnectedByUser.send(deviceId)
		}
		if byUser || forUpdate {
			additionalRadioReconnects.removeValue(forKey: deviceId)?.cancel()
			radioConnectErrors.removeValue(forKey: deviceId)
		}
		if byUser, !forUpdate, let radioNum {
			await stopRadio(radioNum, onDevicesOtherThan: deviceId)
		}
		// A connect still in progress for it stops, whether it's waiting for the handshake gate
		// or running its steps.
		if let attempt = connectAttempts[deviceId], !attempt.isFirst {
			attempt.isCancelled = true
			await attempt.stepper?.cancelCurrentlyExecutingStep(withError: AccessoryError.disconnected("Radio disconnected"), cancelFullProcess: true)
		}
		guard let session = additionalRadios.removeValue(forKey: deviceId) else {
			// Not connected (dropped, or its connect not past Step 1): not brought back at the next
			// launch either, by its known number (review V17 U2).
			if byUser, !forUpdate, let autoConnectRadio {
				await MeshPackets.shared.setRadioAutoConnect(nodeNum: autoConnectRadio, false)
			}
			if connectAttempts[deviceId] != nil {
				updateDevice(deviceId: deviceId, key: \.connectionState, value: .disconnected)
			}
			return
		}
		if byUser, !forUpdate, let autoConnectRadio {
			await MeshPackets.shared.setRadioAutoConnect(nodeNum: autoConnectRadio, false)
		}
		retiredAdditionalSessionIDs.insert(session.id)
		await MeshPackets.shared.flushDebouncedSaves()
		await tearDown(session)
		try? await session.connection.disconnect(withError: nil, shouldReconnect: false)
		updateDevice(deviceId: deviceId, key: \.connectionState, value: .disconnected)
		Logger.transport.info("🔗➖ [Additional] Disconnected \(session.device.name, privacy: .public); \(self.connectedRadioCount) radios connected")
	}

	/// After the user's Disconnect or Remove of radio `radioNum` on `deviceId`: nothing brings it
	/// back on another device it's known by (W-03). A reconnect loop left waiting on a device it
	/// dropped from, its serial port after the cable was unplugged, say, ends, and a connect of it
	/// there stops. Loops go by the radio last known on their device (`knownNodeNums`); a device
	/// connected or connecting, by the radio on it now (`radioNumsNow`), so another radio's connect
	/// at a serial port or manual TCP address this one was last known by isn't stopped.
	func stopRadio(_ radioNum: Int64, onDevicesOtherThan deviceId: UUID?) async {
		let loops = RadioDeviceIds.devices(of: radioNum, among: additionalRadioReconnects.keys, nodeNums: knownNodeNums)
		let live = Set(additionalRadios.keys).union(connectAttempts.filter { !$0.value.isFirst }.keys)
		let connected = RadioDeviceIds.devices(of: radioNum, among: live, nodeNums: radioNumsNow)
		for other in loops where other != deviceId {
			additionalRadioReconnects.removeValue(forKey: other)?.cancel()
			radioConnectErrors.removeValue(forKey: other)
		}
		for other in connected where other != deviceId {
			additionalRadioReconnects.removeValue(forKey: other)?.cancel()
			radioConnectErrors.removeValue(forKey: other)
			await disconnectAdditionalRadio(other)
		}
	}

	/// Disconnects every radio alongside the first, and stops bringing back the ones that dropped
	/// or are connecting: their reconnect loops, their connects in progress, and the remembered
	/// radios discovery waits for (review V14 P2). For Clear App Data and Restore Backup, which
	/// replace the store, so nothing may connect into it meanwhile.
	func disconnectAllAdditionalRadios() async {
		let radios = Set(additionalRadios.keys)
			.union(additionalRadioReconnects.keys)
			.union(connectAttempts.values.filter { !$0.isFirst }.map(\.device.id))
		for deviceId in radios {
			await disconnectAdditionalRadio(deviceId, byUser: true)
		}
	}

	// MARK: - Reconnect (T063, review V45-2)

	/// Brings back a radio that dropped as `main` brings back its radio: it connects when discovery
	/// lists it, alongside the connected radios, or as the first radio when there's none to join,
	/// until it's back or the user disconnects it. Discovery goes on while it waits
	/// (`stopDiscoveryWhenUnneeded`). A connect that fails tries again a moment later while discovery
	/// still lists it, as `main`'s restarted discovery reports the radios it knows again. Nothing
	/// connects while automatic connecting is off, as on `main`, nor once its pairing is lost
	/// (`reconnectSuspendedRadios`).
	func scheduleAdditionalRadioReconnect(_ device: Device) {
		guard additionalRadioReconnects[device.id] == nil else { return }
		guard !reconnectSuspendedRadios.contains(device.id) else {
			Logger.transport.info("🔗🔁 [Additional] Not bringing back \(device.name, privacy: .public): its pairing was lost")
			return
		}
		// A wake-up left from an earlier wait for it ends that wait (review V46-3).
		radioSightings.removeValue(forKey: device.id)?.finish()
		Logger.transport.info("🔗🔁 [Additional] Will reconnect \(device.name, privacy: .public) when discovery sees it")
		let (sightings, sighting) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
		// The radio it brings back. On a serial port or a manual TCP address, another radio may be
		// there by the time it's seen (W-03).
		let radioNum = device.num ?? knownNodeNums[device.id]
		// The loop knows its own task, so one whose entry was removed or replaced ends at its next
		// wake, and its end doesn't remove a newer loop's entry (review V14 P1).
		let handle = ReconnectLoopHandle()
		let loop = Task { @MainActor [weak self] in
			defer {
				sighting.finish()
				if let self, self.additionalRadioReconnects[device.id] == nil || self.additionalRadioReconnects[device.id] == handle.task {
					self.additionalRadioReconnects.removeValue(forKey: device.id)
					self.radioSightings.removeValue(forKey: device.id)
					// Discovery went on for it.
					self.stopDiscoveryWhenUnneeded()
				}
			}
			var nextSighting = sightings.makeAsyncIterator()
			// Why it last didn't connect, as logged: each reason once per wait, not on every wake (T469).
			var lastHold: String?
			func hold(_ reason: String) {
				guard reason != lastHold else { return }
				lastHold = reason
				Logger.transport.notice("🔗🔁 [Additional] Not connecting \(device.name, privacy: .public) now: \(reason, privacy: .public)")
			}
			while !Task.isCancelled {
				guard let self else { return }
				if !self.devices.contains(where: { $0.id == device.id }) || !UserDefaults.autoconnectOnDiscovery {
					guard await nextSighting.next() != nil else { return }
				}
				guard !Task.isCancelled, let thisLoop = handle.task, self.additionalRadioReconnects[device.id] == thisLoop else { return }
				if self.activeConnection?.device.id == device.id || self.additionalRadios[device.id] != nil { return }
				guard UserDefaults.autoconnectOnDiscovery else {
					hold("Automatically Connect is off in App Settings")
					continue
				}
				// As discovery knows it now: a TCP radio's current address, say.
				let target = self.devices.first { $0.id == device.id } ?? self.recentlyDiscoveredDevices[device.id] ?? device
				// Its serial port or manual TCP address while it's connected another way, over
				// Bluetooth after it was unplugged, say: whatever radio is there now isn't it (W-03).
				if RadioDeviceIds.isByAddress(target), let radioNum, self.isRadioConnected(nodeNum: radioNum) {
					Logger.transport.info("🔗🔁 [Additional] \(device.name, privacy: .public) is connected another way; not connecting its old address")
					return
				}
				// A connect of it that's running (as the first radio, or the user's) is waited for
				// rather than ending the loop, so one that fails is tried again (review V13 Z1).
				if self.connectAttempts[device.id] == nil {
					if self.hasRadioToJoin {
						if self.canConnectAnotherRadio {
							lastHold = nil
							do {
								try await self.connectAdditionalRadio(target, connectTimeout: Self.additionalReconnectTimeout)
								// A drop as its connect was ending disconnected it again, and left
								// bringing it back to this loop (T462).
								if self.additionalRadios[device.id] != nil {
									Logger.transport.info("🔗🔁 [Additional] Reconnected \(device.name, privacy: .public)")
									return
								}
							} catch {
								Logger.transport.notice("🔗🔁 [Additional] Reconnect to \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) failed: \(error.localizedDescription, privacy: .public)")
							}
						} else {
							hold("\(Self.maxConnectedRadios) radios are connected")
						}
					} else if self.mayConnectAsFirst(target) {
						lastHold = nil
						// No radio left for it to join (review V13 Z1): it comes back as the first radio.
						await self.connectAsFirst(target)
						if self.activeConnection?.device.id == device.id { return }
					} else {
						hold(self.reasonNotConnectingAsFirst(target))
					}
				} else {
					hold("a connect of it is running")
				}
				try? await Task.sleep(for: Self.reconnectRetryPause)
			}
		}
		handle.task = loop
		additionalRadioReconnects[device.id] = loop
		radioSightings[device.id] = sighting
		if !isSwitchingDevices {
			startDiscovery()
		}
	}

	/// How long a radio waiting to come back waits after a connect of it that didn't get it back.
	static let reconnectRetryPause: Duration = .seconds(1)

	/// Discovery saw radio `deviceId`: one waiting to come back connects now (review V45-2).
	func radioSeen(_ deviceId: UUID) {
		radioSightings[deviceId]?.yield()
	}

	/// Automatically Connect was turned on or off in App Settings (T470). Off, the reconnect loops
	/// wait on without connecting and their radios read as off, with Connect (`bringsRadiosBack`).
	/// On again, they read as coming back, and what discovery lists now connects, as when discovery
	/// first sees it: the preferred radio first, as discovery's own auto-connect would, and the
	/// waits join it once it's connected (`awaitRememberedRadios`, T471), rather than one taking
	/// its place; with no preferred radio listed, a wait parked until a sighting is woken. The
	/// others go on waiting to be seen; scanning starts again if it stopped while nothing could
	/// connect the first radio. The views and the radio shown follow either way.
	func automaticConnectChanged() {
		objectWillChange.send()
		updateShownRadio()
		Logger.transport.notice("🔗🔁 [Additional] Automatically Connect \(self.bringsRadiosBack ? "on" : "off", privacy: .public); \(self.additionalRadioReconnects.count) radios waiting to come back")
		guard bringsRadiosBack else { return }
		if !isSwitchingDevices, awaitsFirstRadio || !additionalRadioReconnects.isEmpty {
			startDiscovery()
		}
		if !isSwitchingDevices, awaitsFirstRadio, let preferred = devices.first(where: { $0.id.uuidString == PreferredRadio.peripheralId }) {
			connectToPreferredDevice(device: preferred)
			return
		}
		for (deviceId, sighting) in radioSightings where devices.contains(where: { $0.id == deviceId }) {
			sighting.yield()
		}
	}

	/// After a connect of radio `deviceId` ended with a lost bond or a PIN this platform can't
	/// enter, which no retry fixes: nothing brings it back on its own for the rest of the app
	/// session (T462). Its reconnect loop ends: its entry goes, not cancelled, since the loop may
	/// be the task running that connect. The user can still connect it.
	func suspendAutomaticReconnect(of deviceId: UUID) {
		reconnectSuspendedRadios.insert(deviceId)
		if additionalRadioReconnects[deviceId] != nil {
			additionalRadioReconnects.removeValue(forKey: deviceId)
		}
		radioSightings.removeValue(forKey: deviceId)?.finish()
	}

	/// The stand-in record for `deviceId`, while it's connecting as the first radio in the
	/// preferred radio's place.
	func standIn(for deviceId: UUID) -> StandInConnect? {
		standInConnect?.deviceId == deviceId ? standInConnect : nil
	}

	/// After the user's Disconnect or Remove of `standIn`'s radio before it had connected (review
	/// V16 S1): the preferred radio and the user-disconnect flag as they were before it started, so
	/// the cancelled radio stays off and the preferred radio still comes back. Only while the
	/// preferred radio is still that one or the stand-in, and is still one of the user's radios;
	/// otherwise nothing auto-connects, as after any Disconnect (review V17 U1).
	func restorePreferred(after standIn: StandInConnect?) {
		guard let standIn else { return }
		if standInConnect?.deviceId == standIn.deviceId {
			standInConnect = nil
		}
		let current = PreferredRadio.peripheralId
		guard current == standIn.preferredId || current == standIn.deviceId.uuidString,
			  standIn.preferredNum > 0, knownRadios.contains(where: { $0.nodeNum == standIn.preferredNum }) else { return }
		PreferredRadio.peripheralId = standIn.preferredId
		PreferredRadio.nodeNum = standIn.preferredNum
		userRequestedConnectionCancellation = standIn.userCancelled
	}

	/// After a connect of `device` standing in for the preferred radio (`connectAsFirst`) failed
	/// before Step 5 recorded it as the preferred radio, not by the user's Disconnect or Remove of
	/// it, which `restorePreferred` handles: what its connect changed of the preferred radio goes
	/// back (T469). The user's Disconnect of the preferred radio, which every first radio's connect
	/// clears, holds again, so neither discovery nor the next radio standing in or picked brings it
	/// back (W-02); and its number, which the stand-in's MyInfo made its own, is the preferred
	/// radio's again, so discovery isn't held back by `isPreferredRadioConnectedAlongside`. Run by
	/// the connect's failure path, before its teardown restarts discovery.
	func restorePreferredAfterFailedStandIn(_ device: Device) {
		guard let record = standIn(for: device.id), PreferredRadio.peripheralId == record.preferredId,
			  record.preferredId != device.id.uuidString else { return }
		userRequestedConnectionCancellation = record.userCancelled
		// Not a radio removed meanwhile, or being removed (T471).
		if PreferredRadio.nodeNum != record.preferredNum, PreferredRadio.nodeNum == knownNodeNums[device.id],
		   knownRadios.contains(where: { $0.nodeNum == record.preferredNum }), !radiosBeingRemoved.contains(record.preferredNum) {
			PreferredRadio.nodeNum = record.preferredNum
		}
		Logger.transport.notice("🔗🔁 [Additional] \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) didn't connect as the first radio; the preferred radio stays \(record.preferredId.isEmpty ? "none" : record.preferredId, privacy: .public) (\(record.preferredNum.toHex(), privacy: .public))\(record.userCancelled ? ", disconnected by the user" : "", privacy: .public)")
	}

	/// The user disconnected the preferred radio this session: `userRequestedConnectionCancellation`,
	/// or, while a radio connects in its place, the stand-in's record of it, as that connect clears
	/// the flag for its own link's events (T469).
	var preferredRadioDisconnectedByUser: Bool {
		userRequestedConnectionCancellation || standInConnect?.userCancelled == true
	}

	/// See `AccessoryManager.standInConnect`.
	struct StandInConnect {
		let deviceId: UUID
		let preferredId: String
		let preferredNum: Int64
		let userCancelled: Bool
	}

	/// A reconnect loop's own task, set as it's created.
	private final class ReconnectLoopHandle {
		var task: Task<Void, Never>?
	}

	/// How long one automatic connect attempt waits for the transport.
	static let additionalReconnectTimeout: Duration = .seconds(20)

	/// Whether a radio alongside that dropped may come back as the first radio (review V13 Z1):
	/// nothing else is connected or connecting, so it has no radio to join, and nothing is
	/// connecting it already. Not during a device switch or an OTA, while the first radio is out
	/// for a firmware update, whose place that is, or while the store is being replaced (review
	/// V14 P2). The caller checks that discovery sees it.
	func mayConnectAsFirst(_ device: Device) -> Bool {
		!hasRadioToJoin && !isSwitchingDevices && !otaInProgress && !firstRadioReleasedForUpdate
			&& !(appState?.isDatabaseResetting ?? false) && connectAttempts[device.id] == nil
	}

	/// Why `mayConnectAsFirst(device)` is false, for the log (T469).
	func reasonNotConnectingAsFirst(_ device: Device) -> String {
		if hasRadioToJoin { return "a radio is connected or connecting" }
		if isSwitchingDevices { return "a radio switch is running" }
		if otaInProgress { return "a firmware update is running" }
		if firstRadioReleasedForUpdate { return "the first radio is out for a firmware update" }
		if appState?.isDatabaseResetting ?? false { return "the store is being replaced" }
		return "a connect of it is running"
	}

	/// The preferred radio, while it's away, when `device` becomes the first radio in its place: it
	/// stays one of the user's radios (`MyInfoEntity.autoConnect`) and joins once it's back, unless
	/// the user disconnected it (`preferredRadioDisconnectedByUser`, W-02); it was coming back on
	/// its own. Whether `device` stands in for it (T360) or the user picked `device` with no radio
	/// connected (T469), also while the preferred radio's own connect waits, which the switch
	/// cancels. By its number, else the one its device is known by. Nil with a first radio
	/// connected, and when `device` is the preferred radio itself, on this device or another it's
	/// known by (W-03).
	func awayPreferredRadio(replacedBy device: Device) -> Int64? {
		let preferredId = PreferredRadio.peripheralId
		let preferredNum = PreferredRadio.nodeNum != 0 ? PreferredRadio.nodeNum : (UUID(uuidString: preferredId).flatMap { knownNodeNums[$0] } ?? 0)
		guard activeConnection == nil, !preferredRadioDisconnectedByUser, preferredNum > 0,
			  preferredId != device.id.uuidString, preferredNum != (device.num ?? knownNodeNums[device.id]) else { return nil }
		return preferredNum
	}

	/// Connects `device`, a radio waiting to come back with no radio to join, as the first radio
	/// (review V13 Z1, V45-3), bounded as its other connects are. The preferred radio, when it's
	/// another one and the user didn't disconnect it, is remembered so it joins when it's back
	/// (`awayPreferredRadio`). A connect that fails leaves its reconnect loop to try again, with the
	/// preferred radio as it was (`restorePreferredAfterFailedStandIn`).
	func connectAsFirst(_ device: Device) async {
		// Claimed before any wait, so two tries at once don't overwrite each other's record.
		guard standInConnect == nil, mayConnectAsFirst(device) else { return }
		standInConnect = StandInConnect(
			deviceId: device.id,
			preferredId: PreferredRadio.peripheralId,
			preferredNum: PreferredRadio.nodeNum,
			userCancelled: userRequestedConnectionCancellation
		)
		defer {
			if standInConnect?.deviceId == device.id { standInConnect = nil }
		}
		if let preferredNum = awayPreferredRadio(replacedBy: device) {
			await MeshPackets.shared.setRadioAutoConnect(nodeNum: preferredNum, true)
		}
		Logger.transport.notice("🔗🔁 [Additional] No radio left for \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) to join; connecting it as the first radio")
		do {
			try await connect(to: device, connectTimeout: Self.additionalReconnectTimeout)
		} catch {
			// Mostly refused before its steps ran ("Already connected to a device", say): a failure
			// in the steps is logged by `connect` itself. Kept by macOS (T469).
			Logger.transport.notice("🔗🔁 [Additional] Connecting \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) as the first radio threw: \(error.localizedDescription, privacy: .public)")
		}
	}

	// MARK: - Remembered radios (T063)

	/// After the first radio connects, brings back the radios that were connected alongside
	/// it last time (`MyInfoEntity.autoConnect`): each waits for discovery to see it, as a radio
	/// that dropped does.
	func reconnectRememberedRadios() async {
		guard connectedRadioCount > 0 else { return }
		await awaitRememberedRadios()
	}

	/// Every remembered radio that isn't connected waits for discovery to see it (review V45-3), as
	/// `main`'s radio does at launch: with no radio connected the first one seen connects as the
	/// first radio, the others alongside. The preferred radio comes back through discovery's own
	/// auto-connect. With a radio connected, a wait already running for a radio discovery lists
	/// connects it now (T471).
	func awaitRememberedRadios() async {
		let connectedNums = Set(connectedRadios.compactMap(\.num))
		let remembered = await MeshPackets.shared.rememberedRadios(excluding: connectedNums)
		// What brings back which radio, at launch and after each first radio's connect (T469): one
		// line, kept by macOS, logged again only when it changes.
		let preferredId = PreferredRadio.peripheralId
		var radios: [String] = []
		for radio in remembered {
			guard radio.peripheralId != preferredId else {
				radios.append("\(radio.name) (\(radio.nodeNum.toHex()), \(radio.peripheralId), \(radio.transport.rawValue)): remembered, the preferred radio")
				continue
			}
			guard let device = device(for: radio) ?? placeholderDevice(for: radio), !isRadioConnected(device.id) else {
				radios.append("\(radio.name) (\(radio.nodeNum.toHex()), \(radio.peripheralId), \(radio.transport.rawValue)): remembered, connecting or without a device id")
				continue
			}
			let hadWait = additionalRadioReconnects[device.id] != nil
			scheduleAdditionalRadioReconnect(device)
			// A wait parked while Automatically Connect was off, for a radio discovery lists, joins the
			// radio connected now (T471): serial and Bonjour TCP report a radio found only once, and
			// turning the setting on connected the preferred radio rather than waking the waits.
			if hadWait, hasRadioToJoin, devices.contains(where: { $0.id == device.id }) {
				radioSeen(device.id)
			}
			let wait = additionalRadioReconnects[device.id] != nil ? "waits for discovery to see it" : "not waited for, its pairing was lost"
			radios.append("\(radio.name) (\(radio.nodeNum.toHex()), \(radio.peripheralId), \(radio.transport.rawValue)): remembered, \(wait)")
		}
		// The user's other radios, which only a Connect by hand brings back (W-02).
		let accountedFor = Set(remembered.map(\.nodeNum)).union(connectedNums)
		for record in await MeshPackets.shared.radioConnectRecords() {
			let radioNum = record.nodeNum
			guard radioNum != 0, let peripheralId = record.peripheralId, !peripheralId.isEmpty, peripheralId != preferredId,
				  !accountedFor.contains(radioNum), !isRadioConnected(nodeNum: radioNum) else { continue }
			let name = knownRadios.first { $0.nodeNum == radioNum }?.name ?? radioNum.toHex()
			let reason = radioNum == PreferredRadio.nodeNum ? "it has the preferred radio's number, but another device" : "it isn't remembered"
			radios.append("\(name) (\(radioNum.toHex()), \(peripheralId), \(record.transport ?? "no transport")): not brought back on its own, \(reason)")
		}
		let summary = "Preferred radio \(preferredId.isEmpty ? "none" : preferredId) (\(PreferredRadio.nodeNum.toHex())); Automatically Connect \(UserDefaults.autoconnectOnDiscovery ? "on" : "off"); "
			+ (radios.isEmpty ? "no other radio to bring back" : radios.sorted().joined(separator: "; "))
		guard summary != loggedRememberedSummary else { return }
		loggedRememberedSummary = summary
		Logger.transport.notice("🔗🔁 [Remembered] \(summary, privacy: .public)")
	}

	/// At launch, once the store's radios are known: a preferred radio whose device and number
	/// disagree, as older builds could leave them (T471), is put right, so discovery's auto-connect,
	/// `awaitsFirstRadio` and the remembered radios agree on which radio it is. For a number that's
	/// one of the user's radios, on a device that radio isn't known by:
	/// - a device another of the user's radios is known by, as a stand-in's MyInfo left it before
	///   its connect failed: the number becomes that radio's, the one discovery connects;
	/// - otherwise, while the radio is remembered (`MyInfoEntity.autoConnect`), the device becomes
	///   the one it last connected on, when that names it (Bluetooth, Bonjour TCP), not a serial
	///   port or manual TCP address (W-03). It then comes back as the preferred radio does, through
	///   discovery alone: a wait for it as a remembered radio ends, and one discovery lists already
	///   connects now, as discovery reports it once. Every way into this but the user's leaves the
	///   radio remembered: it came back alongside on another device. One the user disconnected
	///   alongside, with nothing else connected, keeps the preferred radio on its old device but
	///   isn't remembered, and isn't moved to the device it was disconnected on (W-02).
	/// Not with a radio connected or connecting as the first one, whose connect sets the preferred
	/// radio, nor for a number that isn't one of the user's radios, such as `main`'s radio before
	/// it connects with this version, nor with no preferred device. One radio's device and number
	/// always agree.
	func repairPreferredRadio() async {
		let radioNum = PreferredRadio.nodeNum
		guard radioNum > 0, !PreferredRadio.peripheralId.isEmpty, knownRadios.contains(where: { $0.nodeNum == radioNum }) else { return }
		let records = await MeshPackets.shared.radioConnectRecords()
		let oldId = PreferredRadio.peripheralId
		guard PreferredRadio.nodeNum == radioNum, !oldId.isEmpty, !hasRadioToJoin, standInConnect == nil else { return }
		let deviceId = UUID(uuidString: oldId)
		if let deviceId, radioNumsNow[deviceId] == radioNum || isRadioConnected(deviceId) { return }
		let record = records.first { $0.nodeNum == radioNum }
		guard record?.peripheralId != oldId else { return }
		if let deviceId, let other = knownNodeNums[deviceId], other != radioNum, knownRadios.contains(where: { $0.nodeNum == other }),
		   let otherRecord = records.first(where: { $0.nodeNum == other && $0.peripheralId == oldId }),
		   storedDeviceNamesRadio(deviceId, transport: otherRecord.transport) {
			PreferredRadio.nodeNum = other
			updateShownRadio()
			Logger.transport.notice("🔗🔁 [Launch] Preferred radio repaired: \(oldId, privacy: .public) is \(other.toHex(), privacy: .public)'s device, so that radio is the preferred one, not \(radioNum.toHex(), privacy: .public)")
			return
		}
		guard let storedId = record?.peripheralId, let newId = UUID(uuidString: storedId),
			  storedDeviceNamesRadio(newId, transport: record?.transport), (radioNumsNow[newId] ?? radioNum) == radioNum else {
			let lastDevice = "\(record?.peripheralId ?? "none") (\(record?.transport ?? "no transport"))"
			Logger.transport.notice("🔗🔁 [Launch] Preferred radio \(oldId, privacy: .public) (\(radioNum.toHex(), privacy: .public)) isn't a device that radio is known by; left as it is: its last device, \(lastDevice, privacy: .public), doesn't name it")
			return
		}
		guard record?.autoConnect == true else {
			Logger.transport.notice("🔗🔁 [Launch] Preferred radio \(oldId, privacy: .public) (\(radioNum.toHex(), privacy: .public)) isn't a device that radio is known by; left as it is: the radio isn't remembered, as after the user's Disconnect, so it isn't moved to \(storedId, privacy: .public)")
			return
		}
		PreferredRadio.peripheralId = storedId
		Logger.transport.notice("🔗🔁 [Launch] Preferred radio repaired: \(radioNum.toHex(), privacy: .public) was on \(oldId, privacy: .public), a device it isn't known by; now on \(storedId, privacy: .public), the one it last connected on")
		if connectAttempts[newId] == nil, let wait = additionalRadioReconnects.removeValue(forKey: newId) {
			wait.cancel()
			radioSightings.removeValue(forKey: newId)?.finish()
		}
		if awaitsFirstRadio, let listed = devices.first(where: { $0.id == newId }) {
			connectToPreferredDevice(device: listed)
		}
	}

	/// Whether stored device `deviceId` on `transport` names its radio: a Bluetooth peripheral or a
	/// Bonjour TCP service, not a serial port or a saved manual TCP address, where another radio
	/// may be now (`RadioDeviceIds.isByAddress`, W-03).
	private func storedDeviceNamesRadio(_ deviceId: UUID, transport: String?) -> Bool {
		switch transport.flatMap(TransportType.init(rawValue:)) {
		case .ble: true
		case .tcp: !ManualConnectionList.shared.connectionsList.contains { $0.id == deviceId }
		case .serial, nil: false
		}
	}

	/// At launch, once the store's radios are known: each of the user's radios (`knownRadios`) as
	/// the auto-connect decisions see it, its stored `autoConnect`, `peripheralId` and transport, and
	/// whether that device is the preferred radio's (T469). Kept by macOS.
	func logUsersRadiosAtLaunch() async {
		let records = await MeshPackets.shared.radioConnectRecords()
		let preferredId = PreferredRadio.peripheralId
		Logger.transport.notice("🔗🔁 [Launch] Preferred radio \(preferredId.isEmpty ? "none" : preferredId, privacy: .public) (\(PreferredRadio.nodeNum.toHex(), privacy: .public)); Automatically Connect \(UserDefaults.autoconnectOnDiscovery ? "on" : "off", privacy: .public); \(self.knownRadios.count) of the user's radios")
		for radio in knownRadios {
			let record = records.first { $0.nodeNum == radio.nodeNum }
			let autoConnect = record.map { $0.autoConnect ? "true" : "false" } ?? "no record"
			let peripheralId = record?.peripheralId ?? "none"
			let transport = record?.transport ?? "none"
			let isPreferred = !preferredId.isEmpty && peripheralId == preferredId
			Logger.transport.notice("🔗🔁 [Launch] \(radio.name, privacy: .public) (\(radio.nodeNum.toHex(), privacy: .public)): autoConnect \(autoConnect, privacy: .public), peripheralId \(peripheralId, privacy: .public), transport \(transport, privacy: .public), \(isPreferred ? "is" : "isn't", privacy: .public) the preferred radio's id")
		}
	}

	/// A remembered radio discovery hasn't seen and that has no saved address, until it does: its
	/// wait connects the device discovery reports.
	private func placeholderDevice(for remembered: MeshPackets.RememberedRadio) -> Device? {
		guard let id = UUID(uuidString: remembered.peripheralId) else { return nil }
		return Device(id: id, name: remembered.name, transportType: remembered.transport, identifier: id.uuidString, num: remembered.nodeNum)
	}

	/// A `Device` the transports can connect for a remembered radio: the discovered one, a saved
	/// manual (TCP) connection, or for BLE the peripheral id alone, which CoreBluetooth resolves
	/// without a scan.
	func device(for remembered: MeshPackets.RememberedRadio) -> Device? {
		guard let id = UUID(uuidString: remembered.peripheralId) else { return nil }
		if let discovered = devices.first(where: { $0.id == id }) ?? recentlyDiscoveredDevices[id] {
			return discovered
		}
		if let manual = ManualConnectionList.shared.connectionsList.first(where: { $0.id == id }) {
			return manual
		}
		guard remembered.transport == .ble else { return nil }
		return Device(id: id, name: remembered.name, transportType: .ble, identifier: id.uuidString, num: remembered.nodeNum)
	}

	// MARK: - Events

	/// Handles one event from a radio connected alongside the first one. Its data takes the
	/// same path as the first radio's (`processFromRadio`, scoped to the session). An error or a
	/// disconnect ends only this radio: a connect in progress retries or gives up as the first
	/// radio's would, and a connected radio is disconnected and, unless told otherwise,
	/// reconnected when it's back. So is one whose connect had finished its steps but not yet
	/// ended, as the first radio's is (T462).
	func didReceiveAdditional(_ event: ConnectionEvent, session: RadioSession) async {
		switch event {
		case .data(let fromRadio):
			await processFromRadio(fromRadio, session: session)
			await noteIngestedPacket()
			Task {
				await session.heartbeatResponseTimer?.cancel(withReason: "Data packet received")
				await session.heartbeatTimer?.reset(delay: .seconds(Self.heartbeatInterval))
			}
		case .logMessage(let message):
			didReceiveLog(message: message)
			Task {
				await session.heartbeatResponseTimer?.cancel(withReason: "Log message packet received")
				await session.heartbeatTimer?.reset(delay: .seconds(Self.heartbeatInterval))
			}
		case .rssiUpdate(let rssi):
			updateDevice(deviceId: session.device.id, key: \.rssi, value: rssi)
		case .error(let error), .errorWithoutReconnect(let error):
			Logger.transport.error("🔗➕ [Additional] \(session.device.name, privacy: .public) reported: \(error.localizedDescription, privacy: .public)")
			let reconnect: Bool
			if case .errorWithoutReconnect = event { reconnect = false } else { reconnect = true }
			if await handOverToConnect(error, session: session, cancelFullProcess: !reconnect) {
				return
			}
			await disconnectAdditionalRadio(session.device.id)
			if reconnect {
				scheduleAdditionalRadioReconnect(session.device)
			}
		case .disconnected(let shouldReconnect):
			if await handOverToConnect(AccessoryError.disconnected("Radio disconnected"), session: session, cancelFullProcess: !shouldReconnect) {
				return
			}
			await disconnectAdditionalRadio(session.device.id)
			if shouldReconnect {
				scheduleAdditionalRadioReconnect(session.device)
			}
		}
	}

	/// Hands a link error to `session`'s connect while its steps run, which retries or gives up.
	/// False when there's no connect, or its steps have finished and it won't act on the error
	/// (main #3034): the caller ends the radio's link itself.
	private func handOverToConnect(_ error: Error, session: RadioSession, cancelFullProcess: Bool) async -> Bool {
		guard let attempt = connectAttempts[session.device.id], attempt.session === session, let stepper = attempt.stepper else {
			return false
		}
		if await stepper.cancelCurrentlyExecutingStep(withError: error, cancelFullProcess: cancelFullProcess) {
			return true
		}
		Logger.transport.error("🔗➕ [Additional] \(session.device.name, privacy: .public)'s connect had already finished its steps; disconnecting it here")
		return false
	}
}
