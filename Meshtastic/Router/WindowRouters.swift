//
//  WindowRouters.swift
//  Meshtastic
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation
import OSLog
import SwiftData

/// The open windows and their routers (feature 022, D-19, T308). Each window navigates on its
/// own, so opening a node in one doesn't move another. A deep link, a notification tap or a
/// Control Center control goes to the window whose radio it's about (W-05), of several such
/// windows the one the user was last in, and else to the window the user was last in (T462).
///
/// A node switch pops the detail views in every window before it touches the store, and that pop
/// has to happen in the call, not on a later `onChange`: the views are still mounted, holding
/// model objects the reset is about to destroy (`popAllStacks()`). Windows that show no radio's
/// app, such as the Mesh Map window, register only for that. The Mac's Connect window registers
/// only for connect links (`registerConnectWindow`).
@MainActor
final class WindowRouters {
	struct Entry {
		let window: RadioWindow
		let router: Router
	}

	/// Open windows, in the order they opened.
	private(set) var entries: [Entry] = []
	/// The router of the window the user was last in: the one that last became active, or opened
	/// last. Kept by window rather than by radio, since several iPad windows can show the same
	/// radio (T462).
	private(set) weak var lastActiveRouter: Router?
	/// Every router that has registered, so a window whose view comes back with the same router
	/// after a store reset isn't taken for one that just opened.
	private let seenRouters = NSHashTable<Router>.weakObjects()
	/// Routers of windows that links don't go to (the Mesh Map window), popped with the rest.
	private var popOnly: [UUID: Router] = [:]
	/// Stacks that aren't a router's: the page stack of a panel in the visionOS immersive space,
	/// whose pages hold the same model objects a detail view does.
	private var stacks: [UUID: @MainActor () -> Void] = [:]
	/// A link that came with no window open (a notification tap that launched the app). The next
	/// window to open takes it; a connect link, also the Mac's Connect window.
	private(set) var heldLink: URL?
	/// The Mac's Connect windows' routers, in the order they opened (T462). It shows no radio's
	/// app, so it takes only connect links, and only while no radio's window is open.
	private var connectWindows: [(id: UUID, router: Router)] = []

	nonisolated init() {}

	/// Opens a radio's window (on the Mac, set by its windows): a link about a radio whose window
	/// is hidden or closed reopens it (W-05, review V11 W4).
	var openWindowHandler: ((RadioWindow) -> Void)?
	/// Links waiting for a radio's window to open, by window: by radio, once it's known (W-03).
	private(set) var pendingLinks: [RadioWindow: URL] = [:]

	/// Radio `oldNum` reports `newNum` now (a firmware update, 2.8): links waiting for its window
	/// wait for it by the new number.
	func radioRenumbered(from oldNum: Int64, to newNum: Int64) {
		for (window, url) in pendingLinks where window.nodeNum == oldNum {
			pendingLinks[window] = nil
			pendingLinks[RadioWindow(deviceId: window.deviceId, nodeNum: newNum)] = url
		}
	}

	/// A window opening is the one the user is in, until another becomes active.
	func register(_ window: RadioWindow, router: Router) {
		entries.removeAll { $0.router === router }
		entries.append(Entry(window: window, router: router))
		if !seenRouters.contains(router) {
			seenRouters.add(router)
			lastActiveRouter = router
		}
		if window.deviceId != nil, let url = pendingLinks.removeValue(forKey: window) {
			router.route(url: url)
		} else if let url = heldLink {
			heldLink = nil
			router.route(url: url)
		}
	}

	func unregister(router: Router) {
		entries.removeAll { $0.router === router }
	}

	/// The Connect window on the Mac (T462): a connect link with no radio's window open is asked
	/// about there, as the one window asks on `main`, rather than in the next radio window to open.
	/// It takes a held connect link. Returns the token `unregisterConnectWindow(_:)` takes: a store
	/// reset brings up its new view before the old one goes.
	@discardableResult
	func registerConnectWindow(_ router: Router) -> UUID {
		let id = UUID()
		connectWindows.append((id: id, router: router))
		if let url = heldLink, ConnectLink.canHandle(url) {
			heldLink = nil
			router.route(url: url)
		}
		return id
	}

	func unregisterConnectWindow(_ id: UUID) {
		connectWindows.removeAll { $0.id == id }
	}

	/// A window that links don't go to, popped with the rest on a store reset.
	@discardableResult
	func registerPopOnly(_ router: Router) -> UUID {
		let id = UUID()
		popOnly[id] = router
		return id
	}

	func unregisterPopOnly(_ id: UUID) {
		popOnly.removeValue(forKey: id)
		stacks.removeValue(forKey: id)
	}

	/// A stack to pop with the windows' stacks; removed with `unregisterPopOnly(_:)`.
	@discardableResult
	func register(stack popAll: @escaping @MainActor () -> Void) -> UUID {
		let id = UUID()
		stacks[id] = popAll
		return id
	}

	/// The window with `router` became active.
	func activated(_ router: Router) {
		lastActiveRouter = router
	}

	/// Where the last active window is among `entries`; nil when it's closed.
	private var lastActiveIndex: Int? {
		guard let lastActiveRouter else { return nil }
		return entries.firstIndex { $0.router === lastActiveRouter }
	}

	/// Every open window's router, for what applies to all of them.
	var allRouters: [Router] {
		entries.map(\.router) + popOnly.values
	}

	/// Drops every detail stack in every window and leaves each window on its tab, so a store
	/// reset can unmount doomed model objects without moving every window to the same tab.
	func popAllStacks() {
		for router in allRouters {
			router.popAllStacks()
		}
		for popAll in Array(stacks.values) {
			popAll()
		}
	}

	/// The window whose radio a link is about (W-05), as its index in `windows`, or nil when none
	/// is open:
	/// - a direct message: the window of the radio that received it (`radio`);
	/// - a channel message: the first window, in the order they opened, whose radio has the
	///   channel (`channelRadios`, which includes `radio`).
	/// Of several windows on that radio (iPad), the one the user was last in (`lastActive`, T462).
	/// `windows` holds each open window's radio, by node number, in the order they opened.
	static func matching(
		windows: [Int64?],
		radio: Int64?,
		channelRadios: Set<Int64>?,
		lastActive: Int?
	) -> Int? {
		let first: Int?
		if let channelRadios {
			first = windows.firstIndex { $0.map(channelRadios.contains) ?? false }
		} else if let radio {
			first = windows.firstIndex { $0 == radio }
		} else {
			first = nil
		}
		guard let first else { return nil }
		if let lastActive, windows.indices.contains(lastActive), windows[lastActive] == windows[first] {
			return lastActive
		}
		return first
	}

	/// Where a link goes with no window of its radio open: the window the user was last in, then
	/// the first.
	static func fallback(windowCount: Int, lastActive: Int?) -> Int? {
		if let lastActive, (0..<windowCount).contains(lastActive) {
			return lastActive
		}
		return windowCount > 0 ? 0 : nil
	}

	/// `matching`, else `fallback`.
	static func choose(
		windows: [Int64?],
		radio: Int64?,
		channelRadios: Set<Int64>?,
		lastActive: Int?
	) -> Int? {
		matching(windows: windows, radio: radio, channelRadios: channelRadios, lastActive: lastActive)
			?? fallback(windowCount: windows.count, lastActive: lastActive)
	}

	/// Routes a `meshtastic://` link on the window it's about. On the Mac, when that radio's
	/// window is hidden or closed, it's opened and the link waits for it (review V11 W4).
	func route(url: URL, manager: AccessoryManager) {
		let (radio, channelRadios) = Self.radios(of: url, manager: manager)
		let windows = entries.map { Self.radioNum(of: $0.window, manager: manager) }
		if let match = Self.matching(windows: windows, radio: radio, channelRadios: channelRadios, lastActive: lastActiveIndex) {
			entries[match].router.route(url: url)
			return
		}
		// A connect link with no radio's window open, on the Mac: the Connect window asks (T462).
		if entries.isEmpty, ConnectLink.canHandle(url), let connectWindow = connectWindows.last {
			connectWindow.router.route(url: url)
			return
		}
		// The radio it came in on, or for a channel another connected radio that has it.
		let target = radio.flatMap { channelRadios?.contains($0) ?? true ? $0 : nil } ?? channelRadios?.sorted().first
		if let openWindowHandler, let target, let deviceId = manager.deviceId(ofRadio: target) {
			let window = RadioWindow(deviceId: deviceId, nodeNum: target)
			pendingLinks[window] = url
			openWindowHandler(window)
			return
		}
		// A link about no radio with no window open, on the Mac: a connected radio's window, since
		// the Connect window shows no router (review V12 Y4).
		if let openWindowHandler, radio == nil, entries.isEmpty, let device = manager.connectedRadios.first {
			let window = RadioWindow(deviceId: device.id, nodeNum: device.num)
			pendingLinks[window] = url
			openWindowHandler(window)
			return
		}
		guard let chosen = Self.fallback(windowCount: entries.count, lastActive: lastActiveIndex) else {
			// No window open yet: the first one to open takes it.
			heldLink = url
			return
		}
		entries[chosen].router.route(url: url)
	}

	/// The router `route(url:manager:)` would use now, without opening anything; nil with no
	/// window open.
	func router(for url: URL, manager: AccessoryManager) -> Router? {
		let (radio, channelRadios) = Self.radios(of: url, manager: manager)
		return chosenRouter(radio: radio, channelRadios: channelRadios, manager: manager)
	}

	/// The one window to tell about something of radio `radio`, as a direct message's link
	/// chooses it: the window of that radio, else the window the user was last in, else the
	/// first; nil with no window open (T462).
	func router(forRadio radio: Int64?, manager: AccessoryManager) -> Router? {
		chosenRouter(radio: radio, channelRadios: nil, manager: manager)
	}

	private func chosenRouter(radio: Int64?, channelRadios: Set<Int64>?, manager: AccessoryManager) -> Router? {
		let windows = entries.map { Self.radioNum(of: $0.window, manager: manager) }
		let chosen = Self.choose(windows: windows, radio: radio, channelRadios: channelRadios, lastActive: lastActiveIndex)
		return chosen.map { entries[$0].router }
	}

	/// A messages link names the radio it came in on (`radio=`); a channel's also counts every
	/// connected radio that has that channel.
	private static func radios(of url: URL, manager: AccessoryManager) -> (Int64?, Set<Int64>?) {
		let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
		let radio = items.first(where: { $0.name == "radio" })?.value.flatMap(Int64.init)
		let channelId = items.first(where: { $0.name == "channelId" })?.value.flatMap(Int32.init)
		guard let channelId, let radio else { return (radio, nil) }
		return (radio, radiosWithChannel(channelId, of: radio, among: manager.connectedRadioNums, context: manager.context))
	}

	/// A window's radio, also while it's off (`radioNodeNum(for:)`), so its links still find it.
	private static func radioNum(of window: RadioWindow, manager: AccessoryManager) -> Int64? {
		if let connected = manager.nodeNum(for: window) { return connected }
		let known = manager.radioNodeNum(for: window)
		return known == 0 ? nil : known
	}

	/// The radios among `radios` that have the channel radio `radio` has in slot `index`,
	/// `radio` itself included.
	private static func radiosWithChannel(_ index: Int32, of radio: Int64, among radios: [Int64], context: ModelContext) -> Set<Int64> {
		// As saved: `context` is the main context, which may predate a preset change.
		let keys = MultiRadioBackfill.computedChannelKeys(for: radio, container: context.container)
		guard let key = keys[index] else { return [radio] }
		return Set(ChannelMessageQuery.slots(for: key, among: radios, in: context).map(\.radio)).union([radio])
	}
}
