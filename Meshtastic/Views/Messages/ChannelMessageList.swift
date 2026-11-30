//
//  ChannelMessageList.swift
//  Meshtastic
//
//  Created by Garth Vander Houwen on 12/24/21.
//

@preconcurrency import SwiftData
import MeshtasticProtobufs
import OSLog
import SwiftUI



struct ChannelMessageList: View {
	@EnvironmentObject var appState: AppState
	/// This window's router (feature 022, T308).
	@EnvironmentObject private var router: Router
	@Environment(\.scenePhase) var scenePhase
	@Environment(\.modelContext) private var context
	@EnvironmentObject var accessoryManager: AccessoryManager
	/// The radio this window works with (feature 022, D-19).
	@Environment(\.windowRadio) private var windowRadio
	@FocusState var messageFieldFocused: Bool
	@Bindable var myInfo: MyInfoEntity
	@Bindable var channel: ChannelEntity
	@State private var replyMessageId: Int64 = 0
	/// The window's radio, also while it's off (`radioNodeNum`); -1 for none. Redraws with the
	/// manager.
	private var preferredPeripheralNum: Int {
		if let radioNum = accessoryManager.nodeNum(for: windowRadio) { return Int(radioNum) }
		return accessoryManager.radioNodeNum(for: windowRadio) > 0 ? Int(accessoryManager.radioNodeNum(for: windowRadio)) : -1
	}
	@State private var messageToHighlight: Int64 = 0
	@State private var messageLimit: Int = 100
	@State private var messages: [MessageEntity] = []
	@State private var bottomScrollRequest = 0
	@State private var scrollTracker = MessageScrollTracker()
	@State private var searchQuery = ""
	@State private var searchMatches: [MessageSearchMatch] = []
	@State private var currentMatchIndex = -1
	@State private var searchActor: MessageSearchActor?
	@State private var previousByID: [String: MessageEntity] = [:]
	@State private var repliesByID: [Int64: MessageEntity] = [:]
	@State private var tapbacksByReplyID: [Int64: [MessageEntity]] = [:]
	@State private var hasEarlierMessages = false
	@State private var tapbackTargetMessage: MessageEntity?
	@State private var tapbackText = ""
	@FocusState var tapbackFocused: Bool
	/// Feature 022 (T083/T084): every radio the user has (`UserRadios`), and the connected ones
	/// that have this channel (each with its own slot for it).
	@State private var ownRadioNums: Set<Int64> = []
	@State private var channelSlots: [ChannelSlot] = []
	/// Reloads when the shown radio changes (D-21).
	@ObservedObject private var shownRadio = ShownRadio.shared
	/// The radio picked in the "Via" control; nil is this channel list's radio.
	@State private var chosenRadio: Int64?

	/// A conversation whose channel has left the radio. It reads like any other but can't be
	/// sent to.
	private var isArchived: Bool { MessageDestination.channel(channel).isArchived }

	init(myInfo: MyInfoEntity, channel: ChannelEntity) {
		self.myInfo = myInfo
		self.channel = channel
	}

	func markMessagesAsRead() {
		do {
			let unreadMessages = try context.fetch(FetchDescriptor<MessageEntity>(predicate: query.messages(unreadOnly: true)))
			let notificationManager = LocalNotificationManager()
			var readMessageIDs = [Int64]()
			for unreadMessage in unreadMessages {
				unreadMessage.read = true
				readMessageIDs.append(unreadMessage.messageId)
			}
			for unreadTapback in tapbacksByReplyID.values.flatMap({ $0 }) where !unreadTapback.read {
				unreadTapback.read = true
				readMessageIDs.append(unreadTapback.messageId)
			}
			notificationManager.cancelNotificationsForMessageIds(readMessageIDs)
			if context.hasChanges {
				try context.save()
			}
			Logger.data.info("📖 [App] All unread messages marked as read.")
			appState.unreadChannelMessages = myInfo.unreadMessages
			// Refresh other unread surfaces (CarPlay templates) too. Only when something was
			// actually marked read: this view reloads on that notification, and an unconditional
			// post would have it marking read and reloading in a loop.
			if !readMessageIDs.isEmpty {
				NotificationCenter.default.post(name: .meshMessagesDidChange, object: nil)
			}
		} catch {
			Logger.data.error("Failed to read messages: \(error.localizedDescription, privacy: .public)")
		}
	}

	@MainActor
	private func loadMessages(markReadAfterLoad: Bool = false) {
		do {
			refreshChannelRadios()
			let previousLastID = messages.last?.messageId
			// Read before the fetch. New rows move the marker, so a later read would
			// describe the layout this reload is about to change.
			let followNewMessage = scrollTracker.isNearBottom
			let fetchedMessages = try fetchMessages(limit: messageLimit + 1)
			hasEarlierMessages = fetchedMessages.count > messageLimit

			// The ForEach below keys on `listID` (sender and packet id). A sent message and its
			// mesh echo can briefly be two rows, racing across contexts before the unique
			// constraint merges them, and duplicate ForEach ids corrupt the List's diff and crash.
			// Keep the first occurrence.
			let visibleMessages = MessageEntity.deduplicatedByListID(
				Array(fetchedMessages.prefix(messageLimit).reversed())
			)
			let previousMessage = hasEarlierMessages ? fetchedMessages[messageLimit] : nil

			messages = visibleMessages
			if MessageScrollTracker.shouldFollowReload(
				nearBottomBeforeFetch: followNewMessage,
				previousLastID: previousLastID,
				newLastID: visibleMessages.last?.messageId
			) {
				bottomScrollRequest &+= 1
			}
			previousByID = buildPreviousByID(for: visibleMessages, previousMessage: previousMessage)
			repliesByID = try fetchReplies(for: visibleMessages)
			replaceTapbacks(try fetchTapbacks(for: visibleMessages))

			if markReadAfterLoad {
				markMessagesAsRead()
			}
		} catch {
			Logger.data.error("Failed to fetch channel messages: \(error.localizedDescription, privacy: .public)")
		}
	}

	private func fetchMessages(limit: Int) throws -> [MessageEntity] {
		try ChannelMessageQuery.fetch(query.messages(), limit: limit, in: context)
	}






	private func buildPreviousByID(for visibleMessages: [MessageEntity], previousMessage: MessageEntity?) -> [String: MessageEntity] {
		var result: [String: MessageEntity] = [:]
		var previous = previousMessage
		for message in visibleMessages {
			if let previous {
				result[message.listID] = previous
			}
			previous = message
		}
		return result
	}

	private func fetchReplies(for visibleMessages: [MessageEntity]) throws -> [Int64: MessageEntity] {
		// A reply names its target by packet id alone (the protocol carries no sender), so with two
		// messages sharing an id it attaches to the first, as on `main`.
		var result = Dictionary(visibleMessages.map { ($0.messageId, $0) }, uniquingKeysWith: { first, _ in first })
		let missingReplyIDs = Array(Set(visibleMessages.map(\.replyID).filter { $0 > 0 && result[$0] == nil }))
		guard !missingReplyIDs.isEmpty else {
			return result
		}

		let descriptor = FetchDescriptor<MessageEntity>(
			predicate: #Predicate<MessageEntity> { message in
				missingReplyIDs.contains(message.messageId)
			}
		)
		for reply in try context.fetch(descriptor) {
			result[reply.messageId] = reply
		}
		return result
	}

	private func fetchTapbacks(for visibleMessages: [MessageEntity]) throws -> [MessageEntity] {
		let visibleMessageIDs = visibleMessages.map(\.messageId)
		guard !visibleMessageIDs.isEmpty else {
			return []
		}

		let descriptor = FetchDescriptor<MessageEntity>(
			predicate: query.tapbacks(to: visibleMessageIDs),
			sortBy: [SortDescriptor(\MessageEntity.messageTimestamp, order: .forward)]
		)
		return try context.fetch(descriptor)
	}



	private func replaceTapbacks(_ tapbacks: [MessageEntity]) {
		tapbacksByReplyID = Dictionary(grouping: tapbacks, by: \.replyID)
	}

	private func routerIsShowingThisChannel() -> Bool {
		guard router.selectedTab == .messages else { return false }
		return scenePhase == .active
	}

	private func processTapback() {
		guard !tapbackText.isEmpty, let target = tapbackTargetMessage else { return }
		let emojiToSend = tapbackText
		let destination = MessageDestination.channel(channel)

		Task {
			do {
				try await accessoryManager.sendMessage(
					message: emojiToSend,
					toUserNum: destination.userNum,
					channel: sendingSlot?.index ?? destination.channelNum,
					isEmoji: true,
					replyID: target.messageId,
					viaRadio: sendingRadio
				)
				await MainActor.run { loadMessages(markReadAfterLoad: routerIsShowingThisChannel()) }
			} catch {
				Logger.services.warning("Failed to send tapback.")
			}
		}

		tapbackText = ""
		tapbackFocused = false
		tapbackTargetMessage = nil
	}

	var body: some View {
		VStack(spacing: 0) {
		if !searchQuery.isEmpty { searchBar }
		ScrollViewReader { scrollView in
			ScrollView {
				LazyVStack {
						if hasEarlierMessages {
							Button {
								messageLimit += 100
								loadMessages(markReadAfterLoad: routerIsShowingThisChannel())
							} label: {
							Label("Load Earlier Messages", systemImage: "arrow.up.circle")
								.font(.caption)
								.foregroundColor(.accentColor)
						}
						.buttonStyle(.borderless)
						.padding(.vertical, 8)
					}
					ForEach(messages, id: \.listID) { message in
						  ChannelMessageRow(
							  message: message,
							  replyMessage: repliesByID[message.replyID],
							  tapbacks: tapbacksByReplyID[message.messageId] ?? [],
							  previousMessage: previousByID[message.listID],
							  preferredPeripheralNum: preferredPeripheralNum,
							  channel: channel,
							  replyMessageId: $replyMessageId,
							  messageFieldFocused: $messageFieldFocused,
							  messageToHighlight: $messageToHighlight,
							  scrollView: scrollView,
							  onTapback: { message in
								  tapbackFocused = false
								  tapbackTargetMessage = message
								  DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
									  tapbackFocused = true
									  #if targetEnvironment(macCatalyst)
									  DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
										  if let nsApp = NSClassFromString("NSApplication")?.value(forKeyPath: "sharedApplication") as? NSObject {
											  let selector = NSSelectorFromString("orderFrontCharacterPalette:")
											  if nsApp.responds(to: selector) {
												  nsApp.perform(selector, with: nil)
											  }
										  }
									  }
									  #endif
								  }
							  },
							  onMessageRetried: {
								  loadMessages(markReadAfterLoad: routerIsShowingThisChannel())
							  },
							  ownRadioNums: ownRadioNums
						  )

					}
					Color.clear
						.frame(height: 1)
						.trackMessageBottomPosition(scrollTracker)
						.id("bottomAnchor")
				}
			}
			.trackMessageScrollViewport(scrollTracker)
			.messageBottomScrollPosition(request: bottomScrollRequest, tracker: scrollTracker)
			.defaultScrollAnchor(.bottom)
			.defaultScrollAnchorBottomSizeChanges()
			.dismissesKeyboardOnScroll()
			.onAppear {
				DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
					if #available(iOS 18.0, macOS 15.0, *) {
						bottomScrollRequest &+= 1
					} else {
						scrollView.scrollTo("bottomAnchor", anchor: .bottom)
					}
				}
			}
				.task(id: "\(routerIsShowingThisChannel())-\(channel.index)") {
					let isVisible = routerIsShowingThisChannel()
					loadMessages(markReadAfterLoad: isVisible)
					guard isVisible else { return }
					// Reloads are driven by .meshMessagesDidChange below. This is only a safety
					// net for a change that somehow saved without one.
					while !Task.isCancelled {
						try? await Task.sleep(for: .seconds(30))
						guard !Task.isCancelled else { return }
						loadMessages(markReadAfterLoad: routerIsShowingThisChannel())
					}
			}
			.onChange(of: bottomScrollRequest) {
				// On iOS 17, follow the real message row only when loadMessages saw
				// the reader near the bottom, or after the reader sends a message.
				if #unavailable(iOS 18.0, macOS 15.0), let lastID = messages.last?.listID {
					scrollView.scrollTo(lastID, anchor: .bottom)
				}
			}
			// Message writes happen on the packet actor's own context, which SwiftData does not
			// propagate here, so the list reloads on the notification that actor posts after a
			// save. Debounced because a burst of packets saves several times.
			.onReceive(
				NotificationCenter.default.publisher(for: .meshMessagesDidChange)
					.debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
			) { _ in
				loadMessages(markReadAfterLoad: routerIsShowingThisChannel())
			}
			.onChange(of: messageToHighlight) { scrollToHighlighted(scrollView) }
			.onChange(of: messageFieldFocused) {
				if messageFieldFocused {
					DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
						if #available(iOS 18.0, macOS 15.0, *) {
							bottomScrollRequest &+= 1
						} else {
							scrollView.scrollTo("bottomAnchor", anchor: .bottom)
						}
					}
				}
			}
			.onChange(of: tapbackFocused) {
				if tapbackFocused, let target = tapbackTargetMessage {
					DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
						withAnimation {
							scrollView.scrollTo(target.listID, anchor: .center)
						}
					}
				}
			}
			.background {
				TextField("", text: $tapbackText)
					.keyboardType(.emoji)
					.focused($tapbackFocused)
					.frame(width: 1, height: 1)
					.opacity(0.01)
					.allowsHitTesting(false)
					.onChange(of: tapbackText) {
						processTapback()
					}
			}
			if isArchived {
				// Body text rather than a disabled composer, which would read as "not connected
				// yet" and be skipped by VoiceOver. With several radios, it's on none of them (T461).
				(ownRadioNums.count > 1
					? Text("This channel is on none of your radios. Its messages are kept here, but you can't send to it. Add the channel to one of your radios to pick up the conversation.")
					: Text("This channel is no longer on your radio. Its messages are kept here, but you can't send to it. Add the channel again to pick up the conversation."))
					.font(.footnote)
					.foregroundColor(.onSurfaceVariant)
					.frame(maxWidth: .infinity, alignment: .leading)
					.padding()
					.background(Color(UIColor.secondarySystemBackground))
			} else {
				// On the Mac each radio has its own window to send from (W-14).
				if channelSlots.count > 1, !RadioWindows.areEnabled {
					radioPicker
				}
				TextMessageField(
					destination: .channel(channel),
					replyMessageId: $replyMessageId,
					isFocused: $messageFieldFocused,
					onMessageSent: {
						let previousScrollRequest = bottomScrollRequest
						loadMessages(markReadAfterLoad: routerIsShowingThisChannel())
						if MessageScrollTracker.shouldFollowSend(
							scrollRequestChangedDuringLoad: bottomScrollRequest != previousScrollRequest
						) {
							bottomScrollRequest &+= 1
						}
					},
					viaRadio: sendingRadio,
					viaChannel: sendingSlot?.index
				)
				.fixedSize(horizontal: false, vertical: true)
			}
		}
		}
		.onChange(of: accessoryManager.connectedRadioNums) { loadMessages(markReadAfterLoad: routerIsShowingThisChannel()) }
		.onChange(of: shownRadio.radio) { loadMessages(markReadAfterLoad: routerIsShowingThisChannel()) }
		.navigationBarTitleDisplayMode(.inline)
		.searchable(text: $searchQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find in conversation")
		.autocorrectionDisabled()
		.task(id: searchQuery) { await debouncedSearch() }
		.toolbar {
			ToolbarItem(placement: .principal) {
				HStack {
					if isArchived {
						Image(systemName: "archivebox")
							.accessibilityHidden(true)
						VStack(alignment: .leading, spacing: 0) {
							Text(String(channel.name ?? "Unknown")).font(.headline)
							Text("Archived").font(.caption).foregroundColor(.onSurfaceVariant)
						}
						.accessibilityElement(children: .combine)
					} else {
						CircleText(text: String(channel.index), color: .accentFill, circleSize: 44).fixedSize()
						Text(String(channel.name ?? "Unknown")).font(.headline)
					}
				}
			}
			ToolbarItem(placement: .navigationBarTrailing) {
				ZStack {
					ConnectedDevice(
						deviceConnected: accessoryManager.isConnected(windowRadio),
						name: accessoryManager.session(for: windowRadio)?.device.shortName ?? "?",
						mqttProxyConnected: accessoryManager.mqttProxyConnected(for: windowRadio) && (channel.uplinkEnabled || channel.downlinkEnabled),
						mqttUplinkEnabled: channel.uplinkEnabled,
						mqttDownlinkEnabled: channel.downlinkEnabled,
						mqttTopic: {
								let name = channel.name ?? ""
								if name.isEmpty {
									return accessoryManager.mqttTopics(for: windowRadio).first ?? ""
								}
								return accessoryManager.mqttTopics(for: windowRadio).first(where: { $0.contains("/2/e/\(name)/") }) ?? accessoryManager.mqttTopics(for: windowRadio).first ?? ""
							}()
					)
				}
			}
		}
	}
}

// MARK: - Radios (feature 022, T083/T084)
// With more than one radio, a channel is one conversation across radios (grouped by `channelKey`),
// and a message can go out through any connected radio that has the channel, in its own slot.
private extension ChannelMessageList {
	/// The slot's channel key as saved. `channel` is the main context's object, which can still
	/// hold the key from before a preset change the packet actor saved (or be a row a channel
	/// refresh replaced), and that showed the old channel's messages after the change. With one
	/// radio the query doesn't use the key, so the store isn't read (review V24-3).
	var savedChannelKey: String? {
		// An archived conversation is on no radio's channel list.
		guard ownRadioNums.count > 1, channel.index >= 0 else { return channel.channelKey }
		return MultiRadioBackfill.storedChannelKeys(for: myInfo.myNodeNum, container: context.container)[channel.index] ?? channel.channelKey
	}

	var query: ChannelMessageQuery {
		ChannelMessageQuery(
			channelIndex: channel.index, channelKey: savedChannelKey, radioNum: myInfo.myNodeNum,
			multiRadio: ownRadioNums.count > 1
		)
	}

	/// The radio the next message goes out through: the picked slot's, else the window's radio
	/// (D-19), which for the one window on one radio is the radio as before. A window whose radio
	/// is off sends through it and fails, never through another radio (review V10 R10-3).
	var sendingRadio: Int64? {
		sendingSlot?.radio ?? accessoryManager.sendingRadio(for: windowRadio)
	}

	/// The slot the next message uses; nil (one radio with the channel, or the window's radio off)
	/// is the window's radio.
	var sendingSlot: ChannelSlot? {
		guard channelSlots.count > 1 else { return nil }
		let windowNum = accessoryManager.nodeNum(for: windowRadio)
		return channelSlots.first { $0.radio == chosenRadio }
			?? channelSlots.first { $0.radio == windowNum }
			?? channelSlots.first { $0.radio == myInfo.myNodeNum }
	}

	func refreshChannelRadios() {
		// The user's radios by the rule the channel list's queries use (`UserRadios`, T462): a
		// stray radio row from an older version doesn't make this a multi-radio conversation.
		let known = (try? UserRadios.nodeNums(in: context)) ?? []
		if known != ownRadioNums {
			ownRadioNums = known
		}
		var slots: [ChannelSlot] = []
		if let key = savedChannelKey {
			slots = ChannelMessageQuery.slots(for: key, among: accessoryManager.connectedRadioNums, in: context)
		}
		if slots != channelSlots {
			channelSlots = slots
		}
	}

	func slotLabel(_ slot: ChannelSlot) -> String {
		let device = accessoryManager.connectedSession(forRadio: slot.radio)?.device
		let name = device?.shortName ?? device?.name ?? slot.radio.toHex()
		return slot.index == channel.index ? name : "\(name) · \(slot.index)"
	}

	@ViewBuilder var radioPicker: some View {
		Picker("Via", selection: Binding(
			get: { sendingSlot?.radio ?? 0 },
			set: { chosenRadio = $0 }
		)) {
			ForEach(channelSlots, id: \.radio) { slot in
				Text(slotLabel(slot)).tag(slot.radio)
			}
		}
		.pickerStyle(.segmented)
		.padding(.horizontal)
		.padding(.vertical, 4)
		.accessibilityLabel("Radio that sends on this channel")
	}
}

// MARK: - Find in conversation
// Kept in an extension so the search/navigation helpers don't inflate the primary
// struct body (SwiftLint type_body_length).
private extension ChannelMessageList {
	@ViewBuilder var searchBar: some View {
		MessageSearchBar(
			matchCount: searchMatches.count,
			currentIndex: currentMatchIndex,
			onPrevious: goToPreviousMatch,
			onNext: goToNextMatch
		)
	}

	/// Centers the currently-highlighted message once the list has had a moment to render
	/// any newly-loaded rows (e.g. after the search window expanded).
	func scrollToHighlighted(_ proxy: ScrollViewProxy) {
		guard messageToHighlight > 0 else { return }
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
			// Rows scroll by `listID`; the highlight names a packet id.
			guard let target = messages.first(where: { $0.messageId == messageToHighlight })?.listID else { return }
			withAnimation { proxy.scrollTo(target, anchor: .center) }
		}
	}

	/// Debounces search so a full-store scan doesn't run on every keystroke. Cancelled and
	/// restarted by `.task(id: searchQuery)` whenever the query changes.
	@MainActor
	func debouncedSearch() async {
		// Clearing the field should empty the results immediately, not after the debounce.
		guard !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
			await runSearch()
			return
		}
		try? await Task.sleep(for: .milliseconds(250))
		guard !Task.isCancelled else { return }
		await runSearch()
	}

	@MainActor
	func runSearch() async {
		let query = searchQuery
		guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
			searchMatches = []
			currentMatchIndex = -1
			messageToHighlight = -1
			return
		}
		let actor = searchActor ?? MessageSearchActor(modelContainer: context.container)
		searchActor = actor
		do {
			// What the conversation shows: with several radios its channel key's messages (T461).
			let matches = try await actor.channelMatches(conversation: self.query.messages(), query: query)
			// A query change or conversation switch can cancel us while the actor fetch runs.
			guard !Task.isCancelled, query == searchQuery else { return }
			searchMatches = matches
			if matches.isEmpty {
				currentMatchIndex = -1
				messageToHighlight = -1
			} else {
				// Focus the most recent match first.
				focusMatch(at: matches.count - 1)
			}
		} catch {
			Logger.data.error("Failed to search channel messages: \(error.localizedDescription, privacy: .public)")
		}
	}

	@MainActor
	func focusMatch(at index: Int) {
		guard searchMatches.indices.contains(index) else { return }
		currentMatchIndex = index
		let match = searchMatches[index]
		ensureLoaded(match: match)
		withAnimation { messageToHighlight = match.messageId }
	}

	/// Expand the (newest-first) window until the match is loaded, so it can be scrolled to.
	@MainActor
	func ensureLoaded(match: MessageSearchMatch) {
		if messages.contains(where: { $0.messageId == match.messageId }) { return }
		do {
			let needed = try MessageSearch.channelNewerCount(in: context, conversation: query.messages(), than: match) + 1
			if needed > messageLimit {
				messageLimit = ((needed / 100) + 1) * 100
			}
			// The match isn't in the current window; reload so it's present to scroll to,
			// whether or not the window needed expanding.
			loadMessages(markReadAfterLoad: false)
		} catch {
			Logger.data.error("Failed to expand channel window for search: \(error.localizedDescription, privacy: .public)")
		}
	}

	func goToNextMatch() {
		guard !searchMatches.isEmpty else { return }
		focusMatch(at: currentMatchIndex + 1 >= searchMatches.count ? 0 : currentMatchIndex + 1)
	}

	func goToPreviousMatch() {
		guard !searchMatches.isEmpty else { return }
		focusMatch(at: currentMatchIndex - 1 < 0 ? searchMatches.count - 1 : currentMatchIndex - 1)
	}
}
