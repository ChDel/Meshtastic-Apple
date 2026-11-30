//
//  BackfillOwnerLaunchTests.swift
//  MeshtasticTests
//
//  Feature 022 (T193, T462): the store's own radio (BackfillOwner) is recorded at launch only
//  while rows from before feature 022 wait for it. UserRadios counts the owner as one of the
//  user's radios, so a preferred radio whose first connect failed after storing its own node info
//  mustn't become it.
//

import Foundation
import SwiftData
import Testing
@testable import Meshtastic

@Suite("Recording the store's own radio at launch")
struct BackfillOwnerLaunchTests {

	private let radioA: Int64 = 0x0A0A_0A0A
	private let radioX: Int64 = 0x0C0C_0C0C
	private let remote: Int64 = 0x1234_5678

	private func makeContainer() throws -> ModelContainer {
		let schema = Schema(versionedSchema: MeshtasticSchema.current)
		let config = ModelConfiguration("BackfillOwnerLaunchTests-\(UUID().uuidString)", schema: schema, isStoredInMemoryOnly: true, allowsSave: true)
		return try ModelContainer(for: schema, configurations: config)
	}

	/// A radio's row and its own node, as its first connect stores them.
	private func insertRadio(_ num: Int64, in context: ModelContext) {
		let myInfo = MyInfoEntity()
		myInfo.myNodeNum = num
		context.insert(myInfo)
		let node = NodeInfoEntity()
		node.num = num
		node.id = num
		context.insert(node)
	}

	private func insertNode(_ num: Int64, in context: ModelContext) {
		let node = NodeInfoEntity()
		node.num = num
		node.id = num
		context.insert(node)
	}

	@Test("A store from main has rows waiting: messages without their radio columns, or remote nodes no radio has observed")
	func rowsWaitInAStoreFromMain() async throws {
		let withMessages = try makeContainer()
		let messagesContext = ModelContext(withMessages)
		insertRadio(radioA, in: messagesContext)
		let message = MessageEntity()
		message.messageId = 1
		messagesContext.insert(message)
		try messagesContext.save()
		#expect(await MeshPackets(modelContainer: withMessages).hasRowsForBackfillOwner())

		let withNodes = try makeContainer()
		let nodesContext = ModelContext(withNodes)
		insertRadio(radioA, in: nodesContext)
		insertNode(remote, in: nodesContext)
		try nodesContext.save()
		#expect(await MeshPackets(modelContainer: withNodes).hasRowsForBackfillOwner())
	}

	@Test("Nothing waits after a first connect that failed with only the radio's own node info, nor in a backfilled store")
	func nothingWaits() async throws {
		let failed = try makeContainer()
		let failedContext = ModelContext(failed)
		insertRadio(radioX, in: failedContext)
		let reading = TelemetryEntity()
		reading.nodeNum = radioX
		reading.receivedBy = ReceivedBy.token(radioX)
		failedContext.insert(reading)
		try failedContext.save()
		#expect(await MeshPackets(modelContainer: failed).hasRowsForBackfillOwner() == false)

		let backfilled = try makeContainer()
		let backfilledContext = ModelContext(backfilled)
		insertRadio(radioA, in: backfilledContext)
		insertNode(remote, in: backfilledContext)
		backfilledContext.insert(NodeObservationEntity(radioNum: radioA, nodeNum: remote))
		let message = MessageEntity()
		message.messageId = 1
		message.fromNum = remote
		message.localNodeNum = radioA
		backfilledContext.insert(message)
		try backfilledContext.save()
		#expect(await MeshPackets(modelContainer: backfilled).hasRowsForBackfillOwner() == false)
	}

	@Test("The preferred radio is recorded only while rows wait for it, and never over a recorded owner")
	func recordsOnlyWhileRowsWait() throws {
		let defaults = try TestDefaults()
		defer { defaults.remove() }

		BackfillOwner.recordAtLaunch(rowsWaiting: false, preferred: radioX, peripheralId: "x", in: defaults.store)
		#expect(!BackfillOwner.isRecorded(in: defaults.store))

		BackfillOwner.recordAtLaunch(rowsWaiting: true, preferred: radioA, peripheralId: "a", in: defaults.store)
		#expect(BackfillOwner.current(in: defaults.store) == BackfillOwner.Radio(nodeNum: radioA, peripheralId: "a"))

		BackfillOwner.recordAtLaunch(rowsWaiting: true, preferred: radioX, peripheralId: "x", in: defaults.store)
		#expect(BackfillOwner.current(in: defaults.store).nodeNum == radioA)
	}
}
