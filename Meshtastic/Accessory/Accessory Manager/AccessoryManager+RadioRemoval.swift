//
//  AccessoryManager+RadioRemoval.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation
import OSLog

// MARK: - Resetting or removing one of several radios (feature 022, D-18, T147)

extension AccessoryManager {

	/// Disconnects radio `radioNum` for a reset or a removal while the other radios stay
	/// connected, as they are. With `reconnect` (a NodeDB or config reset: the radio reboots and
	/// comes back) it is tried again until it's back; without, it isn't remembered.
	func takeRadioOffline(_ radioNum: Int64, reconnect: Bool) async {
		// Without `reconnect` it isn't remembered: recorded once its connects are stopped, so a connect
		// ending meanwhile doesn't remember it again after (`recordConnected`, T472).
		guard let session = connectedSession(forRadio: radioNum) else {
			if !reconnect {
				await stopBringingBack(radioNum)
				await setRadioRemembered(radioNum, false)
			}
			return
		}
		let device = session.device
		if session === activeConnection {
			// It leaves as a single radio does; the other radios stay as they are (D-19).
			if reconnect {
				try? await session.connection.disconnect(withError: nil, shouldReconnect: true)
			} else {
				try? await disconnect()
				await setRadioRemembered(radioNum, false)
			}
			return
		}
		await disconnectAdditionalRadio(device.id, byUser: !reconnect)
		if reconnect {
			scheduleAdditionalRadioReconnect(device)
		}
	}

	/// After a factory reset that also cleared radio `radioNum`'s Bluetooth bonds (Delete all
	/// config, keys and BLE bonds), the only radio or one of several: it reboots and can't
	/// reconnect, so it's disconnected for the user whichever radio it is, the first radio or one
	/// alongside, and nothing brings it back (review V30-1, V31-1); `disconnect()` alone only acts
	/// on the first radio. Its window is told, so it stays on it, as for a Disconnect.
	///
	/// As on `main`, the preferred radio's Disconnect also runs when its link dropped already as it
	/// reset (the firmware turns Bluetooth off), so discovery doesn't connect it again. With another
	/// radio connected, that one becomes the preferred radio, as after Disconnect on the first
	/// radio (review V12 Y3), so the next launch doesn't wait for this one.
	func disconnectAfterFactoryReset(_ radioNum: Int64) async {
		await takeRadioOffline(radioNum, reconnect: false)
		// Its bonds are gone: the devices it connected on are forgotten too (T473).
		RadioDevices.forget(radioNum, store: radioDevicesStore)
		guard activeConnection == nil, PreferredRadio.nodeNum == radioNum else { return }
		if !userRequestedConnectionCancellation {
			try? await disconnect()
		}
		if let other = connectedRadioAfterFirst {
			PreferredRadio.set(other)
		}
	}

	/// Stops everything that would bring back radio `radioNum`, which isn't connected (T191): its
	/// reconnect loop, a wait for discovery to see it, and a connect in progress, as Disconnect
	/// does for a connected radio. Found by its peripheral id and by any attempt for its number;
	/// not its peripheral id while another radio is on that device, such as a serial port another
	/// radio was plugged into since (W-03).
	func stopBringingBack(_ radioNum: Int64) async {
		var deviceIds = Set(connectAttempts.values.filter { $0.device.num == radioNum || $0.session?.nodeNum == radioNum }.map(\.device.id))
		if let peripheralId = await MeshPackets.shared.peripheralId(ofRadio: radioNum), let id = UUID(uuidString: peripheralId),
		   isStill(id, radio: radioNum) {
			deviceIds.insert(id)
		}
		for deviceId in deviceIds {
			// A connect of it as the first radio, which discovery or its wait starts when nothing
			// else is connected (T360), is cancelled as Disconnect cancels it (review V15 Q1).
			if connectAttempts[deviceId]?.isFirst == true {
				try? await disconnect()
			}
			await disconnectAdditionalRadio(deviceId, byUser: true)
		}
	}

	/// Whether device `deviceId` is still radio `radioNum`'s, or no radio's: not a serial port or
	/// manual TCP address another radio is on since (W-03).
	private func isStill(_ deviceId: UUID, radio radioNum: Int64) -> Bool {
		(radioNumsNow[deviceId] ?? radioNum) == radioNum
	}

	/// Remove Radio (D-18): disconnects `radioNum` without resetting it, removes its data and
	/// forgets it, and its window closes (W-02). With other radios' data in the store only its own
	/// goes, as a reset with messages deleted would. As the only radio the app knows its data is
	/// the whole store, and the app's data is erased as Clear App Data does (`eraseAppData`, T390).
	///
	/// One removal of a radio at a time, and nothing connects it meanwhile (review V27-1, V27-2).
	/// Its data goes under the handshake gate, where whether the store clears is decided.
	func removeRadio(_ radioNum: Int64) async {
		guard radioNum != 0, !radiosBeingRemoved.contains(radioNum) else { return }
		var deviceIds = Set(knownNodeNums.filter { $0.value == radioNum }.map(\.key))
			.union([connectedSession(forRadio: radioNum)?.device.id].compactMap { $0 })
			.union(connectAttempts.values.filter { $0.device.num == radioNum || $0.session?.nodeNum == radioNum }.map(\.device.id))
		if PreferredRadio.nodeNum == radioNum, let preferred = UUID(uuidString: PreferredRadio.peripheralId), isStill(preferred, radio: radioNum) {
			deviceIds.insert(preferred)
		}
		let wasConnected = connectedSession(forRadio: radioNum) != nil
		// Whose the store's rows from before feature 022 are, before the preferred radio moves on.
		let backfillOwner = BackfillOwner.current().nodeNum
		radiosBeingRemoved.insert(radioNum)
		deviceIdsBeingRemoved.formUnion(deviceIds)
		defer {
			radiosBeingRemoved.remove(radioNum)
			deviceIdsBeingRemoved.subtract(deviceIds)
		}
		if let peripheralId = await MeshPackets.shared.peripheralId(ofRadio: radioNum), let id = UUID(uuidString: peripheralId),
		   isStill(id, radio: radioNum) {
			deviceIds.insert(id)
			deviceIdsBeingRemoved.insert(id)
		}
		await takeRadioOffline(radioNum, reconnect: false)
		// Nothing brings it back on any device it was known by (W-03): a reconnect loop left on
		// its serial port after the cable was unplugged, say. Not a device another radio is known
		// on since, such as that port with another radio plugged in.
		let ownDevices = deviceIds.filter { isStill($0, radio: radioNum) }
		for deviceId in ownDevices {
			additionalRadioReconnects.removeValue(forKey: deviceId)?.cancel()
			knownNodeNums.removeValue(forKey: deviceId)
			nameMatchedDevices.removeValue(forKey: deviceId)
		}
		radiosReleasedForUpdate.subtract(ownDevices)
		// Its windows close before its data goes, by its number, whatever device they were
		// opened for.
		radioRemoved.send(RadioRemoval(nodeNum: radioNum, deviceIds: ownDevices))
		// A renumber recorded for it doesn't name it any more (W-03).
		RadioRenumbers.forget(radioNum)
		// Nor the devices it connected on (T473).
		RadioDevices.forget(radioNum, store: radioDevicesStore)
		// Nor the user's Disconnect: Remove forgets the radio (T472).
		UserDefaults.standard.noteRadio(radioNum, disconnectedByUser: false)
		// Handed on before its data is cleaned up, so what's kept goes to the new preferred radio
		// (review V13 R13-2): the first radio, or with it removed another connected radio, as
		// Disconnect on the first radio does (T352, review V13 Z2). After `takeRadioOffline`; the
		// radio can't come back meanwhile, as `connect(to:)` refuses it. By its number, or by its
		// device while a failed connect's MyInfo has given the preferred radio another radio's
		// number (T471).
		if PreferredRadio.nodeNum == radioNum || UUID(uuidString: PreferredRadio.peripheralId).map(ownDevices.contains) == true {
			if let next = activeConnection?.device ?? connectedRadioAfterFirst {
				PreferredRadio.set(next)
			} else {
				PreferredRadio.peripheralId = ""
				PreferredRadio.nodeNum = 0
			}
		}
		if await removeData(ofRemovedRadio: radioNum, wasConnected: wasConnected, backfillOwner: backfillOwner) {
			Logger.data.info("🗑️ [MultiRadio] Removed the only radio \(radioNum.toHex(), privacy: .public): app data erased as Clear App Data does")
		} else {
			await reconcileChannelConversationsOfRadioLeft()
		}
		// A service that used it asks for another when several radios remain (W-15).
		clearServiceRadios(pointingAt: radioNum)
		await refreshKnownRadios()
	}

	/// Once a removal leaves the store with one of the user's radios, `main`'s reconcile is back
	/// for it (T462). It runs now, so the conversations several radios kept by key settle per
	/// channel and the channel list is right without waiting for the radio's next connect or
	/// channel save. It needn't be connected: the settle needs only its channels' saved keys
	/// (`ChannelConversations.settleOneRadio`), and `main`'s reconcile its saved channels and LoRa
	/// settings.
	private func reconcileChannelConversationsOfRadioLeft() async {
		let radios = await MeshPackets.shared.storedRadios()
		guard radios.count == 1, let radioLeft = radios.first?.nodeNum else { return }
		await reconcileChannelConversations(radioNum: radioLeft)
	}

	/// Removes the data of `radioNum`, which is offline now, holding the handshake gate (review
	/// V27-1): no radio's handshake writes meanwhile, and the launch backup merge isn't between
	/// chunks. Whether the store clears is decided here, from what's connected, connecting and
	/// stored now; a radio connecting from now on waits at the gate and finds the fresh store.
	/// Returns whether the store was cleared.
	private func removeData(ofRemovedRadio radioNum: Int64, wasConnected: Bool, backfillOwner: Int64) async -> Bool {
		await handshakeGate.acquire()
		defer { handshakeGate.release() }
		let packets = MeshPackets.shared
		await packets.flushDebouncedSaves()
		let storedRadios = await packets.storedRadios().map(\.nodeNum)
		let othersHoldData = await packets.holdsUncountedData(ofRadiosOtherThan: radioNum, backfillOwner: backfillOwner)
		let ownsPendingBackfill = await packets.ownsPendingBackfill(radioNum, backfillOwner: backfillOwner)
		let clearsStore = Self.removalClearsStore(
			radioNum,
			storedRadios: storedRadios,
			wasConnected: wasConnected,
			ownsPendingBackfill: ownsPendingBackfill,
			otherRadioActive: connectedRadioCount > 0 || !connectAttempts.isEmpty,
			othersHoldData: othersHoldData
		)
		guard clearsStore else {
			await packets.removeRadioData(radioNum, .remove)
			return false
		}
		// The only radio: the app goes back to its defaults, as Clear App Data does on `main`
		// (T390, the owner's call: as close to a single radio's behaviour as possible). That
		// includes favorites, saved routes and every saved backup; app settings are kept.
		let cleared = await eraseAppData()
		if !cleared {
			// Stopped part-way, so its MyInfo may be left (review V27-9): its own data goes as with
			// other radios' data in the store, on the fresh store's actor.
			Logger.data.error("💥 [MultiRadio] Clearing the store for removed radio \(radioNum.toHex(), privacy: .public) stopped part-way; removing its own data instead")
			await MeshPackets.shared.removeRadioData(radioNum, .remove)
		}
		return true
	}

	/// Whether Remove Radio is offered for radio `radioNum` (D-18): it's connected with its
	/// handshake done, or it's off, and it isn't being removed already (review V27-2, V27-5). Not
	/// while it connects, as in Your Radios (T197): a packet of its handshake could land after
	/// its data is gone.
	func canRemoveRadio(_ radioNum: Int64) -> Bool {
		guard radioNum != 0, !radiosBeingRemoved.contains(radioNum) else { return false }
		return !connectAttempts.values.contains { attempt in
			attempt.device.num == radioNum || attempt.session?.nodeNum == radioNum || knownNodeNums[attempt.device.id] == radioNum
		}
	}

	/// Whether removing `radioNum` clears the store (D-18): nothing else is in it, by
	/// `storedRadios` and by what that doesn't count (`othersHoldData`, review V27-3), and no
	/// other radio is connected or connecting (`otherRadioActive`). `removeRadioData` would leave
	/// what a single radio stored before feature 022, which has no radio recorded on it.
	///
	/// A radio the store doesn't have that wasn't connected (a ghost after Clear App Data or a
	/// restore) is only forgotten (review V27-4): clearing would only recreate the container.
	/// The store has the radio when `storedRadios` counts it, when it was connected (still in its
	/// first download it has stored nothing yet), or when the store's rows from before feature 022
	/// are its own and wait for the backfill (`ownsPendingBackfill`, review V28-3): `storedRadios`
	/// counts it only while it has a row (`UserRadios`).
	// swiftlint:disable:next function_parameter_count
	nonisolated static func removalClearsStore(
		_ radioNum: Int64,
		storedRadios: [Int64],
		wasConnected: Bool,
		ownsPendingBackfill: Bool,
		otherRadioActive: Bool,
		othersHoldData: Bool
	) -> Bool {
		guard !otherRadioActive, !othersHoldData, !storedRadios.contains(where: { $0 != radioNum }) else { return false }
		return wasConnected || ownsPendingBackfill || storedRadios.contains(radioNum)
	}
}
