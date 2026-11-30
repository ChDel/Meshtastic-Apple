//
//  MeshLiveActivityManager.swift
//  Meshtastic
//
//  Copyright(c) Garth Vander Houwen 10/17/26.
//
//  Starts, updates and ends the Live Activity. One runs at a time, in the mode
//  the user picked: a mesh status glance, or one tracked node. Mesh status
//  follows the widget snapshot; a tracked node is re-read when a packet from
//  it arrives. A dropped link marks the activity disconnected rather than
//  ending it, because the app reconnects through the same state; only a
//  disconnect the user asked for, or a radio switch, ends it.
//
//  The class compiles everywhere so its callers need no platform checks; on
//  platforms without Live Activities every method does nothing.
//

import Combine
import Foundation
import OSLog
import SwiftData
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
import ActivityKit
#endif

@MainActor
final class MeshLiveActivityManager: ObservableObject {
	static let shared = MeshLiveActivityManager()

	/// The running activity's mode; nil when none is running.
	@Published private(set) var currentMode: LiveActivityMode?
	/// The tracked node's short name, when tracking one.
	@Published private(set) var trackedNodeShortName: String?
	/// When the running activity stops updating; the system caps it at 8 hours.
	@Published private(set) var updatesEndAt: Date?
	/// Live Activities are supported here and turned on in Settings.
	@Published private(set) var isAvailable = false

#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
	private typealias Attributes = MeshLiveActivityAttributes
	private typealias Content = MeshLiveActivityAttributes.ContentState

	/// Mesh status: no change for this long, and the activity reads as stale.
	/// LocalStats arrive about every 15 minutes.
	private static let meshStatusStaleAfter: TimeInterval = 20 * 60
	/// Track a node: stale once it hasn't been heard for this long, the same
	/// window the app uses for online.
	private static let trackedNodeStaleAfter: TimeInterval = 2 * 3600
	/// A packet from the tracked node arrives before its writes land.
	private static let trackedReadDelay: Duration = .seconds(3)
	/// The id of the activity CarPlay started, kept across relaunches so the
	/// car disconnecting still ends it.
	private static let carPlayActivityKey = "liveActivityStartedByCarPlay"

	private var activity: Activity<Attributes>?
	private var lastContent: Content?
	private var lastStaleDate: Date?
	/// The connection as the activity shows it; the one place that sets it.
	private var connection: WidgetConnectionState = .disconnected
	/// The newest battery reading handed over from the radio's telemetry, for
	/// the radio it came from.
	private var radioBattery: (num: Int64, level: Int32)?
	private var startTask: Task<Void, Never>?
	private var stateTask: Task<Void, Never>?
	private var enablementTask: Task<Void, Never>?
	private var trackedReadTask: Task<Void, Never>?
	/// True while a read waits out the delay after a packet; a read the broker
	/// asks for then would land before the packet's writes.
	private var trackedReadIsDelayed = false
	private var packetSubscription: AnyCancellable?
	/// The radio the running activity describes when it isn't the first radio: the
	/// one CarPlay started it for, CarPlay's radio (feature 022, T462). The widget
	/// snapshot and `connection` describe the first radio, so this one's readings
	/// and link are its own. Nil for an activity of the first radio, as on main.
	private var otherRadio: Int64?
	private var otherRadioReadTask: Task<Void, Never>?
	private var otherRadioSubscriptions = Set<AnyCancellable>()
	/// The start in progress: the radio it's for and whether CarPlay asked for it
	/// (T462). Nil once it has started or given up.
	private var pendingStart: PendingStart?

	private struct PendingStart {
		let id: UUID
		let radioNum: Int64
		let byCarPlay: Bool
	}
#endif

	private init() {}

	// MARK: - Lifecycle

	/// At launch: picks up an activity that survived a relaunch, ends the rest,
	/// and follows the Settings switch.
	func start() {
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
		let authorization = ActivityAuthorizationInfo()
		isAvailable = authorization.areActivitiesEnabled
		enablementTask = Task { [weak self] in
			for await enabled in authorization.activityEnablementUpdates {
				self?.isAvailable = enabled
			}
		}

		// The list keeps ended activities while they're still on screen; only a
		// live one can be picked up.
		let all = Activity<Attributes>.activities
		let live = all.filter { $0.activityState == .active || $0.activityState == .stale }
		if let survivor = live.first {
			adopt(survivor)
			// Shown disconnected until the radio reconnects; a different radio ends it.
			connection = .disconnected
			pushCurrent()
		}
		for other in all where other.id != live.first?.id {
			Task { await other.end(nil, dismissalPolicy: .immediate) }
		}

		packetSubscription = AccessoryManager.shared.packetEvents
			.receive(on: DispatchQueue.main)
			.sink { [weak self] event in
				MainActor.assumeIsolated {
					self?.packetHeard(from: event.from)
				}
			}

		// An activity of a radio other than the first follows that radio's link,
		// which the manager changes with (T462).
		AccessoryManager.shared.objectWillChange
			.receive(on: DispatchQueue.main)
			.throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true)
			.sink { [weak self] _ in
				MainActor.assumeIsolated {
					self?.otherRadioLinkChanged()
				}
			}
			.store(in: &otherRadioSubscriptions)
		// Sent before the radio's link closes.
		AccessoryManager.shared.radioDisconnectedByUser
			.sink { [weak self] deviceId in
				MainActor.assumeIsolated {
					self?.otherRadioDisconnectedByUser(deviceId)
				}
			}
			.store(in: &otherRadioSubscriptions)
#endif
	}

	/// Starts a Live Activity in `mode`, replacing any that's running. Starts
	/// run one at a time; a newer one cancels an older one still in progress.
	/// `radio` is the radio it describes; nil is the first radio. CarPlay names
	/// its own radio, which needn't be the first one (T462).
	func start(mode: LiveActivityMode, startedByCarPlay: Bool = false, radio: Int64? = nil) {
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
		guard let radioNum = canStart(mode, radio: radio) else { return }
		let other: Int64? = radioNum == AccessoryManager.shared.activeDeviceNum ? nil : radioNum

		let context = PersistenceController.shared.context
		let radioUser = getNodeInfo(id: radioNum, context: context)?.user
		var nodeShortName: String?
		var nodeLongName: String?
		if let num = mode.trackedNodeNum {
			let user = getNodeInfo(id: num, context: context)?.user
			nodeShortName = user?.shortName ?? String(num.toHex().suffix(4))
			nodeLongName = user?.localLongName?.addingVariationSelectors ?? num.toHex()
		}
		let attributes = Attributes(
			mode: mode,
			startedAt: Date(),
			radioNum: radioNum,
			radioShortName: radioUser?.shortName ?? "?",
			radioLongName: radioUser?.localLongName?.addingVariationSelectors ?? String(localized: "Meshtastic"),
			nodeShortName: nodeShortName,
			nodeLongName: nodeLongName
		)

		let previous = startTask
		previous?.cancel()
		let startId = UUID()
		pendingStart = PendingStart(id: startId, radioNum: radioNum, byCarPlay: startedByCarPlay)
		startTask = Task {
			defer {
				if pendingStart?.id == startId { pendingStart = nil }
			}
			_ = await previous?.value
			guard !Task.isCancelled else { return }
			await endAll()
			var content = Content(connection: connection, updatedAt: Date())
			if mode == .meshStatus, let other {
				let reading = await MeshPackets.shared.liveActivityRadioReading(radioNum: other)
				content = otherRadioContent(reading, snapshot: WidgetSnapshotStore.load(), radioNum: other, base: nil)
			} else if mode == .meshStatus {
				content = meshStatusContent(from: WidgetSnapshotStore.load(), radioNum: radioNum)
			} else if let num = mode.trackedNodeNum,
					  case .found(let reading) = await MeshPackets.shared.liveActivityNodeReading(num: num, radioNum: radioNum) {
				content = trackedContent(from: reading)
			}
			// The link, the radio or the user may have moved on while this waited.
			guard !Task.isCancelled, canStart(mode, radio: radio) == radioNum else { return }
			if let other {
				content.connection = radioConnection(other)
			} else {
				content.connection = connection
			}
			let staleDate = staleDate(for: mode, content: content)
			do {
				let started = try Activity.request(
					attributes: attributes,
					content: ActivityContent(state: content, staleDate: staleDate),
					pushType: nil
				)
				UserDefaults.standard.set(startedByCarPlay ? started.id : nil, forKey: Self.carPlayActivityKey)
				adopt(started)
				otherRadio = other
				lastContent = content
				lastStaleDate = staleDate
			} catch {
				Logger.services.error("🛰️ Live Activity didn't start: \(error.localizedDescription, privacy: .public)")
			}
		}
#endif
	}

	/// Ends the running Live Activity.
	func stop() {
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
		startTask?.cancel()
		pendingStart = nil
		Task { await endAll() }
#endif
	}

	/// CarPlay starts a mesh status activity when the car connects. When it
	/// disconnects, only that one ends; one the user started keeps running.
	func endIfStartedByCarPlay() {
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
		guard let activity,
			  UserDefaults.standard.string(forKey: Self.carPlayActivityKey) == activity.id else { return }
		stop()
#endif
	}

	/// CarPlay with several radios (T462): a mesh status activity for CarPlay's
	/// radio, `radio`, while none is running or starting. When the user picks
	/// another radio for CarPlay mid-drive, the activity CarPlay started, or is
	/// starting, for the old one ends, and one for `radio` takes its place, now
	/// if it's connected, else once it connects. One the user started, or is
	/// starting, is left alone.
	func startForCarPlay(radio: Int64) {
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
		if let current = carPlayActivityRadio {
			guard current != radio else { return }
			if canStart(.meshStatus, radio: radio) == radio {
				// Ends the old one before it starts.
				start(mode: .meshStatus, startedByCarPlay: true, radio: radio)
			} else {
				stop()
			}
			return
		}
		guard currentMode == nil, pendingStart == nil else { return }
		start(mode: .meshStatus, startedByCarPlay: true, radio: radio)
#endif
	}

	// MARK: - Updates

	/// Called by the widget broker after each snapshot write.
	func meshStatusDidUpdate(_ snapshot: WidgetSnapshot) {
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
		guard let activity else { return }
		switch activity.attributes.mode {
		case .meshStatus:
			if let otherRadio {
				// The snapshot describes the first radio (T462).
				readOtherRadio(otherRadio, snapshot: snapshot)
			} else {
				pushContent(meshStatusContent(from: snapshot, radioNum: activity.attributes.radioNum))
			}
		case .trackNode:
			// The broker also runs after a node is deleted, ignored or the
			// database is cleared; a fresh read catches all three.
			scheduleTrackedRead(after: .zero)
		}
#endif
	}

	/// The connected radio's battery, from its device telemetry, with the radio
	/// it came from.
	func radioBatteryDidUpdate(_ level: Int32, radioNum: Int64) {
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
		radioBattery = (radioNum, level)
		guard let activity, activity.attributes.mode == .meshStatus,
			  activity.attributes.radioNum == radioNum, var content = lastContent,
			  content.radioBattery != level else { return }
		content.radioBattery = level
		content.updatedAt = Date()
		pushContent(content)
#endif
	}

	/// Called on every connection state change.
	func connectionStateChanged(_ state: AccessoryManagerState) {
#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
		let newConnection = Self.connection(for: state)
		// A node database download changes state once per node.
		guard newConnection != connection else { return }
		connection = newConnection
		guard let activity else { return }

		// Another radio's activity follows that radio's link, not the first radio's (T462). A switch
		// of the first radio leaves it connected; a switch to it disconnects it by the user, which
		// ends the activity (`otherRadioDisconnectedByUser`).
		if otherRadio != nil {
			pushCurrent()
			return
		}
		let accessoryManager = AccessoryManager.shared
		switch newConnection {
		case .disconnected:
			// A dropped link and a cold launch both pass through here before
			// reconnecting, so only a disconnect the user asked for ends it.
			if accessoryManager.userRequestedConnectionCancellation || accessoryManager.isSwitchingDevices {
				stop()
				return
			}
		case .connected:
			// A different radio: the activity describes the old one's mesh.
			if let activeNum = accessoryManager.activeDeviceNum, activeNum != activity.attributes.radioNum {
				stop()
				return
			}
			if activity.attributes.mode.trackedNodeNum != nil {
				scheduleTrackedRead(after: .zero)
			}
		case .connecting:
			break
		}
		pushCurrent()
#endif
	}

#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
	/// The radio to start for, or nil when an activity can't start now. `radio`
	/// other than the first radio is started for while it's connected (T462).
	private func canStart(_ mode: LiveActivityMode, radio: Int64? = nil) -> Int64? {
		let accessoryManager = AccessoryManager.shared
		if let radio, radio != accessoryManager.activeDeviceNum {
			guard isAvailable,
				  accessoryManager.linkState(ofRadio: radio).connected,
				  accessoryManager.connectedSession(forRadio: radio)?.lockdown.isBlockingSession != true,
				  mode.trackedNodeNum != radio else { return nil }
			return radio
		}
		guard isAvailable,
			  accessoryManager.isConnected,
			  let radioNum = accessoryManager.activeDeviceNum,
			  accessoryManager.activeConnection?.lockdown.isBlockingSession != true,
			  mode.trackedNodeNum != radioNum else { return nil }
		return radioNum
	}

	private static func connection(for state: AccessoryManagerState) -> WidgetConnectionState {
		switch state {
		case .subscribed, .retrievingDatabase:
			return .connected
		case .connecting, .communicating, .retrying:
			return .connecting
		case .uninitialized, .idle, .discovering:
			return .disconnected
		}
	}

	private func packetHeard(from num: Int64) {
		guard let tracked = activity?.attributes.mode.trackedNodeNum, tracked == num else { return }
		scheduleTrackedRead(after: Self.trackedReadDelay)
	}

	private func scheduleTrackedRead(after delay: Duration) {
		guard let activity, let num = activity.attributes.mode.trackedNodeNum else { return }
		guard !PersistenceController.shared.isProvisionalPendingFirstUnlock else { return }
		// A read waiting out the delay after a packet covers this request too,
		// and reads after the packet's writes land.
		if delay == .zero, trackedReadIsDelayed { return }
		let radioNum = activity.attributes.radioNum
		trackedReadTask?.cancel()
		trackedReadIsDelayed = delay > .zero
		trackedReadTask = Task { [weak self] in
			if delay > .zero {
				try? await Task.sleep(for: delay)
			}
			guard !Task.isCancelled else { return }
			self?.trackedReadIsDelayed = false
			let lookup = await MeshPackets.shared.liveActivityNodeReading(num: num, radioNum: radioNum)
			guard !Task.isCancelled, let self else { return }
			switch lookup {
			case .missing:
				// Deleted, evicted or cleared: nothing left to track.
				self.stop()
			case .found(let reading) where reading.ignored:
				self.stop()
			case .found(let reading):
				self.pushContent(self.trackedContent(from: reading))
			case .unavailable:
				// The next packet or broker build reads again.
				break
			}
		}
	}

	// MARK: - Content

	private func meshStatusContent(from snapshot: WidgetSnapshot?, radioNum: Int64) -> Content {
		var content = Content(connection: connection, updatedAt: Date())
		guard let snapshot, snapshot.radioNodeNum == radioNum else { return content }
		content.nodesOnline = snapshot.localStats?.nodesOnline
		content.nodesTotal = snapshot.localStats?.nodesTotal
		content.statsAt = snapshot.localStats?.statsAt
		content.unreadCount = snapshot.unreadChannelMessages + snapshot.unreadDirectMessages
		// The handed-over reading is newer than the snapshot's, which is read
		// before the telemetry's debounced save lands.
		if let radioBattery, radioBattery.num == radioNum {
			content.radioBattery = radioBattery.level
		} else {
			content.radioBattery = snapshot.radioBatteryLevel
		}
		return content
	}

	private func trackedContent(from reading: MeshPackets.LiveActivityNodeReading) -> Content {
		var content = Content(connection: connection, updatedAt: Date())
		content.nodeBattery = reading.battery
		content.signalRating = reading.signalRating
		content.lastHeard = reading.lastHeard
		content.hopsAway = reading.hopsAway
		content.distanceMeters = reading.distanceMeters
		return content
	}

	private func staleDate(for mode: LiveActivityMode, content: Content) -> Date {
		guard content.connection == .connected else {
			// Already stale: keep the date it went stale, so repeat updates
			// compare equal and are skipped.
			if let lastStaleDate, lastStaleDate <= Date() { return lastStaleDate }
			return Date()
		}
		switch mode {
		case .meshStatus:
			return Date().addingTimeInterval(Self.meshStatusStaleAfter)
		case .trackNode:
			return (content.lastHeard ?? Date()).addingTimeInterval(Self.trackedNodeStaleAfter)
		}
	}

	/// Re-sends the last content with the current connection.
	private func pushCurrent() {
		guard activity != nil else { return }
		var content = lastContent ?? Content(connection: activityConnection, updatedAt: Date())
		content.connection = activityConnection
		pushContent(content)
	}

	/// Sends content when something visible changed or the stale date moved.
	/// Mesh status pushes its stale date forward on every build, so it's only
	/// re-sent for that when the current one is close, which keeps a quiet but
	/// healthy mesh from reading as stale.
	private func pushContent(_ newContent: Content) {
		guard let activity else { return }
		var content = newContent
		content.connection = activityConnection
		let staleDate = staleDate(for: activity.attributes.mode, content: content)
		if let lastContent, content.sameReadings(as: lastContent), let lastStaleDate {
			let sameStaleDate = abs(staleDate.timeIntervalSince(lastStaleDate)) < 1
			let farFromStale = lastStaleDate.timeIntervalSinceNow > 5 * 60 && staleDate >= lastStaleDate
			if sameStaleDate || farFromStale { return }
		}
		lastContent = content
		lastStaleDate = staleDate
		Task {
			await activity.update(ActivityContent(state: content, staleDate: staleDate))
		}
	}

	private func adopt(_ adopted: Activity<Attributes>) {
		activity = adopted
		currentMode = adopted.attributes.mode
		trackedNodeShortName = adopted.attributes.nodeShortName
		updatesEndAt = adopted.attributes.updatesEndAt
		lastContent = adopted.content.state
		lastStaleDate = adopted.content.staleDate
		stateTask?.cancel()
		stateTask = Task { [weak self] in
			for await state in adopted.activityStateUpdates {
				if state == .ended || state == .dismissed {
					self?.clear(adopted.id)
					return
				}
			}
		}
	}

	private func clear(_ id: String) {
		guard activity?.id == id else { return }
		activity = nil
		currentMode = nil
		trackedNodeShortName = nil
		updatesEndAt = nil
		lastContent = nil
		lastStaleDate = nil
		trackedReadTask?.cancel()
		trackedReadIsDelayed = false
		otherRadio = nil
		otherRadioReadTask?.cancel()
		stateTask?.cancel()
		if UserDefaults.standard.string(forKey: Self.carPlayActivityKey) == id {
			UserDefaults.standard.removeObject(forKey: Self.carPlayActivityKey)
		}
	}

	/// Ends every activity of ours with its last content.
	private func endAll() async {
		let ending = Activity<Attributes>.activities
		// Read before `clear` forgets another radio's activity's radio.
		let finalConnection = activityConnection
		if let activity {
			clear(activity.id)
		}
		for running in ending {
			var final = running.content.state
			final.connection = finalConnection
			await running.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: .immediate)
		}
	}
#endif
}

#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
// MARK: - Another radio (T462)

extension MeshLiveActivityManager {
	/// `radioNum`'s link as the activity shows it: the first radio's is
	/// `connection`, another's comes from its own connect and session.
	private func radioConnection(_ radioNum: Int64) -> WidgetConnectionState {
		let accessoryManager = AccessoryManager.shared
		if radioNum == accessoryManager.activeDeviceNum {
			return connection
		}
		guard let deviceId = accessoryManager.deviceId(ofRadio: radioNum) else { return .disconnected }
		return Self.connection(for: accessoryManager.linkStatus(of: deviceId).state)
	}

	/// The connection the running activity shows: its radio's.
	private var activityConnection: WidgetConnectionState {
		guard let otherRadio else { return connection }
		return radioConnection(otherRadio)
	}

	/// The radio of the activity CarPlay started, running or starting; nil when
	/// there's none, or while a start the user asked for is about to replace it.
	private var carPlayActivityRadio: Int64? {
		if let pendingStart {
			return pendingStart.byCarPlay ? pendingStart.radioNum : nil
		}
		guard let activity, UserDefaults.standard.string(forKey: Self.carPlayActivityKey) == activity.id else { return nil }
		return activity.attributes.radioNum
	}

	/// The manager changed: another radio's activity shows that radio's link,
	/// reads it again when it's back, and ends while it's being removed.
	private func otherRadioLinkChanged() {
		guard activity != nil, let otherRadio else { return }
		if AccessoryManager.shared.radiosBeingRemoved.contains(otherRadio) {
			stop()
			return
		}
		let link = radioConnection(otherRadio)
		guard link != lastContent?.connection else { return }
		if link == .connected {
			readOtherRadio(otherRadio, snapshot: WidgetSnapshotStore.load())
		} else {
			pushCurrent()
		}
	}

	/// The user disconnected a radio: another radio's activity ends with its
	/// radio, as the first radio's does.
	private func otherRadioDisconnectedByUser(_ deviceId: UUID) {
		guard activity != nil, let otherRadio else { return }
		let accessoryManager = AccessoryManager.shared
		guard accessoryManager.knownNodeNums[deviceId] == otherRadio
			|| accessoryManager.deviceId(ofRadio: otherRadio) == deviceId else { return }
		stop()
	}

	/// Reads another radio's node counts and battery, then shows them with the
	/// snapshot's unread count.
	private func readOtherRadio(_ radioNum: Int64, snapshot: WidgetSnapshot?) {
		guard !PersistenceController.shared.isProvisionalPendingFirstUnlock else { return }
		otherRadioReadTask?.cancel()
		otherRadioReadTask = Task { [weak self] in
			let reading = await MeshPackets.shared.liveActivityRadioReading(radioNum: radioNum)
			guard !Task.isCancelled, let self, self.otherRadio == radioNum else { return }
			self.pushContent(self.otherRadioContent(reading, snapshot: snapshot, radioNum: radioNum, base: self.lastContent))
		}
	}

	/// Mesh status for a radio other than the first, which the widget snapshot
	/// doesn't describe: its own node counts and battery. The unread count is the
	/// snapshot's, which with several radios connected counts every radio's
	/// messages, as the app's badge does. What a failed read leaves out stays as
	/// it was in `base`.
	private func otherRadioContent(
		_ reading: MeshPackets.LiveActivityRadioReading?,
		snapshot: WidgetSnapshot?,
		radioNum: Int64,
		base: MeshLiveActivityAttributes.ContentState?
	) -> MeshLiveActivityAttributes.ContentState {
		var content = base ?? MeshLiveActivityAttributes.ContentState(connection: radioConnection(radioNum), updatedAt: Date())
		content.connection = radioConnection(radioNum)
		content.updatedAt = Date()
		if let reading {
			content.nodesOnline = reading.nodesOnline
			content.nodesTotal = reading.nodesTotal
			content.statsAt = reading.statsAt
			content.radioBattery = reading.battery
		}
		// The handed-over reading is newer than the store's.
		if let radioBattery, radioBattery.num == radioNum {
			content.radioBattery = radioBattery.level
		}
		if let snapshot {
			content.unreadCount = snapshot.unreadChannelMessages + snapshot.unreadDirectMessages
		}
		return content
	}
}
#endif

#if os(iOS) && !targetEnvironment(macCatalyst) && canImport(ActivityKit)
// MARK: - Another radio's reading (T462)

extension MeshPackets {
	/// What the Live Activity shows of a radio other than the first: its newest
	/// LocalStats and its battery. Read on this actor, as `LiveActivityNodeReading`
	/// is, so a reading taken right after its LocalStats isn't a debounced save behind.
	struct LiveActivityRadioReading: Sendable {
		let nodesOnline: Int32?
		let nodesTotal: Int32?
		/// When the LocalStats behind the counts were taken.
		let statsAt: Date?
		let battery: Int32?
	}

	/// Nil when this instance was retired or the fetch failed.
	func liveActivityRadioReading(radioNum: Int64) -> LiveActivityRadioReading? {
		guard !invalidated else { return nil }
		var statsDescriptor = FetchDescriptor<TelemetryEntity>(
			predicate: TelemetryEntity.predicate(forNode: radioNum, metricsType: 4),
			sortBy: [SortDescriptor(\.time, order: .reverse)]
		)
		statsDescriptor.fetchLimit = 1
		var radioDescriptor = FetchDescriptor<NodeInfoEntity>(predicate: #Predicate { $0.num == radioNum })
		radioDescriptor.fetchLimit = 1
		do {
			// Rows with no timestamp are left out, as the widget snapshot leaves them out.
			let newest = try modelContext.fetch(statsDescriptor).first
			let stats = newest?.time == nil ? nil : newest
			let battery = try modelContext.fetch(radioDescriptor).first?.batteryLevel
			return LiveActivityRadioReading(
				nodesOnline: stats?.numOnlineNodes,
				nodesTotal: stats?.numTotalNodes,
				statsAt: stats?.time,
				battery: battery
			)
		} catch {
			Logger.data.error("🛰️ Live Activity radio fetch failed: \(error.localizedDescription, privacy: .public)")
			return nil
		}
	}
}
#endif
