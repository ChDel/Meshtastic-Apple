//
//  UserDefaults.swift
//  Meshtastic
//
//  Copyright(c) Garth Vander Houwen 4/24/23.
//

import Foundation
import OSLog

@propertyWrapper
struct UserDefault<T: Decodable> {
	let key: UserDefaults.Keys
	let defaultValue: T

	init(_ key: UserDefaults.Keys, defaultValue: T) {
		self.key = key
		self.defaultValue = defaultValue
	}

	var wrappedValue: T {
		get {
			if defaultValue is any RawRepresentable {
				let storedValue = UserDefaults.standard.object(forKey: key.rawValue)

				guard let storedValue,
				let jsonString = (storedValue is String) ? "\"\(storedValue)\"" : "\(storedValue)",
				let data = jsonString.data(using: .utf8),
				let value = (try? JSONDecoder().decode(T.self, from: data)) else { return defaultValue }

				return value
			}

			return UserDefaults.standard.object(forKey: key.rawValue) as? T ?? defaultValue
		}
		set {
			UserDefaults.standard.set((newValue as? any RawRepresentable)?.rawValue ?? newValue, forKey: key.rawValue)
		}
	}
}

extension UserDefaults {
	enum Keys: String, CaseIterable {
		case preferredPeripheralId
		case preferredPeripheralNum
		case provideLocation
		case provideLocationInterval
		case mapLayer
		case enableMapWaypoints
		case meshMapRecentering
		case meshMapShowNodeHistory
		case meshMapShowRouteLines
		case enableMapConvexHull
		case enableMapRecentering
		case enableMapNodeHistoryPins
		case enableMapRouteLines
		case enableMapTraffic
		case enableMapPointsOfInterest
		case enableMapPreciseLocationsOnly
		case enableOfflineMaps
		case enableMapShowFavorites
		case mapTileServer
		case enableOverlayServer
		case mapOverlayServer
		case mapTilesAboveLabels
		case mapUseLegacy
		case enableDetectionNotifications
		case detectionSensorRole
		case enableSmartPosition
		case newNodeNotifications
		case nodeNotificationsAutoDisabledForEvent
		case nodeNotificationsUserOverrideForEvent
		case lowBatteryNotifications
		case channelMessageNotifications
		case waypointNotifications
		case modemPreset
		case firmwareVersion
		case hardwareModel
		case environmentEnableWeatherKit
		case enableAdministration
		case mapReportingOptIn
		case firstLaunch
		case showDeviceOnboarding
		case usageDataAndCrashReporting
		case autoconnectOnDiscovery
		case purgeStaleNodeDays
		case manualConnections
		case testIntEnum
		case testDoubleValue
		case lastDeviceAPIUpdate
		case lastDeviceImageAndLinkUpdate
		case lastFirmwareAPIUpdate
		case firmwareUpdateNotificationKeys
		case lastEventFirmwareAPIUpdate
		case lastEventFirmwareAPIAttempt
		case useEventTheme
		case pairedPeripheralIds
		case migratedPreferredPeripheralPairing
		case radioSetupOfferedNodeNums
	}

	func reset() {
		Keys.allCases.forEach { removeObject(forKey: $0.rawValue) }
	}

	@UserDefault(.preferredPeripheralId, defaultValue: "")
	static var preferredPeripheralId: String

	@UserDefault(.preferredPeripheralNum, defaultValue: 0)
	static var preferredPeripheralNum: Int

	@UserDefault(.provideLocation, defaultValue: false)
	static var provideLocation: Bool

	@UserDefault(.provideLocationInterval, defaultValue: 30)
	static var provideLocationInterval: Int

	@UserDefault(.mapLayer, defaultValue: .standard)
	static var mapLayer: MapLayer

	@UserDefault(.enableMapWaypoints, defaultValue: true)
	static var enableMapWaypoints: Bool

	@UserDefault(.enableMapRecentering, defaultValue: false)
	static var enableMapRecentering: Bool

	@UserDefault(.enableMapNodeHistoryPins, defaultValue: false)
	static var enableMapNodeHistoryPins: Bool

	@UserDefault(.enableMapRouteLines, defaultValue: false)
	static var enableMapRouteLines: Bool

	@UserDefault(.enableMapConvexHull, defaultValue: false)
	static var enableMapConvexHull: Bool

	@UserDefault(.enableMapTraffic, defaultValue: false)
	static var enableMapTraffic: Bool

	@UserDefault(.enableMapPointsOfInterest, defaultValue: false)
	static var enableMapPointsOfInterest: Bool

	@UserDefault(.enableMapPreciseLocationsOnly, defaultValue: false)
	static var enableMapPreciseLocationsOnly: Bool

	@UserDefault(.enableMapShowFavorites, defaultValue: false)
	static var enableMapShowFavorites: Bool

	@UserDefault(.enableDetectionNotifications, defaultValue: false)
	static var enableDetectionNotifications: Bool

	@UserDefault(.detectionSensorRole, defaultValue: .sensor)
	static var detectionSensorRole: DetectionSensorRole

	@UserDefault(.enableSmartPosition, defaultValue: false)
	static var enableSmartPosition: Bool

	@UserDefault(.channelMessageNotifications, defaultValue: true)
	static var channelMessageNotifications: Bool


	@UserDefault(.waypointNotifications, defaultValue: true)
	static var waypointNotifications: Bool

	@UserDefault(.newNodeNotifications, defaultValue: true)
	static var newNodeNotifications: Bool

	@UserDefault(.nodeNotificationsAutoDisabledForEvent, defaultValue: false)
	static var nodeNotificationsAutoDisabledForEvent: Bool

	@UserDefault(.nodeNotificationsUserOverrideForEvent, defaultValue: false)
	static var nodeNotificationsUserOverrideForEvent: Bool

	@UserDefault(.lowBatteryNotifications, defaultValue: true)
	static var lowBatteryNotifications: Bool

	@UserDefault(.modemPreset, defaultValue: 0)
	static var modemPreset: Int

	@UserDefault(.hardwareModel, defaultValue: "Unset")
	static var hardwareModel: String

	@UserDefault(.environmentEnableWeatherKit, defaultValue: true)
	static var environmentEnableWeatherKit: Bool

	@UserDefault(.enableAdministration, defaultValue: false)
	static var enableAdministration: Bool

	@UserDefault(.mapReportingOptIn, defaultValue: false)
	static var mapReportingOptIn: Bool

	@UserDefault(.usageDataAndCrashReporting, defaultValue: true)
	static var usageDataAndCrashReporting: Bool

	@UserDefault(.firstLaunch, defaultValue: true)
	static var firstLaunch: Bool

	@UserDefault(.showDeviceOnboarding, defaultValue: false)
	static var showDeviceOnboarding: Bool

	@UserDefault(.autoconnectOnDiscovery, defaultValue: true)
	static var autoconnectOnDiscovery: Bool

	@UserDefault(.purgeStaleNodeDays, defaultValue: 0)
	static var purgeStaleNodeDays: Double

	@UserDefault(.testIntEnum, defaultValue: .one)
	static var testIntEnum: TestIntEnum

	@UserDefault(.firmwareUpdateNotificationKeys, defaultValue: [])
	static var firmwareUpdateNotificationKeys: [String]

	static var firmwareUpdateNotificationKeySet: Set<String> {
		Set(firmwareUpdateNotificationKeys)
	}

	static func recordFirmwareUpdateNotificationKey(_ key: String) {
		var keys = firmwareUpdateNotificationKeySet
		keys.insert(key)
		firmwareUpdateNotificationKeys = keys.sorted()
	}

	/// Radios the setup flow has opened for on its own, by node number, so it offers itself
	/// once per radio. Opening it from Connect or Settings does not count.
	@UserDefault(.radioSetupOfferedNodeNums, defaultValue: [])
	static var radioSetupOfferedNodeNums: [Int]

	static var radioSetupOfferedNodeNumSet: Set<Int64> {
		Set(radioSetupOfferedNodeNums.map { Int64($0) })
	}

	static func markRadioSetupOffered(nodeNum: Int64) {
		var nums = radioSetupOfferedNodeNumSet
		nums.insert(nodeNum)
		radioSetupOfferedNodeNums = nums.map { Int($0) }.sorted()
	}

	/// UUIDs of BLE peripherals we have successfully bonded with (subscription to an
	/// encrypted characteristic confirmed). Used only as a *hint*: on a first-ever
	/// connection we allow a long window for the user to enter the pairing PIN, while
	/// already-bonded peripherals keep the fast reconnect timeouts. Ground truth is
	/// still the CoreBluetooth callbacks — a stale hint only affects the timeout length,
	/// never correctness.
	@UserDefault(.pairedPeripheralIds, defaultValue: [])
	static var pairedPeripheralIds: [String]

	static func isPairedPeripheral(_ id: UUID) -> Bool {
		pairedPeripheralIds.contains(id.uuidString)
	}

	static func rememberPairedPeripheral(_ id: UUID) {
		var ids = Set(pairedPeripheralIds)
		guard ids.insert(id.uuidString).inserted else { return }
		pairedPeripheralIds = ids.sorted()
	}

	static func forgetPairedPeripheral(_ id: UUID) {
		var ids = Set(pairedPeripheralIds)
		guard ids.remove(id.uuidString) != nil else { return }
		pairedPeripheralIds = ids.sorted()
	}

	/// One-time flag: whether the legacy `preferredPeripheralId` has been migrated into
	/// `pairedPeripheralIds`. Once set, the preferred-peripheral fallback is never consulted for
	/// bonding decisions again, so a bond the user later removes can self-heal back to the long
	/// pairing window instead of being pinned to the fast reconnect timeout.
	@UserDefault(.migratedPreferredPeripheralPairing, defaultValue: false)
	static var migratedPreferredPeripheralPairing: Bool
	
	static var manualConnections: [Device] {
		get {
			// Retrieve data from UserDefaults
			guard let data = UserDefaults.standard.data(forKey: Keys.manualConnections.rawValue) else {
				return []
			}
			
			// Decode the Data back to [Device]
			do {
				let decoder = JSONDecoder()
				let devices = try decoder.decode([Device].self, from: data)
				return devices
			} catch {
				return []
			}
		}
		set {
			do {
				// Encode the [Device] to Data
				let encoder = JSONEncoder()
				let data = try encoder.encode(newValue)
				
				// Store the Data in UserDefaults
				UserDefaults.standard.set(data, forKey: Keys.manualConnections.rawValue)
			} catch {
				Logger.transport.error("💥 Failed to encode manualConnections: \(error, privacy: .public)")
			}
		}
	}
	@UserDefault(.lastDeviceAPIUpdate, defaultValue: .distantPast)
	static var lastDeviceAPIUpdate: Date

	/// When the device image + msh.to link network pass last completed. Throttles that pass (see
	/// `MeshtasticAPI.staleDeviceImageLinkInterval`); reset to `.distantPast` by `clearDatabase`
	/// so a database clear still forces a restore regardless of the throttle window.
	///
	/// Write through `DeviceImageLinkThrottle`, not directly: the refresh pass runs detached and a
	/// clear can land mid-pass, so the two writers need the throttle's generation check to stop a
	/// superseded pass from overwriting the clear's reset.
	@UserDefault(.lastDeviceImageAndLinkUpdate, defaultValue: .distantPast)
	static var lastDeviceImageAndLinkUpdate: Date

	@UserDefault(.lastFirmwareAPIUpdate, defaultValue: .distantPast)
	static var lastFirmwareAPIUpdate: Date

	@UserDefault(.lastEventFirmwareAPIUpdate, defaultValue: .distantPast)
	static var lastEventFirmwareAPIUpdate: Date

	/// Last live-manifest refresh attempt, successful or not. This prevents an offline launch
	/// loop from retrying the same first-party endpoint on every metadata lookup.
	@UserDefault(.lastEventFirmwareAPIAttempt, defaultValue: .distantPast)
	static var lastEventFirmwareAPIAttempt: Date

	/// Whether event highlight colors are used across the app and edition fonts are used in the
	/// event info sheet. Standard navigation backgrounds remain unchanged.
	@UserDefault(.useEventTheme, defaultValue: true)
	static var useEventTheme: Bool

	/// Feature 022 (T462): set while the store's channel conversations are kept by key, with
	/// several radios, when `main`'s reconcile and its records stand still. Cleared once the store
	/// is back to one radio and its conversations are settled per channel
	/// (`ChannelConversations.reconcileOneRadio`, or `settleOneRadio` while the radio's LoRa
	/// settings aren't saved), and only once a settle has saved. It describes the store, not a
	/// setting, so it isn't in `Keys` and Reset App Settings leaves it; a full backup restore,
	/// which replaces the store, clears it and checks the restored store again
	/// (`NodeBackupManager.recheckChannelKeys(using:defaults:)`).
	var channelConversationsKeptByKey: Bool {
		get { bool(forKey: Self.channelConversationsKeptByKeyName) }
		set { self.set(newValue, forKey: Self.channelConversationsKeptByKeyName) }
	}

	/// `channelConversationsKeptByKey` in the app's defaults.
	static var channelConversationsKeptByKey: Bool {
		get { standard.channelConversationsKeptByKey }
		set { standard.channelConversationsKeptByKey = newValue }
	}

	private static let channelConversationsKeptByKeyName = "channelConversationsKeptByKey"

	/// Feature 022 (T462): whether the store has been checked, once ever at launch, for channel keys
	/// that a build of this branch from before `channelConversationsKeptByKey` wrote
	/// (`MeshPackets.upgradeChannelData`; on a launch before the first unlock, once the store is
	/// reopened, `PersistenceController.observeFirstUnlockToReopenStore`). Cleared only by a full
	/// backup restore, which replaces the store and checks the restored one before its backfill
	/// (`NodeBackupManager.recheckChannelKeys(using:defaults:)`, from `BackupManagement` under the
	/// handshake gate): a store cleared since has no keys, and one radio's keys written from then
	/// on aren't a reason to settle. The background backfill, which writes keys, waits for it
	/// (`MeshPackets.runMultiRadioMaintenance`).
	var channelConversationsKeyCheckDone: Bool {
		get { bool(forKey: Self.channelConversationsKeyCheckDoneName) }
		set { self.set(newValue, forKey: Self.channelConversationsKeyCheckDoneName) }
	}

	private static let channelConversationsKeyCheckDoneName = "channelConversationsKeyCheckDone"

	/// Feature 022 (T472): every one of the user's radios was remembered once, at the first launch
	/// with a build where only the user's Disconnect keeps a radio from coming back
	/// (`AccessoryManager.rememberUsersRadiosOnce`). Before, a radio only ever connected as the first
	/// radio wasn't remembered, and the store can't tell that from a Disconnect.
	var usersRadiosRemembered: Bool {
		get { bool(forKey: Self.usersRadiosRememberedName) }
		set { self.set(newValue, forKey: Self.usersRadiosRememberedName) }
	}

	private static let usersRadiosRememberedName = "usersRadiosRemembered"

	/// Feature 022 (T472): the radios the user disconnected, by node number, until the user connects
	/// them again. Kept apart from `MyInfoEntity.autoConnect`, which is false in a store from `main`
	/// or an older build for radios the user never disconnected, also in a restored backup: only this
	/// keeps a single radio off at launch (`AccessoryManager.keepOnlyRadioOffIfDisconnected`).
	/// Written with `autoConnect` (`MeshPackets.setRadioAutoConnect`, `noteRadioConnected`).
	var radiosDisconnectedByUser: Set<Int64> {
		get { Set(((array(forKey: Self.radiosDisconnectedByUserName) as? [NSNumber]) ?? []).map(\.int64Value)) }
		set { self.set(newValue.sorted().map { NSNumber(value: $0) }, forKey: Self.radiosDisconnectedByUserName) }
	}

	/// Records whether the user disconnected radio `radioNum`, or connected it again.
	func noteRadio(_ radioNum: Int64, disconnectedByUser disconnected: Bool) {
		var radios = radiosDisconnectedByUser
		let changed = disconnected ? radios.insert(radioNum).inserted : radios.remove(radioNum) != nil
		if changed {
			radiosDisconnectedByUser = radios
		}
	}

	private static let radiosDisconnectedByUserName = "radiosDisconnectedByUser"
}

enum TestIntEnum: Int, Decodable {
	case one = 1
	case two
	case three
}
