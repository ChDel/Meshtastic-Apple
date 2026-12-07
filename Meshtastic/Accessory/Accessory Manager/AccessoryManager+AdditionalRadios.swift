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
	/// (review V11 W2), also one claimed and about to start (`firstConnectClaim`, T472). With none, a
	/// connect is the first radio's.
	var hasRadioToJoin: Bool {
		connectedRadioCount > 0 || hasFirstConnectInProgress || firstConnectClaim != nil
	}

	/// A radio is connected, or the first one's connect is running, for one joining alongside at the
	/// handshake gate and after its link is up: not a claim alone, whose connect may never start.
	var hasRadioConnectedOrConnectingFirst: Bool {
		connectedRadioCount > 0 || hasFirstConnectInProgress
	}

	/// `device` is another device of a radio that's connected: its Bluetooth peripheral while it's
	/// connected over USB, say (W-03). Connecting it would connect that radio twice: it isn't
	/// offered, and doesn't take the first place, where only its MyInfo would catch it; joining
	/// alongside, T154 does (T472). `device` itself isn't connected or connecting.
	func isOtherDeviceOfConnectedRadio(_ device: Device) -> Bool {
		!isRadioConnected(device.id) && isKnownRadioConnected(device)
	}

	/// The radio known for `device`, by its number (`device.num`, else `knownNodeNums`), is
	/// connected: by a session, so on another device while `device`'s own connect hasn't got one, as
	/// at the handshake gate (T472). Not for a serial port or manual TCP address, where another
	/// radio may be now (`RadioDeviceIds.isByAddress`): a first link there is checked once the radio
	/// reports its number (`handleMyInfo`).
	func isKnownRadioConnected(_ device: Device) -> Bool {
		guard !RadioDeviceIds.isByAddress(device), let radioNum = device.num ?? knownNodeNums[device.id] else { return false }
		return isRadioConnected(nodeNum: radioNum)
	}

	/// The first radio's place is empty while other radios are connected: it dropped, and no radio
	/// is connecting in it or has claimed it. A radio connecting now, coming back on its own or by
	/// the user's Connect, takes it rather than joining the others, so the app has a first radio
	/// again (T472). Not after the user's Disconnect of the first radio, whose place stays empty
	/// (D-19, T316), nor while it's out for a firmware update, during a switch or an update.
	var firstPlaceIsEmpty: Bool {
		activeConnection == nil && connectedRadioCount > 0 && !hasFirstConnectInProgress && firstConnectClaim == nil
			&& !userRequestedConnectionCancellation && !firstRadioReleasedForUpdate && !isSwitchingDevices && !otaInProgress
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
	/// own, and the others waiting in their reconnect loops. With several radios every one of them
	/// waits in a loop, at launch too (T472). None while Automatically Connect is off, when nothing
	/// brings them back (T470).
	var radiosComingBack: [Int64] {
		guard bringsRadiosBack else { return [] }
		var radios = additionalRadioReconnects.keys.compactMap { knownNodeNums[$0] }
		if let first = firstRadioComingBack, activeConnection == nil, !radios.contains(first),
		   shouldAutomaticallyConnectToPreferredPeripheralAfterError, !userRequestedConnectionCancellation {
			radios.append(first)
		}
		return radios
	}

	/// Adds `device` alongside the connected radios (W-12), or the one connecting as the first radio
	/// (T472): the others stay connected. The caller shows it (`selectWindowRadio`): the one window
	/// switches to it on iPhone and iPad; on the Mac it opens in its own window once connected.
	/// `connectTimeout` bounds a connect to a radio discovery doesn't list (`connectTarget(for:)`).
	/// Throws when it can't connect alongside. When the radio it was to join goes before its turn,
	/// its connect failing, say, it connects as the first radio instead; that connect doesn't throw,
	/// its row says why it failed, as for any first radio. `start` is the user's, for the radio
	/// whose row's Connect this is, if it is (T474).
	func addRadio(_ device: Device, connectTimeout: Duration? = nil, startedBy start: ConnectStart = .user(radio: nil)) async throws {
		for tries in 1... {
			do {
				try await connectAdditionalRadio(device, connectTimeout: connectTimeout, startedBy: start)
				return
			} catch is NoRadioToJoinError where tries < 3 {
				Logger.transport.notice("🔗➕ [Additional] No radio left for \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) to join after its wait for the gate; connecting it as the first radio")
			}
		}
	}

	/// The first radio's place emptied, or stays empty past a firmware update (T472): the one window
	/// keeps showing that radio for `firstPlaceWindowGrace`, as it comes back, then shows another
	/// connected radio rather than none (`oneWindowRadio`). Redrawn when the time is up.
	func noteFirstPlaceEmptied() {
		firstPlaceEmptiedAt = .now
		firstPlaceWindowGraceTask?.cancel()
		firstPlaceWindowGraceTask = Task { @MainActor [weak self] in
			try? await Task.sleep(for: Self.firstPlaceWindowGrace)
			guard !Task.isCancelled, let self, self.activeConnection == nil else { return }
			self.objectWillChange.send()
		}
	}

	/// How long the one window keeps showing a first radio that dropped, or is back from a firmware
	/// update, before it shows another connected radio: long enough for a reboot or a brief drop.
	static let firstPlaceWindowGrace: Duration = .seconds(60)

	/// Disconnects radio `deviceId` for the user, the first radio or another (D-19): it isn't
	/// brought back, now or at a later launch, until the user connects it again (W-02, T472), and its
	/// window stays, showing it off with Connect. Without the first radio the others stay
	/// connected and none takes its place (T316).
	func disconnectRadio(_ deviceId: UUID) async {
		if activeConnection?.device.id == deviceId || connectAttempts[deviceId]?.isFirst == true {
			try? await disconnectFirstRadio(accessoryManager: self)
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

	/// Fills `knownNodeNums` from the store's radios, at launch (review V11 W7): every device each
	/// has connected on (`RadioDevices`, T473). What was known before that record is added to it
	/// first: each radio's last device in the store, and the preferred radio's device, which can be
	/// its Bluetooth peripheral when the store has its serial port.
	func seedKnownNodeNums() async {
		let records = await MeshPackets.shared.radioConnectRecords()
		for record in records {
			guard record.nodeNum != 0, let id = record.peripheralId.flatMap(UUID.init(uuidString:)) else { continue }
			RadioDevices.seed(RadioDevices.Entry(id: id, kind: storedDeviceKind(id, transport: record.transport)), for: record.nodeNum, store: radioDevicesStore)
		}
		let preferredNum = PreferredRadio.nodeNum
		if preferredNum != 0, records.contains(where: { $0.nodeNum == preferredNum }), let id = UUID(uuidString: PreferredRadio.peripheralId) {
			let transport = records.first { $0.peripheralId == PreferredRadio.peripheralId }?.transport
			if transport != nil || UserDefaults.isPairedPeripheral(id) || isSavedManualConnection(id) {
				RadioDevices.seed(RadioDevices.Entry(id: id, kind: storedDeviceKind(id, transport: transport)), for: preferredNum, store: radioDevicesStore)
			}
		}
		for (radioNum, entries) in RadioDevices.all(store: radioDevicesStore) {
			for entry in entries where knownNodeNums[entry.id] == nil {
				knownNodeNums[entry.id] = radioNum
			}
		}
	}

	/// The kind of device `id`, a radio's device the store or the preferred radio has, by the
	/// transport stored with it (T473). A saved manual connection is an address. With no transport,
	/// as in a store from `main`: Bluetooth only for an id that looks like CoreBluetooth's, else
	/// unknown, kept out of `bluetoothTarget(for:)` until it connects again.
	private func storedDeviceKind(_ id: UUID, transport: String?) -> RadioDevices.Kind {
		switch transport.flatMap(TransportType.init(rawValue:)) {
		case .serial?: return .serial
		case .tcp?: return isSavedManualConnection(id) ? .manualTCP : .tcp
		case .ble?: return .ble
		case nil:
			if isSavedManualConnection(id) { return .manualTCP }
			return RadioDevices.looksLikeBluetoothId(id) ? .ble : .unknown
		}
	}

	private func isSavedManualConnection(_ id: UUID) -> Bool {
		ManualConnectionList.shared.connectionsList.contains { $0.id == id }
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
				nameMatchedDevices.removeValue(forKey: deviceId)
			}
			radioRemoved.send(RadioRemoval(nodeNum: radio, deviceIds: deviceIds))
			RadioRenumbers.forget(radio)
		}
		// The devices each radio connected on go with it (T473).
		for radio in Set(RadioDevices.all(store: radioDevicesStore).keys).subtracting(stored) where !isRadioConnected(nodeNum: radio) {
			RadioDevices.forget(radio, store: radioDevicesStore)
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

	/// After a firmware update of `device`, done or not (its sheet closed): with one radio, the
	/// preferred radio comes back through discovery, as on `main` (the updater restarts it); with
	/// several, or another radio, through its reconnect (T472). The first radio no longer holds its
	/// place, so a radio alongside that drops isn't held back if it doesn't come back (review V14 P4).
	func reclaimRadioAfterUpdate(_ device: Device) {
		radiosReleasedForUpdate.remove(device.id)
		if device.id.uuidString == PreferredRadio.peripheralId {
			firstRadioReleasedForUpdate = false
			// It reboots: the one window keeps it for a while, as after a drop (T472).
			noteFirstPlaceEmptied()
		}
		guard reconnectsEveryRadio || !isPreferredRadiosDevice(device.id), !isRadioConnected(device.id) else { return }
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
	/// the first one, claimed first so a radio coming back at the same moment joins it instead
	/// (`firstConnectClaim`, T472). So it does with others connected while the first radio's place
	/// is empty after a drop (`firstPlaceIsEmpty`). `connectTimeout` bounds the transport connect
	/// for automatic attempts and for a radio discovery doesn't list; otherwise a user's tap waits
	/// as long as the transport does. Throws when a radio alongside didn't connect,
	/// `NoRadioToJoinError` when the radio it was to join went before its turn, or the first
	/// radio's place emptied meanwhile. `start` says who asked: a wait on its own (T473), or the user.
	func connectAdditionalRadio(_ device: Device, connectTimeout: Duration? = nil, startedBy start: ConnectStart = .user(radio: nil)) async throws {
		let takesFirstPlace = !hasRadioToJoin || (firstPlaceIsEmpty && !isOtherDeviceOfConnectedRadio(device))
		if hasRadioToJoin {
			guard !isRadioConnected(device.id) else {
				throw AccessoryError.connectionFailed("This radio is already connected")
			}
			guard canConnectAnotherRadio else {
				throw AccessoryError.connectionFailed(String.localizedStringWithFormat("You can connect up to %d radios at once.".localized, Self.maxConnectedRadios))
			}
		}
		if takesFirstPlace {
			firstConnectClaim = device.id
			defer {
				if firstConnectClaim == device.id { firstConnectClaim = nil }
			}
			try await connect(to: device, connectTimeout: connectTimeout, startedBy: start)
			return
		}
		Logger.transport.notice("🔗➕ [Additional] Connecting \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) alongside \(self.activeConnection?.device.name ?? "?", privacy: .public)")
		try await connect(to: device, asFirst: false, connectTimeout: connectTimeout, startedBy: start)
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

	/// Whether radio `radioNum` comes back on its own (`MyInfoEntity.autoConnect`), with the user's
	/// Disconnect recorded on its own (`radiosDisconnectedByUser`, T472): false for the user's
	/// Disconnect, or a radio that's gone (a removal, a factory reset that cleared its bonds); true
	/// for the user's Connect.
	func setRadioRemembered(_ radioNum: Int64, _ remembered: Bool) async {
		UserDefaults.standard.noteRadio(radioNum, disconnectedByUser: !remembered)
		await MeshPackets.shared.setRadioAutoConnect(nodeNum: radioNum, remembered)
	}

	/// Disconnects one additional radio. The first radio and the others are unaffected.
	/// `byUser` also stops any automatic reconnect for it, now and, but for `recordingDisconnect`
	/// false (Clear App Data, Restore Backup, which replace the store), at the next launch.
	func disconnectAdditionalRadio(_ deviceId: UUID, byUser: Bool = false, forUpdate: Bool = false, recordingDisconnect: Bool = true) async {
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
			// Sticky: a drop handled while the user's stop of it awaits doesn't clear it.
			attempt.stoppedByUser = attempt.stoppedByUser || byUser
			await attempt.stepper?.cancelCurrentlyExecutingStep(withError: AccessoryError.disconnected("Radio disconnected"), cancelFullProcess: true)
		}
		guard let session = additionalRadios.removeValue(forKey: deviceId) else {
			// Not connected (dropped, or its connect not past Step 1): not brought back at the next
			// launch either, by its known number (review V17 U2).
			if byUser, !forUpdate, recordingDisconnect, let autoConnectRadio {
				await setRadioRemembered(autoConnectRadio, false)
			}
			if connectAttempts[deviceId] != nil {
				updateDevice(deviceId: deviceId, key: \.connectionState, value: .disconnected)
			}
			return
		}
		if byUser, !forUpdate, recordingDisconnect, let autoConnectRadio {
			await setRadioRemembered(autoConnectRadio, false)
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
		// The user's stop: a connect of it on another device that's just ending doesn't remember it
		// again (`recordConnected`, T472), one as the first radio included, which this doesn't stop.
		for attempt in connectAttempts.values where attempt.device.id != deviceId && radioNumsNow[attempt.device.id] == radioNum {
			attempt.stoppedByUser = true
		}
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
	/// replace the store, so nothing may connect into it meanwhile. Not recorded as the user's
	/// Disconnects (T472).
	func disconnectAllAdditionalRadios() async {
		let radios = Set(additionalRadios.keys)
			.union(additionalRadioReconnects.keys)
			.union(connectAttempts.values.filter { !$0.isFirst }.map(\.device.id))
		for deviceId in radios {
			await disconnectAdditionalRadio(deviceId, byUser: true, recordingDisconnect: false)
		}
	}

	// MARK: - Reconnect (T063, review V45-2, T472)

	/// Brings back radio `radio`, by default the one known on `device`, on every device it has
	/// connected on (T473): a wait on `device` (`waitToReconnect(on:)`), and one on each other device
	/// it's remembered on (`RadioDevices`), its Bluetooth peripheral once its USB cable is out, say.
	/// Whichever discovery sees first connects it; the others hold while it connects
	/// (`isRadioConnecting`) and end once it's connected (`endOtherWaits`). On a serial port or a
	/// manual TCP address only the radio there counts, once it reports its number (W-03). Not on any
	/// of its devices once its pairing was lost this session (T462). Which devices it waits on is
	/// logged when that changes; macOS keeps the line.
	func scheduleAdditionalRadioReconnect(_ device: Device, radio: Int64? = nil) {
		let radioNum = radio ?? device.num ?? knownNodeNums[device.id]
		if let radioNum, !reconnectSuspendedRadios.contains(device.id), isPairingLost(ofRadio: radioNum) {
			Logger.transport.info("🔗🔁 [Additional] Not bringing back \(device.name, privacy: .public): its pairing was lost on another device it's known by")
			return
		}
		let waitsBefore = radioNum.map { waitedDevices(of: $0) } ?? []
		waitToReconnect(on: device)
		guard let radioNum, !reconnectSuspendedRadios.contains(device.id), !isRadioConnected(nodeNum: radioNum) else { return }
		for other in reconnectDevices(ofRadio: radioNum, name: device.name) where other.id != device.id && !isRadioConnected(other.id) {
			if knownNodeNums[other.id] == nil {
				knownNodeNums[other.id] = radioNum
			}
			waitToReconnect(on: other)
		}
		let waits = waitedDevices(of: radioNum)
		guard waits.count > 1, waits != waitsBefore else { return }
		let name = knownRadios.first { $0.nodeNum == radioNum }?.name ?? device.name
		Logger.transport.notice("🔗🔁 [Additional] \(name, privacy: .public) (\(radioNum.toHex(), privacy: .public)) waits to come back on every device it has connected on: \(self.waitedDevicesDescription(of: radioNum), privacy: .public)")
	}

	/// The devices radio `radioNum` waits on, in a fixed order.
	func waitedDevices(of radioNum: Int64) -> [UUID] {
		RadioDeviceIds.devices(of: radioNum, among: additionalRadioReconnects.keys, nodeNums: knownNodeNums)
	}

	/// The devices radio `radioNum` waits on, each with how it reaches the radio, for the log (T473).
	func waitedDevicesDescription(of radioNum: Int64) -> String {
		let kinds = Dictionary(RadioDevices.devices(of: radioNum, store: radioDevicesStore).map { ($0.id, $0.kind.rawValue) }) { first, _ in first }
		return waitedDevices(of: radioNum).map { "\($0.uuidString) (\(kinds[$0] ?? "unrecorded"))" }.joined(separator: ", ")
	}

	/// The devices radio `radioNum` can come back on, one for each it has connected on
	/// (`RadioDevices`), the last one first (T473): as discovery lists it, or a saved manual
	/// connection; else by its id, which a Bluetooth connect resolves without a scan and discovery's
	/// sighting of a serial port or a Bonjour service matches. Not a manual TCP address that's no
	/// longer saved.
	func reconnectDevices(ofRadio radioNum: Int64, name: String) -> [Device] {
		let remembered = RadioDevices.devices(of: radioNum, store: radioDevicesStore).compactMap { entry -> Device? in
			if let listed = devices.first(where: { $0.id == entry.id }) ?? recentlyDiscoveredDevices[entry.id] {
				return listed
			}
			if let manual = ManualConnectionList.shared.connectionsList.first(where: { $0.id == entry.id }) {
				return manual
			}
			guard entry.kind != .manualTCP else { return nil }
			// Of an unknown kind, as a port, the safer guess: discovery lists it as it is before it's
			// connected.
			return Device(id: entry.id, name: name, transportType: entry.kind.transport ?? .serial, identifier: entry.id.uuidString, num: radioNum)
		}
		// Recognised by its Bluetooth name this session, as discovery lists it (T474).
		let recognised = nameMatchedDevices.filter { $0.value == radioNum }.keys.sorted { $0.uuidString < $1.uuidString }
			.filter { id in !remembered.contains { $0.id == id } }
			.compactMap { id in devices.first { $0.id == id } ?? recentlyDiscoveredDevices[id] }
		return remembered + recognised
	}

	/// Radio `radioNum` is connecting, or claimed for a connect as the first radio, on a device
	/// other than `deviceId` (T473): a wait on another device it's known by that saw it first, or the
	/// user's Connect. By the radio on each device (`radioNumsNow`); on a serial port or a manual TCP
	/// address whose radio hasn't reported its number yet, the one last known there, so its other
	/// waits hold until it does rather than connect it twice.
	func isRadioConnecting(_ radioNum: Int64, onDeviceOtherThan deviceId: UUID?) -> Bool {
		let nums = radioNumsNow
		// Not once a try there has failed or found another radio, while it ends (T473).
		return Set(connectAttempts.keys).union([firstConnectClaim].compactMap { $0 })
			.contains { $0 != deviceId && !isLeftAlone($0) && (nums[$0] ?? knownNodeNums[$0]) == radioNum }
	}

	/// Nothing connects serial port or manual TCP address `device` on its own until it's unplugged
	/// and plugged in again (`devicesLeftUntilLost`, `isLeftAlone`, T473): an automatic connect there
	/// ended before a radio answered, or the radio that did may not connect on its own; or a radio's
	/// row's Connect on a serial port did, the radio that answered not being the row's (T474). Kept
	/// with the identity of the plug-in that was tried (`Device.plugIdentity`). A radio's wait on it
	/// holds meanwhile, its waits on other devices don't hold for it, and its row's Connect takes
	/// another of its devices (`connectTarget(for:)`).
	func leaveUntilLost(_ device: Device) {
		if let identity = device.plugIdentity ?? devices.first(where: { $0.id == device.id })?.plugIdentity {
			leftAlonePlugIdentities[device.id] = identity
		}
		guard devicesLeftUntilLost.insert(device.id).inserted else { return }
		objectWillChange.send()
		Logger.transport.notice("🔗🔁 [Additional] Nothing to connect on \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)); not tried again, on its own or by a radio's Connect, until it's unplugged or gone (T473, T474)")
	}

	/// Whether radio `radioNum`, which answered an automatic connect on a serial port or manual TCP
	/// address, may connect there (T473): the radio the connect was for (`expected`), or another of
	/// the user's radios (`knownRadios`, or the store's before they're loaded), the same radio
	/// renumbered by a firmware update included (by its hardware id, `hardwareId`); not a radio the
	/// user disconnected (`radiosDisconnectedByUser`), which stays off until Connect, nor a stranger's.
	func mayConnectOnItsOwn(_ radioNum: Int64, for expected: Int64?, hardwareId: Data) async -> Bool {
		let disconnected = UserDefaults.standard.radiosDisconnectedByUser
		var radios = Set(knownRadios.map(\.nodeNum))
		if !knownRadiosLoaded {
			radios.formUnion(await MeshPackets.shared.radiosConnectedWithThisVersion().map(\.nodeNum))
		}
		let isUsers = { (num: Int64) in !disconnected.contains(num) && (num == expected || radios.contains(num)) }
		if isUsers(radioNum) { return true }
		guard !hardwareId.isEmpty, let stored = await MeshPackets.shared.radioNum(hardwareId: hardwareId), stored != radioNum else { return false }
		return isUsers(stored)
	}

	/// Whether radio `radioNum`, which answered a connect `start` started on `device`, is left alone:
	/// its link goes, and nothing is recorded for it. Started on its own on a serial port or manual
	/// TCP address, or on a Bluetooth device recognised by its name (`nameMatched`, T474), one that
	/// may not connect on its own (`mayConnectOnItsOwn`, T473). By a radio's row's Connect, on a
	/// serial port or manual TCP address, a radio other than the row's, the same radio renumbered by
	/// a firmware update aside (T474). Add a Radio, a pick from the radios found and a manual
	/// connection connect whatever radio answers.
	func refusesRadio(_ radioNum: Int64, startedBy start: ConnectStart, on device: Device, nameMatched: Bool, hardwareId: Data) async -> Bool {
		switch start {
		case .automatic(let expected):
			guard RadioDeviceIds.isByAddress(device) || nameMatched else { return false }
			return !(await mayConnectOnItsOwn(radioNum, for: expected, hardwareId: hardwareId))
		case .user(let requested?):
			guard RadioDeviceIds.isByAddress(device), radioNum != requested else { return false }
			guard !hardwareId.isEmpty, let stored = await MeshPackets.shared.radioNum(hardwareId: hardwareId) else { return true }
			return stored != requested
		case .user(nil):
			return false
		}
	}

	/// Radio `radioNum`'s pairing was lost this session, or a PIN this platform can't enter stopped
	/// it, on any device it's known by (T462): nothing brings it back on its own on any of them, as
	/// with one radio (T473).
	func isPairingLost(ofRadio radioNum: Int64) -> Bool {
		reconnectSuspendedRadios.contains { knownNodeNums[$0] == radioNum }
	}

	/// Brings back a radio as `main` brings back its radio: it connects when discovery lists it,
	/// alongside the connected radios, or as the first radio when there's none to join or the first
	/// radio's place is empty after a drop (`firstPlaceIsEmpty`), until it's back or the user
	/// disconnects it. With several radios every one of them comes back this way,
	/// at launch and after a drop, the first radio and the preferred one included, each on its own:
	/// none waits for another (T472). Discovery goes on while it waits (`stopDiscoveryWhenUnneeded`).
	/// A connect that fails tries again a moment later while discovery still lists it, as `main`'s
	/// restarted discovery reports the radios it knows again. Nothing connects while automatic
	/// connecting is off, as on `main`, nor once its pairing is lost (`reconnectSuspendedRadios`).
	/// It ends once its radio is connected on any device it's known by (W-03). One wait per device:
	/// `scheduleAdditionalRadioReconnect` starts one on each device of the radio (T473).
	private func waitToReconnect(on device: Device) {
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
				// Connected another way while it paused after a try, on the device of a wait whose try
				// was running as its radio connected elsewhere, say (`endOtherWaits`): it ends now,
				// not at its next sighting (T472).
				if let radioNum, self.isRadioConnected(nodeNum: radioNum) {
					Logger.transport.info("🔗🔁 [Additional] \(device.name, privacy: .public) is connected another way; its wait on \(device.id.uuidString, privacy: .public) ends")
					return
				}
				// A serial port or manual TCP address left alone waits until it's lost and found again,
				// unplugged and back, say (T473).
				if !self.devices.contains(where: { $0.id == device.id }) || !UserDefaults.autoconnectOnDiscovery || self.isLeftAlone(device.id) {
					guard await nextSighting.next() != nil else { return }
				}
				guard !Task.isCancelled, let thisLoop = handle.task, self.additionalRadioReconnects[device.id] == thisLoop else { return }
				if self.activeConnection?.device.id == device.id || self.additionalRadios[device.id] != nil { return }
				guard UserDefaults.autoconnectOnDiscovery else {
					hold("Automatically Connect is off in App Settings")
					continue
				}
				guard !self.isLeftAlone(device.id) else {
					hold("nothing there it may connect on its own answered; tried again once it's unplugged and back")
					continue
				}
				// As discovery knows it now: a TCP radio's current address, say.
				let target = self.devices.first { $0.id == device.id } ?? self.recentlyDiscoveredDevices[device.id] ?? device
				// Connected another way, over Bluetooth after its cable was unplugged, say: it's back,
				// and on its serial port or manual TCP address whatever radio is there now isn't it
				// (W-03). Not connected twice (T472).
				if let radioNum, self.isRadioConnected(nodeNum: radioNum) {
					Logger.transport.info("🔗🔁 [Additional] \(device.name, privacy: .public) is connected another way; its wait on \(device.id.uuidString, privacy: .public) ends")
					return
				}
				// After its own connect failed it waits longer than after losing its turn to another
				// radio, so a radio in range that keeps failing doesn't keep the others from the
				// first place (T472).
				var pause = Self.reconnectRetryPause
				// A connect of it that's running (as the first radio, or the user's) is waited for
				// rather than ending the loop, so one that fails is tried again (review V13 Z1). So is
				// one on another device it's known by: its wait there saw it first, say (T473).
				let connectingElsewhere = radioNum.map { self.isRadioConnecting($0, onDeviceOtherThan: device.id) } ?? false
				if self.connectAttempts[device.id] == nil, !connectingElsewhere {
					if self.mayConnectAsFirst(target) {
						lastHold = nil
						// No radio left for it to join (review V13 Z1), or the first radio's place
						// empty after a drop (T472): it comes back as the first radio.
						await self.connectAsFirst(target, radio: radioNum)
						if self.activeConnection?.device.id == device.id { return }
						if self.radioConnectErrors[device.id] != nil {
							pause = Self.reconnectFailurePause
						}
					} else if self.hasRadioToJoin {
						if self.canConnectAnotherRadio {
							lastHold = nil
							do {
								try await self.connectAdditionalRadio(target, connectTimeout: Self.additionalReconnectTimeout, startedBy: .automatic(radio: radioNum))
								// A drop as its connect was ending disconnected it again, and left
								// bringing it back to this loop (T462).
								if self.additionalRadios[device.id] != nil {
									Logger.transport.info("🔗🔁 [Additional] Reconnected \(device.name, privacy: .public)")
									return
								}
							} catch is NoRadioToJoinError {
								// The radio it was to join went while it waited for the gate: it takes
								// the first place now, before that radio's wait tries it again.
								Logger.transport.notice("🔗🔁 [Additional] No radio left for \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) to join after its wait for the gate; trying it as the first radio")
								continue
							} catch {
								Logger.transport.notice("🔗🔁 [Additional] Reconnect to \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) failed: \(error.localizedDescription, privacy: .public)")
								pause = Self.reconnectFailurePause
							}
						} else {
							hold("\(Self.maxConnectedRadios) radios are connected")
						}
					} else {
						hold(self.reasonNotConnectingAsFirst(target))
					}
				} else {
					hold(self.connectAttempts[device.id] != nil ? "a connect of it is running" : "it's connecting on another device it's known by")
				}
				try? await Task.sleep(for: pause)
			}
		}
		handle.task = loop
		additionalRadioReconnects[device.id] = loop
		radioSightings[device.id] = sighting
		if !isSwitchingDevices {
			startDiscovery()
		}
	}

	/// How long a radio waiting to come back waits before trying again after it didn't get its turn:
	/// another radio was connecting, say.
	static let reconnectRetryPause: Duration = .seconds(1)

	/// How long a radio waiting to come back waits after its own connect failed (T472): long enough
	/// for another radio seen meanwhile to take the first place.
	static let reconnectFailurePause: Duration = .seconds(5)

	/// Discovery saw radio `deviceId`: one waiting to come back connects now (review V45-2).
	func radioSeen(_ deviceId: UUID) {
		radioSightings[deviceId]?.yield()
	}

	/// The radio on `device` connected: its waits on the other devices it's known by end now (T472),
	/// rather than at their next sighting, which kept discovery on. Their entries go, not cancelled,
	/// as a wait's own connect does; one waiting for a sighting ends at once, one pausing after a try
	/// when it wakes, and stops discovery if nothing else needs it. One whose device has a connect
	/// running ends after it, as its radio is connected another way. On a serial port or manual TCP
	/// address, by the number the radio there reported (W-03).
	func endOtherWaits(ofRadioOn device: Device) {
		guard let radioNum = radioNumsNow[device.id] else { return }
		for deviceId in RadioDeviceIds.devices(of: radioNum, among: additionalRadioReconnects.keys, nodeNums: knownNodeNums)
		where deviceId != device.id && connectAttempts[deviceId] == nil {
			Logger.transport.notice("🔗🔁 [Additional] \(device.name, privacy: .public) connected on \(device.id.uuidString, privacy: .public); its wait on \(deviceId.uuidString, privacy: .public) ends")
			additionalRadioReconnects.removeValue(forKey: deviceId)
			radioSightings.removeValue(forKey: deviceId)?.finish()
		}
	}

	/// Forgets why the radio on `device` last failed to connect, on every device it's known by, as a
	/// connect of it starts and once it's connected (T472): its row doesn't read an older failure on
	/// another device. On a serial port or manual TCP address, only that device's until the radio
	/// there has reported its number (W-03).
	func clearConnectErrors(of device: Device) {
		radioConnectErrors.removeValue(forKey: device.id)
		guard let radioNum = radioNumsNow[device.id] ?? (RadioDeviceIds.isByAddress(device) ? nil : device.num) else { return }
		for deviceId in RadioDeviceIds.devices(of: radioNum, among: radioConnectErrors.keys, nodeNums: knownNodeNums) {
			radioConnectErrors.removeValue(forKey: deviceId)
		}
	}

	/// Automatically Connect was turned on or off in App Settings (T470). Off, the reconnect loops
	/// wait on without connecting and their radios read as off, with Connect (`bringsRadiosBack`).
	/// On again, what discovery lists now connects, as when discovery first sees it: with one
	/// radio, the preferred radio, on any of its devices listed, as discovery's own auto-connect
	/// would (T473); otherwise every wait whose
	/// radio is listed is woken, and the first to connect takes the first place, the others join it
	/// (T472). The others go on waiting to be seen; scanning starts again if it stopped while nothing
	/// could connect the first radio. The views and the radio shown follow either way.
	func automaticConnectChanged() {
		objectWillChange.send()
		updateShownRadio()
		Logger.transport.notice("🔗🔁 [Additional] Automatically Connect \(self.bringsRadiosBack ? "on" : "off", privacy: .public); \(self.additionalRadioReconnects.count) radios waiting to come back")
		guard bringsRadiosBack else { return }
		if !isSwitchingDevices, awaitsFirstRadio || !additionalRadioReconnects.isEmpty {
			startDiscovery()
		}
		if !isSwitchingDevices, awaitsFirstRadio, let preferred = preferredRadioDeviceFound() {
			connectToPreferredDevice(device: preferred)
			return
		}
		for (deviceId, sighting) in radioSightings where devices.contains(where: { $0.id == deviceId }) {
			sighting.yield()
		}
	}

	/// After a connect of radio `deviceId` ended with a lost bond or a PIN this platform can't
	/// enter, which no retry fixes: nothing brings it back on its own for the rest of the app
	/// session (T462), on any device it's known by (T473). Its reconnect loops end: their entries
	/// go, not cancelled, since one may be the task running that connect. The user can still
	/// connect it.
	func suspendAutomaticReconnect(of deviceId: UUID) {
		reconnectSuspendedRadios.insert(deviceId)
		let others = knownNodeNums[deviceId].map { waitedDevices(of: $0) } ?? []
		for waitId in Set(others).union([deviceId]) {
			additionalRadioReconnects.removeValue(forKey: waitId)
			radioSightings.removeValue(forKey: waitId)?.finish()
		}
	}

	/// A reconnect loop's own task, set as it's created.
	private final class ReconnectLoopHandle {
		var task: Task<Void, Never>?
	}

	/// How long one automatic connect attempt waits for the transport.
	static let additionalReconnectTimeout: Duration = .seconds(20)

	/// Whether a radio waiting to come back may connect as the first radio (review V13 Z1): nothing
	/// else is connected or connecting, so it has no radio to join, or the first radio's place is
	/// empty after a drop with room for one more radio, and it isn't another device of a radio
	/// that's connected (`firstPlaceIsEmpty`, `isOtherDeviceOfConnectedRadio`, T472); and nothing is
	/// connecting it already, nor another radio as the first one (`firstConnectClaim`). Not during a
	/// device switch or an OTA, while the first radio is out for a firmware update, whose place that
	/// is, or while the store is being replaced (review V14 P2). The caller checks that discovery
	/// sees it.
	func mayConnectAsFirst(_ device: Device) -> Bool {
		(!hasRadioToJoin || (firstPlaceIsEmpty && canConnectAnotherRadio && !isOtherDeviceOfConnectedRadio(device))) && firstConnectClaim == nil && !isSwitchingDevices
			&& !otaInProgress && !firstRadioReleasedForUpdate && !(appState?.isDatabaseResetting ?? false) && connectAttempts[device.id] == nil
	}

	/// Why `mayConnectAsFirst(device)` is false, for the log (T469).
	func reasonNotConnectingAsFirst(_ device: Device) -> String {
		if hasRadioToJoin { return "a radio is connected or connecting" }
		if firstConnectClaim != nil { return "another radio is connecting as the first radio" }
		if isSwitchingDevices { return "a radio switch is running" }
		if otaInProgress { return "a firmware update is running" }
		if firstRadioReleasedForUpdate { return "the first radio is out for a firmware update" }
		if appState?.isDatabaseResetting ?? false { return "the store is being replaced" }
		return "a connect of it is running"
	}

	/// Connects `device`, a radio waiting to come back with no radio to join or with the first
	/// radio's place empty (`firstPlaceIsEmpty`), as the first radio (review V13 Z1, V45-3, T472),
	/// bounded as its other connects are. Whichever radio discovery sees first takes the first
	/// place; the others join it. A connect that fails leaves its reconnect loop to try again.
	/// Started on its own, for `radio` when it's known (T473).
	func connectAsFirst(_ device: Device, radio: Int64? = nil) async {
		// Claimed before any wait: two waits seeing their radios at once would otherwise both start a
		// connect as the first radio, and one would fail as "Already connected".
		guard mayConnectAsFirst(device) else { return }
		let why = hasRadioToJoin ? "The first radio's place is empty" : "No radio left to join"
		firstConnectClaim = device.id
		defer {
			if firstConnectClaim == device.id { firstConnectClaim = nil }
		}
		Logger.transport.notice("🔗🔁 [Additional] \(why, privacy: .public): connecting \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) as the first radio")
		do {
			try await connect(to: device, connectTimeout: Self.additionalReconnectTimeout, startedBy: .automatic(radio: radio))
		} catch {
			// Mostly refused before its steps ran ("Already connected to a device", say): a failure
			// in the steps is logged by `connect` itself. Kept by macOS (T469).
			Logger.transport.notice("🔗🔁 [Additional] Connecting \(device.name, privacy: .public) (\(device.id.uuidString, privacy: .public)) as the first radio threw: \(error.localizedDescription, privacy: .public)")
		}
	}

	// MARK: - Remembered radios (T063)

	/// After the first radio connects, brings back the user's other radios that aren't connected
	/// (`MyInfoEntity.autoConnect`): each waits for discovery to see it, as a radio that dropped does.
	func reconnectRememberedRadios() async {
		guard connectedRadioCount > 0 else { return }
		await awaitRememberedRadios()
	}

	/// Every one of the user's radios that the user hasn't disconnected (`MyInfoEntity.autoConnect`)
	/// and isn't connected waits for discovery to see it (review V45-3), as `main`'s radio does at
	/// launch, on every device it has connected on (T473): with no radio connected the first one seen
	/// connects as the first radio, the others alongside. With several radios the preferred radio
	/// waits as the others do, and none waits for another (T472); with one, it comes back through
	/// discovery's own auto-connect, as on `main`, on any of its devices.
	/// With a radio connected, a wait already running for a radio discovery lists connects it now
	/// (T471). Once the store is ready and the radios were remembered once (`rememberedRadiosMigration`).
	func awaitRememberedRadios() async {
		await StoreUpgrade.waitUntilFinished()
		await rememberedRadiosMigration?.value
		await refreshKnownRadios()
		let everyRadio = reconnectsEveryRadio
		let connectedNums = Set(connectedRadios.compactMap(\.num))
		let remembered = await MeshPackets.shared.rememberedRadios(excluding: connectedNums)
		// What brings back which radio, at launch and after each first radio's connect (T469): one
		// line, kept by macOS, logged again only when it changes.
		let preferredId = PreferredRadio.peripheralId
		var radios: [String] = []
		for radio in remembered {
			guard everyRadio || !isPreferredRadio(radio.nodeNum, peripheralId: radio.peripheralId) else {
				radios.append("\(radio.name) (\(radio.nodeNum.toHex()), \(radio.peripheralId), \(radio.transport.rawValue)): the preferred radio, which discovery connects")
				continue
			}
			// It waits on every device it has connected on (T473), from the last one that's free: not
			// a serial port another radio is connected on now, say.
			let stored = device(for: radio) ?? placeholderDevice(for: radio)
			let candidates = reconnectDevices(ofRadio: radio.nodeNum, name: radio.name) + [stored].compactMap { $0 }
			guard !isRadioConnecting(radio.nodeNum, onDeviceOtherThan: nil), let device = candidates.first(where: { !isRadioConnected($0.id) }) else {
				radios.append("\(radio.name) (\(radio.nodeNum.toHex()), \(radio.peripheralId), \(radio.transport.rawValue)): connecting or without a device id")
				continue
			}
			var hadWaits = Set(waitedDevices(of: radio.nodeNum))
			if additionalRadioReconnects[device.id] != nil {
				hadWaits.insert(device.id)
			}
			scheduleAdditionalRadioReconnect(device, radio: radio.nodeNum)
			// A wait parked while Automatically Connect was off, for a radio discovery lists, joins the
			// radio connected now (T471): serial and Bonjour TCP report a radio found only once.
			if hasRadioToJoin {
				for waitId in hadWaits.sorted(by: { $0.uuidString < $1.uuidString }) where devices.contains(where: { $0.id == waitId }) {
					radioSeen(waitId)
				}
			}
			let wait = additionalRadioReconnects[device.id] != nil
				? "waits for discovery to see it on \(waitedDevicesDescription(of: radio.nodeNum))" : "not waited for, its pairing was lost"
			radios.append("\(radio.name) (\(radio.nodeNum.toHex()), \(radio.peripheralId), \(radio.transport.rawValue)): \(wait)")
		}
		// The user's other radios: ones the user disconnected, which only Connect brings back (W-02).
		// With one radio, discovery connects the preferred radio unless the user disconnected it
		// (`keepOnlyRadioOffIfDisconnected`), as the mode says.
		let accountedFor = Set(remembered.map(\.nodeNum)).union(connectedNums)
		for record in await MeshPackets.shared.radioConnectRecords() {
			let radioNum = record.nodeNum
			guard radioNum != 0, let peripheralId = record.peripheralId, !peripheralId.isEmpty, everyRadio || !isPreferredRadio(radioNum, peripheralId: peripheralId),
				  knownRadios.contains(where: { $0.nodeNum == radioNum }), !accountedFor.contains(radioNum), !isRadioConnected(nodeNum: radioNum) else { continue }
			let name = knownRadios.first { $0.nodeNum == radioNum }?.name ?? radioNum.toHex()
			radios.append("\(name) (\(radioNum.toHex()), \(peripheralId), \(record.transport ?? "no transport")): disconnected by the user, not brought back until Connect")
		}
		let mode = everyRadio ? "several radios, each comes back on its own"
			: userRequestedConnectionCancellation ? "one radio, off until the user connects it" : "one radio, discovery connects the preferred radio"
		let summary = "\(mode); preferred radio \(preferredId.isEmpty ? "none" : preferredId) (\(PreferredRadio.nodeNum.toHex())); Automatically Connect \(UserDefaults.autoconnectOnDiscovery ? "on" : "off"); "
			+ (radios.isEmpty ? "no other radio to bring back" : radios.sorted().joined(separator: "; "))
		// In the background, scanning for radios that didn't drop there stops, at a launch by iOS too
		// (T472).
		if isInBackgroundForScanning {
			stopDiscoveryWhenUnneeded()
		}
		guard summary != loggedRememberedSummary else { return }
		loggedRememberedSummary = summary
		Logger.transport.notice("🔗🔁 [Remembered] \(summary, privacy: .public)")
	}

	/// Starts the one-time remembering of the user's radios (T472), at launch before discovery:
	/// stores from before it can't tell a radio the user disconnected from one only ever connected
	/// as the first radio, which wasn't remembered, so every one of the user's radios comes back once.
	/// What waits for the radios to be remembered awaits `rememberedRadiosMigration`.
	func beginRememberedRadiosMigration() {
		guard rememberedRadiosMigration == nil else { return }
		rememberedRadiosMigration = Task { @MainActor in
			await StoreUpgrade.waitUntilFinished()
			let persistence = PersistenceController.shared
			guard !persistence.isUsingVolatileStore, !persistence.isProvisionalPendingFirstUnlock else { return }
			await AccessoryManager.rememberUsersRadiosOnce(using: MeshPackets.shared, defaults: .standard)
		}
	}

	/// Marks every one of the user's radios in `packets`' store as not disconnected by the user, once
	/// for the store (`UserDefaults.usersRadiosRemembered`, T472). Not on a stand-in for the store,
	/// which would record it done for a store it never looked at.
	static func rememberUsersRadiosOnce(using packets: MeshPackets, defaults: UserDefaults) async {
		guard !defaults.usersRadiosRemembered, let radios = await packets.rememberEveryUsersRadio() else { return }
		defaults.usersRadiosRemembered = true
		Logger.transport.notice("🔗🔁 [Launch] Every one of the user's radios is remembered once, to come back on its own until the user disconnects it (T472): \(radios.isEmpty ? "none needed it" : radios.joined(separator: ", "), privacy: .public)")
	}

	/// At launch, once the store's radios are known: each of the user's radios (`knownRadios`) as
	/// the auto-connect decisions see it, whether it comes back on its own (`autoConnect`, false only
	/// after the user's Disconnect), its stored `peripheralId` and transport, and whether that device
	/// is the preferred radio's (T469, T472). Kept by macOS.
	func logUsersRadiosAtLaunch() async {
		let records = await MeshPackets.shared.radioConnectRecords()
		let preferredId = PreferredRadio.peripheralId
		let mode = reconnectsEveryRadio ? ", each comes back on its own" : ""
		Logger.transport.notice("🔗🔁 [Launch] Preferred radio \(preferredId.isEmpty ? "none" : preferredId, privacy: .public) (\(PreferredRadio.nodeNum.toHex(), privacy: .public)); Automatically Connect \(UserDefaults.autoconnectOnDiscovery ? "on" : "off", privacy: .public); \(self.knownRadios.count) of the user's radios\(mode, privacy: .public)")
		for radio in knownRadios {
			let record = records.first { $0.nodeNum == radio.nodeNum }
			let comesBack = record.map { $0.autoConnect ? "comes back on its own" : "disconnected by the user" } ?? "no record"
			let peripheralId = record?.peripheralId ?? "none"
			let transport = record?.transport ?? "none"
			let isPreferred = !preferredId.isEmpty && peripheralId == preferredId
			Logger.transport.notice("🔗🔁 [Launch] \(radio.name, privacy: .public) (\(radio.nodeNum.toHex(), privacy: .public)): \(comesBack, privacy: .public), peripheralId \(peripheralId, privacy: .public), transport \(transport, privacy: .public), \(isPreferred ? "is" : "isn't", privacy: .public) the preferred radio's id")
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
