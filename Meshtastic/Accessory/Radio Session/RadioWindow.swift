//
//  RadioWindow.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import MeshtasticProtobufs
import SwiftUI

/// The radio a window works with (feature 022, D-19): every screen in the window shows that
/// radio's settings, messages and connection. Named by the device it was opened for (its
/// peripheral id), which is known before the radio's node number, and by that node number once
/// it's known. A window is its radio's: it finds the radio on whichever device it's on now, and
/// never shows another radio that's on its device since, as on a serial port another radio was
/// plugged into (`RadioDeviceIds`, W-03).
///
/// Two values are the same window when both name the same radio, whatever device they were opened
/// for, or when neither names a radio and both name the same device. Opening a radio's window again
/// brings it to the front (W-03). A value decoded from a build without `nodeNum` has none.
///
/// `.firstRadio` is the window of the radio connected first, and its lookups answer exactly as the
/// manager's own properties do, so one radio's one window works as on `main`.
struct RadioWindow: Codable, Hashable, Sendable {
	/// The device it was opened for; nil is the first radio.
	var deviceId: UUID?
	/// The radio's node number, once known. A window opened before then, or restored from an
	/// older build, has none in its value; the Mac keeps it with the window (`RadioWindowRoot`).
	var nodeNum: Int64?

	static let firstRadio = RadioWindow(deviceId: nil)

	static func == (lhs: RadioWindow, rhs: RadioWindow) -> Bool {
		switch (lhs.nodeNum, rhs.nodeNum) {
		case let (left?, right?): return left == right
		case (nil, nil): return lhs.deviceId == rhs.deviceId
		default: return false
		}
	}

	func hash(into hasher: inout Hasher) {
		if let nodeNum {
			hasher.combine(true)
			hasher.combine(nodeNum)
		} else {
			hasher.combine(false)
			hasher.combine(deviceId)
		}
	}
}

/// A radio the user removed, or one the store no longer has (W-02): its windows close.
struct RadioRemoval: Equatable, Sendable {
	/// Its node number; nil for a device that never reported one.
	let nodeNum: Int64?
	/// The devices it was known by.
	let deviceIds: Set<UUID>

	/// Whether it's `window`'s radio: by node number once the window knows it, else by the device
	/// the window was opened for. Removing another radio on that device since doesn't close it.
	func closes(_ window: RadioWindow) -> Bool {
		guard let deviceId = window.deviceId else { return false }
		if let radio = window.nodeNum { return radio == nodeNum }
		return deviceIds.contains(deviceId)
	}
}

/// A radio that reports a new node number, as after a firmware update to 2.8, as the store is
/// renumbered (`AccessoryManager.radioRenumbered`).
struct RadioRenumber: Equatable, Sendable {
	let from: Int64
	let to: Int64
}

/// The radios that have renumbered, old number to new, kept across launches: a window that saved
/// the old number, restored at launch or not on screen when it changed, finds its radio by the
/// new one (W-03). A record goes with its radio: when it's removed or the store no longer has it,
/// when a radio reports the old number again, and with Clear App Data.
enum RadioRenumbers {
	private static let key = "radioRenumbers"

	private static func all(in store: UserDefaults) -> [String: Int64] {
		store.dictionary(forKey: key) as? [String: Int64] ?? [:]
	}

	private static func save(_ renumbers: [String: Int64], in store: UserDefaults) {
		if renumbers.isEmpty {
			store.removeObject(forKey: key)
		} else {
			store.set(renumbers, forKey: key)
		}
	}

	static func note(from oldNum: Int64, to newNum: Int64, store: UserDefaults = .standard) {
		var renumbers = all(in: store)
		renumbers[String(oldNum)] = newNum
		// Back to a number it had (a firmware downgrade): that one is current again.
		renumbers[String(newNum)] = nil
		save(renumbers, in: store)
	}

	/// The number radio `num` reports now: `num`, unless it has renumbered since.
	static func current(_ num: Int64, store: UserDefaults = .standard) -> Int64 {
		current(num, in: all(in: store))
	}

	private static func current(_ num: Int64, in renumbers: [String: Int64]) -> Int64 {
		var current = num
		// A few renumbers at most; bounded all the same.
		for _ in 0..<8 {
			guard let next = renumbers[String(current)], next != num else { break }
			current = next
		}
		return current
	}

	/// A radio reports `num` now, without a renumber to it: it's `num`, so a renumber recorded from
	/// that number no longer applies.
	static func reported(_ num: Int64, store: UserDefaults = .standard) {
		var renumbers = all(in: store)
		guard renumbers.removeValue(forKey: String(num)) != nil else { return }
		save(renumbers, in: store)
	}

	/// Radio `num` is gone (removed, or the store no longer has it): no number leads to it any more,
	/// and it leads nowhere.
	static func forget(_ num: Int64, store: UserDefaults = .standard) {
		let renumbers = all(in: store)
		let kept = renumbers.filter { oldKey, newNum in
			oldKey != String(num) && newNum != num && Int64(oldKey).map { current($0, in: renumbers) } != num
		}
		if kept.count != renumbers.count {
			save(kept, in: store)
		}
	}

	/// Clear App Data: no radio is known any more.
	static func forgetAll(store: UserDefaults = .standard) {
		store.removeObject(forKey: key)
	}
}

/// Every device each of the user's radios has connected on, with its transport, the last one
/// first, kept across launches (T473). The store keeps only the last one
/// (`MyInfoEntity.peripheralId`), so a radio last connected over USB came back on its serial port
/// only, not over Bluetooth once the cable was out. A device is one radio's: the last one that
/// reported its number on it. Another radio plugged into a serial port, or at a manual TCP
/// address, takes that device over. Kept in step with the store: a radio removed, or factory reset
/// with its bonds cleared, is forgotten, and so is one the store no longer has after Clear App
/// Data or a restore. A renumbered radio keeps its devices under its new number. Kept in the
/// manager's `radioDevicesStore`.
enum RadioDevices {
	/// How a device reaches its radio.
	enum Kind: String, Sendable {
		case ble
		/// Found by Bonjour: its id names the radio.
		case tcp
		/// A saved address: its id names the address (`RadioDeviceIds.isByAddress`).
		case manualTCP
		/// A port: its id names the port (`RadioDeviceIds.isByAddress`).
		case serial
		/// From a store that didn't keep the transport (`main`), and not a Bluetooth id: a serial
		/// port's or a TCP address's hash, say. Learned when it connects again.
		case unknown

		init(_ device: Device) {
			switch device.transportType {
			case .ble: self = .ble
			case .tcp: self = device.isManualConnection ? .manualTCP : .tcp
			case .serial: self = .serial
			}
		}

		/// Its transport; nil while it's unknown.
		var transport: TransportType? {
			switch self {
			case .ble: return .ble
			case .tcp, .manualTCP: return .tcp
			case .serial: return .serial
			case .unknown: return nil
			}
		}
	}

	struct Entry: Equatable, Sendable {
		let id: UUID
		let kind: Kind
	}

	private static let key = "radioDevices"

	/// Each radio's devices by its number, as "id kind" strings.
	private static func stored(in store: any RadioDevicesStore) -> [String: [String]] {
		store.dictionary(forKey: key) as? [String: [String]] ?? [:]
	}

	private static func save(_ devices: [String: [String]], in store: any RadioDevicesStore) {
		if devices.isEmpty {
			store.removeObject(forKey: key)
		} else {
			store.set(devices, forKey: key)
		}
	}

	private static func entry(_ text: String) -> Entry? {
		let parts = text.split(separator: " ")
		guard parts.count == 2, let id = UUID(uuidString: String(parts[0])), let kind = Kind(rawValue: String(parts[1])) else { return nil }
		return Entry(id: id, kind: kind)
	}

	private static func text(_ entry: Entry) -> String {
		"\(entry.id.uuidString) \(entry.kind.rawValue)"
	}

	/// Whether `id` looks like a peripheral id CoreBluetooth gives, a random (version 4) UUID; the
	/// ids the app hashes for serial ports and TCP addresses mostly don't. For a stored device with
	/// no transport, from `main` (T473).
	static func looksLikeBluetoothId(_ id: UUID) -> Bool {
		let bytes = id.uuid
		return bytes.6 >> 4 == 4 && bytes.8 & 0xC0 == 0x80
	}

	/// Every radio's devices, by its number.
	static func all(store: any RadioDevicesStore) -> [Int64: [Entry]] {
		var result: [Int64: [Entry]] = [:]
		for (radio, texts) in stored(in: store) {
			guard let radioNum = Int64(radio) else { continue }
			result[radioNum] = texts.compactMap(entry)
		}
		return result
	}

	/// Radio `radioNum`'s devices, the one it connected on last first.
	static func devices(of radioNum: Int64, store: any RadioDevicesStore) -> [Entry] {
		(stored(in: store)[String(radioNum)] ?? []).compactMap(entry)
	}

	/// The radio device `id` is remembered for.
	static func radio(of id: UUID, store: any RadioDevicesStore) -> Int64? {
		let text = id.uuidString
		return stored(in: store).first { $0.value.contains { $0.hasPrefix(text) } }.flatMap { Int64($0.key) }
	}

	/// Radio `radioNum` reported its number on `device`: that device is its, the last it connected
	/// on, and no other radio's any more.
	static func note(_ device: Device, for radioNum: Int64, store: any RadioDevicesStore) {
		note(Entry(id: device.id, kind: Kind(device)), for: radioNum, store: store)
	}

	static func note(_ entry: Entry, for radioNum: Int64, store: any RadioDevicesStore) {
		guard radioNum != 0 else { return }
		var devices = stored(in: store)
		let id = entry.id.uuidString
		devices = devices.mapValues { $0.filter { !$0.hasPrefix(id) } }.filter { !$0.value.isEmpty }
		devices[String(radioNum), default: []].insert(text(entry), at: 0)
		save(devices, in: store)
	}

	/// What was known before this record (T473): radio `radioNum` connected on `entry`, its device
	/// in the store, say. Added after its others, and only while no radio has that device.
	static func seed(_ entry: Entry, for radioNum: Int64, store: any RadioDevicesStore) {
		guard radioNum != 0 else { return }
		var devices = stored(in: store)
		let id = entry.id.uuidString
		guard !devices.values.contains(where: { $0.contains { $0.hasPrefix(id) } }) else { return }
		devices[String(radioNum), default: []].append(text(entry))
		save(devices, in: store)
	}

	/// Radio `radioNum` is gone: removed, factory reset with its bonds cleared, or no longer in the
	/// store.
	static func forget(_ radioNum: Int64, store: any RadioDevicesStore) {
		var devices = stored(in: store)
		guard devices.removeValue(forKey: String(radioNum)) != nil else { return }
		save(devices, in: store)
	}

	/// Clear App Data: no radio is known any more.
	static func forgetAll(store: any RadioDevicesStore) {
		store.removeObject(forKey: key)
	}

	/// Radio `oldNum` reports `newNum` now (a firmware update, 2.8): its devices are the new
	/// number's, after any the new number has already.
	static func renumber(from oldNum: Int64, to newNum: Int64, store: any RadioDevicesStore) {
		var devices = stored(in: store)
		guard oldNum != newNum, let moved = devices.removeValue(forKey: String(oldNum)) else { return }
		let current = devices[String(newNum)] ?? []
		devices[String(newNum)] = current + moved.filter { !current.contains($0) }
		save(devices, in: store)
	}

	/// The store a new manager keeps the record in: the app's defaults; in a test run, one of the
	/// manager's own in memory, so no test's radios reach the test host's defaults or another
	/// test's manager.
	static func storeForNewManager() -> any RadioDevicesStore {
		let isTestRun = NSClassFromString("XCTestCase") != nil || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
		return isTestRun ? MemoryRadioDevicesStore() : UserDefaults.standard
	}
}

/// The name a radio advertises over Bluetooth, which says which radio it is (T474): the firmware
/// names it `<short name>_<xxxx>`, or `Meshtastic_<xxxx>` while its short name is the default one
/// (and on older firmware always), `xxxx` being the last two bytes of its MAC address in hex,
/// which are also the low 16 bits of its node number.
enum RadioBluetoothName {
	/// The radio among `shortNames` (each radio's short name by node number, "" when unknown) that
	/// `name` names: the one whose node number ends in its four hex digits and whose short name
	/// starts it, or any such radio for `Meshtastic`. Nil unless exactly one radio fits.
	static func radio(advertisedAs name: String, among shortNames: [Int64: String]) -> Int64? {
		guard let separator = name.lastIndex(of: "_") else { return nil }
		let prefix = String(name[..<separator])
		let suffix = String(name[name.index(after: separator)...])
		guard !prefix.isEmpty, suffix.count == 4, suffix.allSatisfy(\.isHexDigit), let low = UInt16(suffix, radix: 16) else { return nil }
		let fits = shortNames.filter { radioNum, shortName in
			UInt16(truncatingIfNeeded: radioNum) == low && (prefix == "Meshtastic" || (!shortName.isEmpty && prefix == shortName))
		}
		return fits.count == 1 ? fits.first?.key : nil
	}
}

/// Where `RadioDevices` keeps its record: `UserDefaults`, or memory.
protocol RadioDevicesStore: AnyObject {
	func dictionary(forKey defaultName: String) -> [String: Any]?
	func set(_ value: Any?, forKey defaultName: String)
	func removeObject(forKey defaultName: String)
}

extension UserDefaults: RadioDevicesStore {}

/// A `RadioDevices` record kept in memory only: a manager's in a test run.
final class MemoryRadioDevicesStore: RadioDevicesStore {
	private var values: [String: Any] = [:]

	func dictionary(forKey defaultName: String) -> [String: Any]? {
		values[defaultName] as? [String: Any]
	}

	func set(_ value: Any?, forKey defaultName: String) {
		values[defaultName] = value
	}

	func removeObject(forKey defaultName: String) {
		values[defaultName] = nil
	}
}

/// A radio has a device id for each way it connects (BLE, TCP, serial), all with its one node
/// number. A window is matched to the radio's connection by that number (W-03).
enum RadioDeviceIds {
	/// The device `window`'s radio is on now: one it's connected on before one it's connecting on,
	/// the window's own device before another; else `first`, the device whose state is the
	/// manager's own, when it's the radio's; else the window's own device while it's still the
	/// radio's or no radio's, else another the radio is known by. Before the radio is known, the
	/// window's own device. Nil for `.firstRadio`, or a radio no device is known by.
	/// `nodeNums` holds each device's radio (`AccessoryManager.radioNumsNow`); `connected` and
	/// `connecting` are in a fixed order.
	static func current(for window: RadioWindow, connected: [UUID], connecting: [UUID], first: UUID?, nodeNums: [UUID: Int64]) -> UUID? {
		guard let deviceId = window.deviceId else { return nil }
		guard let radio = window.nodeNum ?? nodeNums[deviceId] else { return deviceId }
		let isRadios: (UUID) -> Bool = { nodeNums[$0] == radio }
		for live in [connected, connecting] {
			if live.contains(deviceId), isRadios(deviceId) { return deviceId }
			if let other = live.first(where: isRadios) { return other }
		}
		if let first, isRadios(first) { return first }
		let isLive = connected.contains(deviceId) || connecting.contains(deviceId)
		if isRadios(deviceId) || (nodeNums[deviceId] == nil && !isLive) { return deviceId }
		return devices(of: radio, among: nodeNums.keys, nodeNums: nodeNums).first
	}

	/// The devices among `deviceIds` known as radio `radio`, in a fixed order.
	static func devices(of radio: Int64, among deviceIds: some Sequence<UUID>, nodeNums: [UUID: Int64]) -> [UUID] {
		deviceIds.filter { nodeNums[$0] == radio }.sorted { $0.uuidString < $1.uuidString }
	}

	/// The device to connect radio `radio` with: the first of its devices that can be connected
	/// now (`connectable`: discovery sees it, or it's a saved manual connection), `preferred` first,
	/// the first of them being the device it's listed by, then the rest in a fixed order. But for
	/// the one it's listed by, none whose id names a port or an address (`byAddress`,
	/// `isByAddress`): another radio may be on it now. Nil while none can.
	static func connectTarget(for radio: Int64, preferring preferred: [UUID], connectable: Set<UUID>, byAddress: Set<UUID>, nodeNums: [UUID: Int64]) -> UUID? {
		let listed = preferred.first
		return (preferred + devices(of: radio, among: nodeNums.keys, nodeNums: nodeNums)).first {
			connectable.contains($0) && nodeNums[$0] == radio && ($0 == listed || !byAddress.contains($0))
		}
	}

	/// Whether `device`'s id names a port or an address rather than the radio on it: a serial port
	/// (its id is a hash of the port's path) or a manual TCP connection (of its host and port).
	/// Another radio plugged into the port, or at the address, has the same id, so such a device is
	/// matched to a radio by node number only where it's the device that radio is listed by.
	static func isByAddress(_ device: Device) -> Bool {
		device.transportType == .serial || device.isManualConnection
	}
}

/// What an off radio's row says (T472): the real state of its reconnect.
enum OfflineRadioStatus: Equatable {
	/// Waiting to come back, and discovery doesn't see it on any device it's known by.
	case notSeenYet
	/// Its last connect failed, with why. It's tried again when it's seen, while it waits.
	case couldNotConnect(String)
	/// Nothing brings it back on its own (the user disconnected it, or Automatically Connect is
	/// off), or discovery sees it and its wait is about to connect it.
	case notConnected
}

/// One of the user's radios that's off (W-02): its window shows it with Connect and Remove Radio,
/// and the Mac lists it with the connected radios.
struct OfflineRadio: Identifiable, Equatable, Sendable {
	/// The device it's listed by: its window's, or the one it last connected on. Connect uses
	/// whichever of its devices can be connected now (`AccessoryManager.connectTarget(for:)`).
	let deviceId: UUID
	let nodeNum: Int64
	let name: String

	var id: UUID { deviceId }
}

/// Whether each radio gets its own window (feature 022, D-19): on the Mac. iPhone and iPad keep
/// one window that switches between radios (W-04; iPad decided 2026-09-29).
enum RadioWindows {
	static var areEnabled: Bool { ProcessInfo.processInfo.isMacCatalystApp }
	/// A radio's window (`WindowGroup(for: RadioWindow.self)`).
	static let radioWindowID = "radio-window"
	/// The Connect window on the Mac, and the one window elsewhere.
	static let mainWindowID = "main"
}

private struct WindowRadioKey: EnvironmentKey {
	static let defaultValue = RadioWindow.firstRadio
}

/// Shows another connected radio in this window (W-13): on iPhone and iPad the one window
/// switches to it, without disconnecting anything; on the Mac its own window opens.
struct SelectWindowRadioAction {
	let select: @MainActor (UUID) -> Void

	@MainActor
	func callAsFunction(_ deviceId: UUID) {
		select(deviceId)
	}
}

private struct SelectWindowRadioKey: EnvironmentKey {
	static let defaultValue = SelectWindowRadioAction { _ in }
}

extension EnvironmentValues {
	/// The radio of the window this view is in.
	var windowRadio: RadioWindow {
		get { self[WindowRadioKey.self] }
		set { self[WindowRadioKey.self] = newValue }
	}

	/// Shows another radio in this window (W-13).
	var selectWindowRadio: SelectWindowRadioAction {
		get { self[SelectWindowRadioKey.self] }
		set { self[SelectWindowRadioKey.self] = newValue }
	}
}

/// The one window on iPhone and iPad (W-04): shows the radio the user last picked, kept with the
/// window, and switches when they pick another (T314, T324). With one radio the user never picks
/// one, so the window follows the radio the app connects, as before. The radio picked is kept by
/// its device and, once known, its node number, so the window keeps that radio rather than
/// another one at its address since (W-03).
///
/// After a launch it waits for the radio it showed last (T431): until that one is back, it shows
/// the radio that connected first, then switches to it, unless the user picks a radio meanwhile.
/// Radios connect in whatever order they're seen.
struct OneWindowRadioScope<Content: View>: View {
	@SceneStorage("windowRadioId") private var storedId = ""
	@SceneStorage("windowRadioNum") private var storedNum = 0
	/// The radio the window last showed with a session, kept with the window.
	@SceneStorage("lastShownRadioId") private var lastShownId = ""
	@SceneStorage("lastShownRadioNum") private var lastShownNum = 0
	@ObservedObject private var accessoryManager = AccessoryManager.shared
	/// The radio the window last showed with a session. A radio's Disconnect is told before its
	/// link closes, so a window showing it still has it here (review V28-1).
	@State private var lastShown: UUID?
	/// After a launch, the radio used last, until it's back or the user picks a radio.
	@State private var waitingFor: RadioWindow?
	@State private var tookLaunchRadio = false
	@ViewBuilder let content: () -> Content

	/// A radio kept with the window: its device, and its node number once known, as the radio
	/// reports it now (`RadioRenumbers`).
	private static func radio(_ id: String, _ num: Int) -> RadioWindow? {
		UUID(uuidString: id).map { RadioWindow(deviceId: $0, nodeNum: num == 0 ? nil : RadioRenumbers.current(Int64(num))) }
	}

	/// The radio to wait for, read once, before the window records the radio it shows now.
	private func takeLaunchRadio() {
		guard !tookLaunchRadio else { return }
		tookLaunchRadio = true
		waitingFor = storedId.isEmpty ? Self.radio(lastShownId, lastShownNum) : Self.radio(storedId, storedNum)
	}

	/// Shows radio `deviceId`, the one connected or last connected there. The radio picked already
	/// stays picked by its number while the radio on its device hasn't reported one.
	private func pick(_ deviceId: UUID) {
		let num = accessoryManager.radioNumsNow[deviceId]
		if num != nil || deviceId.uuidString != storedId {
			storedNum = Int(num ?? 0)
		}
		storedId = deviceId.uuidString
	}

	var body: some View {
		let window = accessoryManager.oneWindowRadio(picked: Self.radio(storedId, storedNum), waitingFor: waitingFor)
		content()
			.modifier(WindowLockdownScope())
			.environment(\.windowRadio, window)
			.environment(\.selectWindowRadio, SelectWindowRadioAction {
				pick($0)
				waitingFor = nil
			})
			.onAppear { takeLaunchRadio() }
			.onChange(of: accessoryManager.session(for: window)?.device.id, initial: true) { _, shown in
				takeLaunchRadio()
				accessoryManager.oneWindowShownRadio = shown
				if let shown {
					lastShown = shown
					// Not a radio shown only while the wait lasts: the next launch waits for the one
					// used last again (review V48).
					if waitingFor == nil {
						lastShownId = shown.uuidString
						lastShownNum = Int(accessoryManager.session(for: window)?.identifiedNodeNum ?? 0)
					}
				}
			}
			// The radio picked, or the one shown, has reported its node number: kept with it.
			.onChange(of: accessoryManager.nodeNum(for: window)) { _, num in
				guard let num, let shown = accessoryManager.session(for: window)?.device.id else { return }
				if storedNum == 0, shown.uuidString == storedId { storedNum = Int(num) }
				if waitingFor == nil, shown.uuidString == lastShownId { lastShownNum = Int(num) }
			}
			// The radio used last is back: the window shows it. As the first radio, `.firstRadio`
			// already does.
			.onChange(of: waitingFor.flatMap { accessoryManager.session(for: $0)?.device.id }) { _, arrived in
				guard let arrived else { return }
				if arrived != accessoryManager.activeConnection?.device.id {
					pick(arrived)
				}
				waitingFor = nil
				lastShownId = arrived.uuidString
				lastShownNum = Int(accessoryManager.radioNumsNow[arrived] ?? 0)
			}
			// A radio it keeps renumbered (a firmware update, 2.8): kept by its new number.
			.onReceive(accessoryManager.radioRenumbered) { renumber in
				if storedNum == Int(renumber.from) { storedNum = Int(renumber.to) }
				if lastShownNum == Int(renumber.from) { lastShownNum = Int(renumber.to) }
				if let waiting = waitingFor, waiting.nodeNum == renumber.from {
					waitingFor = RadioWindow(deviceId: waiting.deviceId, nodeNum: renumber.to)
				}
			}
			// With several radios, the window keeps the radio the user disconnected, shown off,
			// until they pick another (W-02); whichever Disconnect it was: the Connect tab's, the
			// update screen's or Shortcuts' (review V27-7).
			.onReceive(accessoryManager.radioDisconnectedByUser) { deviceId in
				if accessoryManager.hasSeveralRadios, deviceId == lastShown || accessoryManager.isDevice(deviceId, of: window) {
					pick(deviceId)
				}
			}
	}
}

extension AccessoryManager {

	/// What the one window shows (iPhone, iPad; W-04), given the radio the user last picked
	/// (`picked`): that radio while it's one of theirs. Off, it shows off with Connect until they
	/// pick another (W-02); removed, it's gone. Otherwise the radio the app connects first
	/// (`.firstRadio`), or, when the user disconnected that one and another is still connected,
	/// the other one. A first radio released for a firmware update is still shown; another radio
	/// released for one isn't, as before W-02 (review V27-6). The radio picked stays shown when it
	/// comes back on another device, over BLE after TCP, say, and isn't replaced by another radio
	/// at its address since (W-03).
	///
	/// While it waits, after a launch, for `waiting`, the radio it showed last (T431): once a
	/// radio has connected, what it shows with no radio picked, the radio that connected first, so
	/// the window has one to work with, rather than the waited one still reconnecting. That one
	/// dropping keeps it, shown reconnecting (D-19, review V48-1). Before any radio has connected,
	/// once the waited one is back, or for one that isn't coming back on its own (one the user
	/// disconnected, W-02), as with no wait.
	///
	/// A first radio that dropped, or is back from a firmware update, is shown coming back for
	/// `firstPlaceWindowGrace` from then (`now`); after that, while its place is still empty,
	/// another connected radio, so the window can work and send, until a radio is first again
	/// (T472).
	func oneWindowRadio(picked: RadioWindow?, waitingFor waiting: RadioWindow? = nil, now: ContinuousClock.Instant = .now) -> RadioWindow {
		if let waiting, session(for: waiting) == nil, isComingBack(waiting), connectedRadioCount > 0 {
			return oneWindowRadio(picked: nil, now: now)
		}
		if let picked, picked.deviceId != nil, currentDeviceId(for: picked).map({ $0 != activeConnection?.device.id }) ?? true {
			if isAround(picked) {
				return picked
			}
			// Off. The radio the app connects first stays `.firstRadio`, as while it's released
			// for a firmware update or dropped, to come back. With several radios, one the user
			// disconnected shows off from the moment its link is gone, before `PreferredRadio`
			// moves to another radio, rather than that other radio for a moment (review V28-1).
			let userDisconnectedFirst = hasSeveralRadios && userRequestedConnectionCancellation && !firstRadioReleasedForUpdate
			if !isFirstRadio(picked) || userDisconnectedFirst, offlineRadio(for: picked) != nil {
				return picked
			}
		}
		let firstPlaceLongEmpty = firstPlaceEmptiedAt.map { now - $0 >= Self.firstPlaceWindowGrace } ?? true
		if activeConnection == nil, userRequestedConnectionCancellation || firstPlaceLongEmpty, !firstRadioReleasedForUpdate,
		   let other = connectedRadioAfterFirst {
			return RadioWindow(deviceId: other.id)
		}
		return .firstRadio
	}

	/// `oneWindowRadio(picked:waitingFor:now:)` for radios kept by device alone.
	func oneWindowRadio(stored: UUID?, waitingFor waiting: UUID? = nil, now: ContinuousClock.Instant = .now) -> RadioWindow {
		oneWindowRadio(picked: stored.map { RadioWindow(deviceId: $0) }, waitingFor: waiting.map { RadioWindow(deviceId: $0) }, now: now)
	}

	/// `window`'s radio is connected, connecting or being brought back, on any device it's known by,
	/// or connecting on the window's own device before it has reported its number (`linkDeviceId(for:)`).
	private func isAround(_ window: RadioWindow) -> Bool {
		if let current = linkDeviceId(for: window), isRadioConnected(current) { return true }
		guard let deviceId = window.deviceId else { return false }
		if let radio = radioNum(of: window), isBeingBroughtBack(radio) { return true }
		return knownNodeNums[deviceId] == nil && additionalRadioReconnects[deviceId] != nil
	}

	/// Whether `window`'s radio is the one whose state is the manager's own (`firstDeviceId`): by
	/// its node number once known, else by device.
	private func isFirstRadio(_ window: RadioWindow) -> Bool {
		guard let first = firstDeviceId else { return false }
		guard let radio = window.nodeNum else { return first == window.deviceId }
		return radioNumsNow[first] == radio
	}

	/// Whether device `deviceId` is `window`'s radio's: by node number once the window knows it,
	/// else the device the window was opened for.
	func isDevice(_ deviceId: UUID, of window: RadioWindow) -> Bool {
		guard let windowDevice = window.deviceId else { return false }
		guard let radio = radioNum(of: window) else { return deviceId == windowDevice }
		return radioNumsNow[deviceId] == radio || (deviceId == windowDevice && radioNumsNow[deviceId] == nil)
	}

	/// `window`'s radio is on its way back on its own: connecting, waiting for discovery to see it,
	/// or the first radio, which discovery connects when it sees it, on any of its devices (T473).
	/// On any device it's known by (W-03). A wait doesn't count while Automatically Connect is off
	/// (`bringsRadiosBack`, T470).
	func isComingBack(_ window: RadioWindow) -> Bool {
		guard let deviceId = window.deviceId else { return false }
		var ids: Set<UUID> = [deviceId]
		if let radio = radioNum(of: window) {
			if radio == PreferredRadio.nodeNum, awaitsFirstRadio { return true }
			ids = Set(RadioDeviceIds.devices(of: radio, among: knownNodeNums.keys, nodeNums: knownNodeNums))
			if knownNodeNums[deviceId] == nil { ids.insert(deviceId) }
		}
		return ids.contains { id in
			connectAttempts[id] != nil || (bringsRadiosBack && additionalRadioReconnects[id] != nil)
				|| (id.uuidString == PreferredRadio.peripheralId && awaitsFirstRadio)
		}
	}

	func isComingBack(_ deviceId: UUID) -> Bool {
		isComingBack(RadioWindow(deviceId: deviceId))
	}

	/// The connected session of `window`'s radio, if it's connected: on the device the window was
	/// opened for, or on another the radio is known by (`currentDeviceId(for:)`, W-03). Never
	/// another radio's.
	func session(for window: RadioWindow) -> RadioSession? {
		guard window.deviceId != nil else { return activeConnection }
		guard let deviceId = currentDeviceId(for: window) else { return nil }
		if activeConnection?.device.id == deviceId {
			return activeConnection
		}
		return additionalRadios[deviceId]
	}

	/// The radio `window` is for: its node number, else, until that's known, the one its device
	/// is known by. Nil for `.firstRadio`.
	func radioNum(of window: RadioWindow) -> Int64? {
		guard let deviceId = window.deviceId else { return nil }
		return window.nodeNum ?? radioNumsNow[deviceId]
	}

	/// The device `window`'s radio is on now (`RadioDeviceIds.current`): the one it was opened
	/// for, or another the radio is connected or connecting on, as over Bluetooth after its USB
	/// cable was unplugged (W-03); else the first radio's device when it's that radio, whose state
	/// is the manager's own; else one it's known by. Nil for `.firstRadio`, or a radio no device
	/// is known by. Every lookup by a window goes through this.
	func currentDeviceId(for window: RadioWindow) -> UUID? {
		guard window.deviceId != nil else { return nil }
		let live = liveDeviceIds
		let connected = live.filter { linkStatus(of: $0).isConnected }
		return RadioDeviceIds.current(
			for: window,
			connected: connected,
			connecting: live.filter { !connected.contains($0) },
			first: firstDeviceId,
			nodeNums: radioNumsNow
		)
	}

	/// `currentDeviceId(for:)` for a window opened for `deviceId` before its radio is known.
	func currentDeviceId(of deviceId: UUID) -> UUID {
		currentDeviceId(for: RadioWindow(deviceId: deviceId)) ?? deviceId
	}

	/// The devices connected or connecting, the first radio's first, then by id.
	var liveDeviceIds: [UUID] {
		let first = activeConnection?.device.id
		let others = Set(additionalRadios.keys).union(connectAttempts.keys).subtracting([first].compactMap { $0 })
		return [first].compactMap { $0 } + others.sorted { $0.uuidString < $1.uuidString }
	}

	/// The radio on each device, as windows are matched to radios: the one connected or
	/// connecting there once it has reported its number; before that, the one it's known by
	/// (`knownNodeNums`). But on a serial port or a manual TCP address, whose last radio may not be
	/// the one there now (`RadioDeviceIds.isByAddress`, W-03), only the number this connection's
	/// MyInfo reported (`RadioSession.identifiedNodeNum`), not one its device kept from an earlier
	/// connect, as a saved manual connection does.
	var radioNumsNow: [UUID: Int64] {
		var nums = knownNodeNums
		for deviceId in liveDeviceIds {
			let session = activeConnection?.device.id == deviceId ? activeConnection : additionalRadios[deviceId]
			guard let device = session?.device ?? connectAttempts[deviceId]?.device else { continue }
			if RadioDeviceIds.isByAddress(device) {
				nums[deviceId] = session?.identifiedNodeNum
			} else if let num = device.num, num != 0 {
				nums[deviceId] = num
			}
		}
		return nums
	}

	/// Radio `oldNum` reports `newNum` now and the store is being renumbered (a firmware update,
	/// 2.8): the devices it's known by, its windows and the links waiting for them follow it, so
	/// its connect finds its window rather than opening a second one (W-03). Told before the
	/// store's backup, and before its connect counts it connected.
	func noteRadioRenumbered(from oldNum: Int64, to newNum: Int64, store: UserDefaults = .standard) {
		if knownNodeNums.values.contains(oldNum) {
			knownNodeNums = knownNodeNums.mapValues { $0 == oldNum ? newNum : $0 }
		}
		// Connected in the background; disconnected by the user: by its new number (T472).
		if radiosConnectedWhenBackgrounded.remove(oldNum) != nil {
			radiosConnectedWhenBackgrounded.insert(newNum)
		}
		if store.radiosDisconnectedByUser.contains(oldNum) {
			store.noteRadio(oldNum, disconnectedByUser: false)
			store.noteRadio(newNum, disconnectedByUser: true)
		}
		RadioRenumbers.note(from: oldNum, to: newNum, store: store)
		RadioDevices.renumber(from: oldNum, to: newNum, store: radioDevicesStore)
		appState?.radioWindowTracker.radioRenumbered(from: oldNum, to: newNum)
		appState?.windows.radioRenumbered(from: oldNum, to: newNum)
		radioRenumbered.send(RadioRenumber(from: oldNum, to: newNum))
	}

	/// The connected radios other than `window`'s, starting with the first radio: the ones the
	/// window can switch to, and the ones its Settings doesn't configure.
	func otherConnectedRadios(than window: RadioWindow) -> [Device] {
		let shown = session(for: window)?.device.id
		return connectedRadios.filter { $0.id != shown }
	}

	/// The node number of `window`'s radio while it's connected; nil otherwise. For `.firstRadio`
	/// it's `activeDeviceNum`.
	func nodeNum(for window: RadioWindow) -> Int64? {
		guard window.deviceId != nil else { return activeDeviceNum }
		return session(for: window)?.identifiedNodeNum
	}

	/// Whether `window`'s radio is connected, as `isConnected` counts it for the first radio.
	func isConnected(_ window: RadioWindow) -> Bool {
		guard window.deviceId != nil else { return isConnected }
		return linkStatus(for: window).isConnected
	}

	/// Whether `window`'s radio is connecting, as `isConnecting` counts it for the first radio.
	func isConnecting(_ window: RadioWindow) -> Bool {
		guard window.deviceId != nil else { return isConnecting }
		return linkStatus(for: window).isConnecting
	}

	/// The node number of `window`'s radio, also while it's disconnected. For `.firstRadio` the
	/// preferred radio's, `PreferredRadio.nodeNum`.
	func radioNodeNum(for window: RadioWindow) -> Int64 {
		guard window.deviceId != nil else { return PreferredRadio.nodeNum }
		return session(for: window)?.identifiedNodeNum ?? radioNum(of: window) ?? 0
	}

	/// The radio a window's sends go through: nil, the radio connected first, for `.firstRadio`;
	/// otherwise the window's own radio, so a send while it's disconnected fails rather than going
	/// through another radio (review V11 X1).
	func sendingRadio(for window: RadioWindow) -> Int64? {
		guard window.deviceId != nil else { return nil }
		return radioNodeNum(for: window)
	}

	/// The device id of radio `radioNum`: its session's; else the one it last connected on, the
	/// store's `peripheralId`, which its window was opened for; else the first of the ones it's
	/// known by, in a fixed order. A radio known over BLE and TCP has one window (W-03, review
	/// V28 minor 2).
	func deviceId(ofRadio radioNum: Int64) -> UUID? {
		if let session = connectedSession(forRadio: radioNum) {
			return session.device.id
		}
		if let last = radioLastDeviceIds[radioNum], knownNodeNums[last] == radioNum {
			return last
		}
		return knownNodeNums.filter { $0.value == radioNum }.keys.min { $0.uuidString < $1.uuidString }
	}

	// MARK: - Radios that are off (W-02)

	/// On the Mac, whether `window` shows radio data (D-22): while its radio is connected or the
	/// app is bringing it back after a drop (review V57-1), or it's the radio the app shows
	/// (`shown`, `ShownRadio`). A window whose radio is off (the user disconnected it, or it hasn't
	/// connected this session) shows it off rather than another radio's data. With the user's only
	/// radio it shows its own, as `main` shows the last radio's data while it's disconnected.
	/// Always true on iPhone and iPad, whose one window shows the radio it's on.
	func showsRadioData(in window: RadioWindow, shown: Int64?) -> Bool {
		guard RadioWindows.areEnabled, window.deviceId != nil else { return true }
		let radioNum = radioNodeNum(for: window)
		return Self.windowShowsRadioData(
			connected: isConnected(window) || (radioNum != 0 && radiosComingBack.contains(radioNum)),
			severalRadios: hasSeveralRadios,
			radioNum: radioNum,
			shown: shown
		)
	}

	/// `showsRadioData`'s rule for a Mac radio window. `connected` counts a radio coming back.
	nonisolated static func windowShowsRadioData(connected: Bool, severalRadios: Bool, radioNum: Int64, shown: Int64?) -> Bool {
		if connected || !severalRadios { return true }
		return radioNum != 0 && radioNum == shown
	}

	/// The name of `window`'s radio, connected or not: its long name while it's connected, on
	/// whichever device (W-03), else the name the store has for it, else what discovery calls its
	/// device.
	func radioName(for window: RadioWindow) -> String? {
		guard window.deviceId != nil else { return nil }
		let current = currentDeviceId(for: window)
		if let current, let device = connectedRadios.first(where: { $0.id == current }) {
			return device.longName ?? device.name
		}
		if let num = radioNum(of: window), let known = knownRadios.first(where: { $0.nodeNum == num }) {
			return known.name
		}
		return current.flatMap { id in devices.first { $0.id == id } }.map { $0.longName ?? $0.name }
	}

	/// The name of the radio on device `deviceId`, as `radioName(for:)`.
	func radioName(of deviceId: UUID) -> String? {
		radioName(for: RadioWindow(deviceId: deviceId))
	}

	/// `window`'s radio when it's one of the user's and is off: what its window shows (W-02).
	/// Listed by the device the window was opened for while that's still the radio's, else by the
	/// one it last connected on: another radio may be on the window's device now (W-03).
	func offlineRadio(for window: RadioWindow) -> OfflineRadio? {
		guard let deviceId = window.deviceId, let num = radioNum(of: window) else { return nil }
		let listed = (knownNodeNums[deviceId] ?? num) == num ? deviceId : (self.deviceId(ofRadio: num) ?? deviceId)
		return offlineRadio(listedBy: listed, radio: num)
	}

	/// The radio known on device `deviceId` when it's one of the user's and is off (W-02).
	func offlineRadio(_ deviceId: UUID) -> OfflineRadio? {
		knownNodeNums[deviceId].flatMap { offlineRadio(listedBy: deviceId, radio: $0) }
	}

	/// Radio `num`, listed by device `deviceId`, when it's off. Not:
	/// - a radio the store no longer has (`knownRadios`), after Clear App Data or a restore
	///   (review V27-4);
	/// - one connected or connecting on any device it's known by, such as over TCP instead of BLE
	///   (W-03, review V27-8);
	/// - one being removed (review V27-2), or released for a firmware update (review V27-6).
	private func offlineRadio(listedBy deviceId: UUID, radio num: Int64) -> OfflineRadio? {
		let ids = Set(RadioDeviceIds.devices(of: num, among: knownNodeNums.keys, nodeNums: knownNodeNums)).union([deviceId])
		guard !ids.contains(where: { isRadioConnected($0) }), radiosReleasedForUpdate.isDisjoint(with: ids),
			  knownRadios.contains(where: { $0.nodeNum == num }), !isRadioConnected(nodeNum: num), !radiosBeingRemoved.contains(num) else {
			return nil
		}
		let name = radioName(for: RadioWindow(deviceId: deviceId, nodeNum: num)) ?? num.toHex()
		return OfflineRadio(deviceId: deviceId, nodeNum: num, name: name)
	}

	/// The user's radios that are off, by name, each with the device it was last connected on: the
	/// Mac lists them with the connected ones, to open, connect or remove (W-02).
	var offlineKnownRadios: [OfflineRadio] {
		knownRadios
			.compactMap { radio in deviceId(ofRadio: radio.nodeNum).flatMap { offlineRadio($0) } }
			.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
	}

	/// The device to connect radio `deviceId` with: discovery's, or a saved manual connection.
	/// Nil until discovery sees it.
	func connectableDevice(_ deviceId: UUID) -> Device? {
		devices.first { $0.id == deviceId } ?? ManualConnectionList.shared.connectionsList.first { $0.id == deviceId }
	}

	/// The device to connect `radio`, which is off, with: one of the devices it's known by that
	/// discovery sees now or that's saved as a manual connection, its own (`radio.deviceId`)
	/// first, then the one it last connected on (W-03), one recognised by its Bluetooth name
	/// included (T474). A window opened for its serial port connects it over Bluetooth once the
	/// cable is out, say. Its Bluetooth and Bonjour devices, which only it answers on, come before
	/// another serial port it was known on: such a port only when nothing else of it is listed, as
	/// another radio may be plugged in there now, which its Connect then doesn't connect (T474). Not
	/// a port left alone (`isLeftAlone`, T473), nor another saved manual TCP address it's known by
	/// (`RadioDeviceIds.isByAddress`). The device it's listed by counts as its while no radio is
	/// known on it, as its status counts it (`status(of:)`, T474). Nil until one can be connected.
	func connectTarget(for radio: OfflineRadio) -> Device? {
		let listed = (devices + ManualConnectionList.shared.connectionsList).filter { !isLeftAlone($0.id) }
		let connectable = Set(listed.map(\.id))
		var nodeNums = knownNodeNums
		if nodeNums[radio.deviceId] == nil {
			nodeNums[radio.deviceId] = radio.nodeNum
		}
		let preferred = [radio.deviceId] + [deviceId(ofRadio: radio.nodeNum)].compactMap { $0 }
		let byAddress = Set(listed.filter(RadioDeviceIds.isByAddress).map(\.id))
		let ports = Set(listed.filter { $0.transportType == .serial }.map(\.id))
		let target = RadioDeviceIds.connectTarget(for: radio.nodeNum, preferring: preferred, connectable: connectable, byAddress: byAddress, nodeNums: nodeNums)
			?? RadioDeviceIds.connectTarget(for: radio.nodeNum, preferring: preferred, connectable: connectable, byAddress: byAddress.subtracting(ports), nodeNums: nodeNums)
		return target.flatMap(connectableDevice)
	}

	/// Radio `radioNum` dropped and is being tried again, on any device it's known by. Not while
	/// Automatically Connect is off (`bringsRadiosBack`).
	func isBeingBroughtBack(_ radioNum: Int64) -> Bool {
		bringsRadiosBack && !RadioDeviceIds.devices(of: radioNum, among: additionalRadioReconnects.keys, nodeNums: knownNodeNums).isEmpty
	}

	/// The device to connect `radio`, which is off, with when discovery doesn't list it: its
	/// Bluetooth peripheral, by the id CoreBluetooth knows it by (T472), the last one it connected
	/// on over Bluetooth, also when it was connected over USB or TCP since (`RadioDevices`, T473).
	/// The connect then goes through as soon as the radio is in range, bounded so a radio that isn't
	/// doesn't hold the scan paused. Nil for a radio never connected over Bluetooth, which discovery
	/// has to see first; a saved manual TCP address is `connectTarget`'s.
	func bluetoothTarget(for radio: OfflineRadio) -> Device? {
		let remembered = RadioDevices.devices(of: radio.nodeNum, store: radioDevicesStore).first { $0.kind == .ble }?.id
		// Recognised by its Bluetooth name this session (T474).
		let recognised = nameMatchedDevices.filter { $0.value == radio.nodeNum }.keys.min { $0.uuidString < $1.uuidString }
		let last = radioLastTransports[radio.nodeNum] == .ble ? radioLastDeviceIds[radio.nodeNum] : nil
		guard let id = remembered ?? recognised ?? last, knownNodeNums[id] == radio.nodeNum else { return nil }
		return Device(id: id, name: radio.name, transportType: .ble, identifier: id.uuidString, num: radio.nodeNum)
	}

	/// What `radio`, which is off, is doing, for its row (T472): the real state, not what the app
	/// means to do. Why its last connect failed, until the next one starts or the user disconnects
	/// it. Otherwise, while it's waiting to come back (a wait, or with one radio discovery's
	/// auto-connect of the preferred radio), whether discovery sees it on a device it's known by.
	/// Not connected when nothing brings it back: the user disconnected it, or Automatically Connect
	/// is off (T470). A connect that's running lists the radio as connecting instead
	/// (`connectingRadios`), not as off.
	func status(of radio: OfflineRadio) -> OfflineRadioStatus {
		// Every device it's known by, Bluetooth, USB and network (T473); not a serial port or manual
		// TCP address another radio is connected on now (W-03).
		let nums = radioNumsNow
		let ids = Set(RadioDeviceIds.devices(of: radio.nodeNum, among: knownNodeNums.keys, nodeNums: nums))
			.union([radio.deviceId].filter { (nums[$0] ?? radio.nodeNum) == radio.nodeNum })
		if let error = ids.sorted(by: { $0.uuidString < $1.uuidString }).lazy.compactMap({ self.radioConnectErrors[$0] }).first {
			return .couldNotConnect(error.localizedDescription)
		}
		let isWaiting = ids.contains { additionalRadioReconnects[$0] != nil }
			|| (awaitsFirstRadio && (radio.nodeNum == PreferredRadio.nodeNum || UUID(uuidString: PreferredRadio.peripheralId).map(ids.contains) == true))
		guard bringsRadiosBack, isWaiting else { return .notConnected }
		// A port or address left alone until it's unplugged isn't a sighting of it (T473).
		return devices.contains { ids.contains($0.id) && !isLeftAlone($0.id) } ? .notConnected : .notSeenYet
	}

	/// The radios whose connect is running but that aren't connected: waiting for the handshake gate
	/// or for the transport, or between tries, the first radio's too, whose attempt keeps its session
	/// while its link is down. Listed with the connected ones, as connecting, rather than not at all
	/// (T472). Once its link is up a radio is in `connectedRadios`.
	var connectingRadios: [Device] {
		let listed = Set(connectedRadios.map(\.id))
		return connectAttempts.values
			.filter { !$0.isCancelled && !listed.contains($0.device.id) }
			.map(\.device)
			.sorted { $0.name < $1.name }
	}

	/// Whether the radios waiting to come back connect on their own now (T470). Not while
	/// Automatically Connect is off: their waits go on without connecting, as `main` connects nothing
	/// then, and each reads as off, with Connect, as a radio the user disconnected does (W-02).
	/// Turned on again, they read as coming back, and connect (`automaticConnectChanged`).
	var bringsRadiosBack: Bool {
		UserDefaults.autoconnectOnDiscovery
	}

	/// The peripheral id of `window`'s radio, on the device it's on now (`currentDeviceId(for:)`).
	/// For `.firstRadio`, `PreferredRadio.peripheralId`.
	func radioPeripheralId(for window: RadioWindow) -> String {
		guard let deviceId = window.deviceId else { return PreferredRadio.peripheralId }
		return (currentDeviceId(for: window) ?? deviceId).uuidString
	}

	/// What `window`'s radio reported: its firmware edition, version and region presets. For
	/// `.firstRadio`, the manager's `firmwareEdition`, `connectedVersion` and `loRaRegionPresets`.
	func firmwareEdition(for window: RadioWindow) -> FirmwareEditions {
		session(for: window)?.firmwareEdition ?? .vanilla
	}

	func firmwareVersion(for window: RadioWindow) -> String? {
		session(for: window)?.device.firmwareVersion
	}

	func loRaRegionPresets(for window: RadioWindow) -> [Config.LoRaConfig.RegionCode: RegionPresetInfo] {
		session(for: window)?.loRaRegionPresets ?? [:]
	}

	/// Whether `window`'s radio's firmware is below the minimum, which puts the update gate over
	/// the window. For `.firstRadio`, `firmwareUpdateRequired`.
	func firmwareUpdateRequired(for window: RadioWindow) -> Bool {
		guard window.deviceId != nil else { return firmwareUpdateRequired }
		return linkStatus(for: window).firmwareUpdateRequired
	}

	/// When `window`'s radio last finished sending its configuration. For `.firstRadio`,
	/// `lastConfigRefresh`.
	func lastConfigRefresh(for window: RadioWindow) -> Date? {
		guard window.deviceId != nil else { return lastConfigRefresh }
		return session(for: window)?.lastConfigRefresh
	}

	/// `window`'s radio's LoRa region as last reported or saved, by raw value; nil while it's
	/// disconnected or before its LoRa config arrives.
	func loRaRegionCode(for window: RadioWindow) -> Int? {
		session(for: window)?.loRaRegionCode
	}

	/// `window`'s radio's MQTT client proxy. For `.firstRadio`, `mqttProxyConnected` and `mqttTopics`.
	func mqttProxyConnected(for window: RadioWindow) -> Bool {
		session(for: window)?.mqtt?.isConnected ?? false
	}

	func mqttTopics(for window: RadioWindow) -> [String] {
		session(for: window)?.mqtt?.topics ?? []
	}

	/// `checkIsVersionSupported` for `window`'s radio: its own reported firmware
	/// (`isVersionSupported(forVersion:on:)`); for `.firstRadio`, exactly `checkIsVersionSupported`.
	func isVersionSupported(forVersion version: String, for window: RadioWindow) -> Bool {
		guard window.deviceId != nil else { return checkIsVersionSupported(forVersion: version) }
		guard let session = session(for: window) else {
			// Disconnected: the version it last reported, not another radio's (review V11).
			return Self.isFirmwareSupported(knownFirmwareVersions[radioNodeNum(for: window)], minimum: version)
		}
		return isVersionSupported(forVersion: version, on: session)
	}

	/// The device whose connection `window` shows (`linkStatus(for:)`) and its Disconnect acts on:
	/// the one its radio is on now (`currentDeviceId(for:)`). While its radio is neither connected
	/// nor connecting there, the window's own device instead while that's connecting, before the
	/// radio on it has reported its number, when the radio last known there is the window's: on a
	/// serial port or a manual TCP address the radio isn't known before then (`radioNumsNow`), and
	/// the window would show it off for its whole handshake. Its session isn't the window's until
	/// then (`session(for:)`). Nil for `.firstRadio`.
	func linkDeviceId(for window: RadioWindow) -> UUID? {
		let current = currentDeviceId(for: window)
		if let current, linkStatus(of: current).isConnected || linkStatus(of: current).isConnecting {
			return current
		}
		guard let deviceId = window.deviceId, let radio = radioNum(of: window), knownNodeNums[deviceId] == radio,
			  radioNumsNow[deviceId] == nil, linkStatus(of: deviceId).isConnecting else {
			return current
		}
		return deviceId
	}

	/// `window`'s radio's connection (`linkStatus(of:)`), on the device it's on now
	/// (`linkDeviceId(for:)`); off when no device is known by it. For `.firstRadio` with no radio
	/// at all, the manager's own state.
	func linkStatus(for window: RadioWindow) -> RadioLinkStatus {
		if window.deviceId != nil {
			guard let deviceId = linkDeviceId(for: window) else {
				return RadioLinkStatus(state: .idle, canDisconnect: false, attention: nil, lastError: nil)
			}
			return linkStatus(of: deviceId)
		}
		if let deviceId = firstDeviceId {
			return linkStatus(of: deviceId)
		}
		return RadioLinkStatus(state: state, canDisconnect: allowDisconnect, attention: nil, lastError: lastConnectionError)
	}
}

/// Gives a window's views its radio's lock-down state (feature 022, T301): the passphrase sheet,
/// Settings' lock-down section and the gates that wait on it follow the window's radio. Lock Now
/// acknowledged is handled by the manager (`lockdownStateChanged`).
struct WindowLockdownScope: ViewModifier {
	@ObservedObject private var accessoryManager = AccessoryManager.shared
	@Environment(\.windowRadio) private var windowRadio

	func body(content: Content) -> some View {
		content.environmentObject(accessoryManager.session(for: windowRadio)?.lockdown ?? LockdownCoordinator.noRadio)
	}
}
