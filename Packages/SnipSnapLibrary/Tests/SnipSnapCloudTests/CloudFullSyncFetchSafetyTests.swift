import Foundation
import SnipSnapCore
import SnipSnapPersistence
import SnipSnapTestSupport
import XCTest
@testable import SnipSnapCloud

extension CloudFullSyncPersistenceTests {
  func testUnreadableFetchedRecordsBlockMatchingSavesAndDeletesAcrossRestart() async throws {
    try await checkFailedFetchSafety(.invalidRecord)
  }

  func testRetryableFetchedRecordsKeepTheirBlocksUntilThoseRecordsRefetch() async throws {
    try await checkFailedFetchSafety(.networkUnavailable)
  }

  func testSuccessfulRefetchCommitsRecoveryResolutionBeforePostSaveFailure() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("FetchRecoveryCrash-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("store")
    let namespace = makeNamespace()
    let zone = try XCTUnwrap(namespace.zones.first)
    let snip = Snip(content: "read after failure", origin: .quickEntry)
    let id = CloudRecordID.snip(snip.id, in: zone)
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone)
    let failure = CloudFetchedBatch(id: UUID(), items: [.failed(id, .invalidRecord)], engineState: nil)
    try await store.stage(.fetched(failure))
    try await store.applyStaged(failure.id)
    let drafts = [try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: zone),
      try CloudFullRecordCodec.snipDraft(snip, in: zone)]
    let fetched = CloudFetchedBatch(id: UUID(), items: try drafts.map {
      .record(try CloudKitRecordMapper.snapshot(CloudKitRecordMapper.record(for: $0)))
    }, engineState: nil)
    let crash = OneShotFullApplyCrash()
    let failingStore = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone,
      afterCommitHook: { try await crash.hit() })
    try await failingStore.stage(.fetched(fetched))
    await XCTAssertThrowsErrorAsync { try await failingStore.applyStaged(fetched.id) }

    let reopened = try SwiftDataSnipLibrary(storeURL: url)
    let local = await reopened.snapshot(sortedBy: .manual)
    let recovery = try await reopened.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    XCTAssertEqual(local.snips.map(\.content), [snip.content])
    XCTAssertTrue(try CloudFullSyncPersistence.failedFetchRecordIDs(recovery).isEmpty)
  }

  func testAGoodRefetchClearsAFailedFetchWhoseStoredIDIsDamaged() async throws {
    try await checkGoodRefetch(removals: 1) { url in
      try StoreDump.execute(url, ["UPDATE ZSTOREDCLOUDRECOVERYEVENT SET ZID = 'damaged'"])
    }
  }

  func testAGoodRefetchClearsBothIdenticalCopiesOfAFailedFetch() async throws {
    try await checkGoodRefetch(removals: 2) { url in
      let indexes = try StoreDump.strings(url, """
        SELECT name FROM sqlite_master
        WHERE type = 'index' AND tbl_name = 'ZSTOREDCLOUDRECOVERYEVENT' AND sql IS NOT NULL
        """)
      XCTAssertFalse(indexes.isEmpty)
      try StoreDump.execute(url, indexes.map { "DROP INDEX \"\($0)\"" } + [
        "CREATE TEMP TABLE copies AS SELECT * FROM ZSTOREDCLOUDRECOVERYEVENT",
        "UPDATE copies SET Z_PK = Z_PK + 1000",
        "INSERT INTO ZSTOREDCLOUDRECOVERYEVENT SELECT * FROM copies",
      ])
    }
  }

  func testARefetchOfPartOfAFailedFetchStoredTwiceKeepsOneReplacement() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("FetchRecoveryCopies-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("store")
    let single = makeNamespace()
    let zone = try XCTUnwrap(single.zones.first)
    // Enough zones that two encodings of the same event almost never list them in the same order.
    let namespace = CloudSyncNamespace(
      cloudScope: single.cloudScope, accountLineage: single.accountLineage, generation: single.generation,
      zones: single.zones.union((0..<12).map { CloudZoneID(name: "zone \($0)", ownerName: "owner") }))
    let snips = ["first", "second"].map { Snip(content: $0, origin: .quickEntry) }
    let ids = snips.map { CloudRecordID.snip($0.id, in: zone) }
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone)
    let failure = CloudFetchedBatch(id: UUID(), items: ids.map { .failed($0, .invalidRecord) },
      engineState: CloudEngineStateEnvelope(namespace: namespace, serialization: Data("before".utf8)))
    try await store.stage(.fetched(failure))
    try await store.applyStaged(failure.id)
    try StoreSQL.duplicateFirstRow(of: "ZSTOREDCLOUDRECOVERYEVENT", on: url)

    let inbox = try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: zone)
    for (index, snip) in snips.enumerated() {
      let drafts = [inbox, try CloudFullRecordCodec.snipDraft(snip, in: zone)]
      let refetch = CloudFetchedBatch(id: UUID(), items: try drafts.map {
        .record(try CloudKitRecordMapper.snapshot(CloudKitRecordMapper.record(for: $0)))
      }, engineState: nil)
      try await store.stage(.fetched(refetch))
      let changes = try await store.stagedBatches().flatMap(\.recoveryChanges)
      // Saving the first replacement twice leaves one row.
      XCTAssertEqual(changes.count, 2 - index)
      XCTAssertEqual(changes.first, changes.last)
      XCTAssertEqual(changes.first?.replacement == nil, index == 1)
      try await store.applyStaged(refetch.id)
      let left = try await library.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
      XCTAssertEqual(try CloudFullSyncPersistence.failedFetchRecordIDs(left), Set(ids.dropFirst(index + 1)))
    }
    let local = await library.snapshot(sortedBy: .manual)
    XCTAssertEqual(Set(local.snips.map(\.content)), ["first", "second"])
  }

  /// Fails one fetch, damages its stored event, then fetches that snip and an unrelated one.
  private func checkGoodRefetch(removals: Int, damage: (URL) throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("FetchRecoveryDamage-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("store")
    let namespace = makeNamespace()
    let zone = try XCTUnwrap(namespace.zones.first)
    let failed = Snip(content: "read after failure", origin: .quickEntry)
    let unrelated = Snip(content: "arrived with it", origin: .quickEntry)
    let failedID = CloudRecordID.snip(failed.id, in: zone)
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone)
    let failure = CloudFetchedBatch(id: UUID(), items: [.failed(failedID, .invalidRecord)], engineState: nil)
    try await store.stage(.fetched(failure))
    try await store.applyStaged(failure.id)
    let blocked = try await library.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    XCTAssertEqual(try CloudFullSyncPersistence.failedFetchRecordIDs(blocked), [failedID])
    try damage(url)

    let checkpoint = CloudEngineStateEnvelope(namespace: namespace, serialization: Data("after".utf8))
    let drafts = [try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: zone),
      try CloudFullRecordCodec.snipDraft(failed, in: zone), try CloudFullRecordCodec.snipDraft(unrelated, in: zone)]
    let refetch = CloudFetchedBatch(id: UUID(), items: try drafts.map {
      .record(try CloudKitRecordMapper.snapshot(CloudKitRecordMapper.record(for: $0)))
    }, engineState: checkpoint)
    try await store.stage(.fetched(refetch))
    let planned = try await store.stagedBatches()
    XCTAssertEqual(planned.map(\.recoveryChanges.count), [removals])
    XCTAssertTrue(planned.allSatisfy { $0.recoveryChanges.allSatisfy { $0.replacement == nil } })
    try await store.applyStaged(refetch.id)

    let reopened = try SwiftDataSnipLibrary(storeURL: url)
    let reopenedStore = CloudFullSyncPersistence(library: reopened, namespace: namespace, dataZone: zone)
    let local = await reopened.snapshot(sortedBy: .manual)
    let recovery = try await reopened.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    let staged = try await reopened.stagedCloudFullBatches(namespaceKey: namespace.namespaceKey)
    let savedCheckpoint = try await reopenedStore.loadEngineState()
    XCTAssertEqual(Set(local.snips.map(\.content)), [failed.content, unrelated.content])
    XCTAssertEqual(recovery, [])
    XCTAssertEqual(staged, [])
    XCTAssertEqual(savedCheckpoint, checkpoint)
  }

  private func checkFailedFetchSafety(_ failure: CloudOperationFailure) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("FetchSafety-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("store")
    let namespace = makeNamespace()
    let zone = try XCTUnwrap(namespace.zones.first)
    let server = FakeCloudServer()
    let saved = Snip(content: "base save", origin: .quickEntry)
    let deleted = Snip(content: "base delete", origin: .quickEntry)
    let unrelated = Snip(content: "base unrelated", origin: .quickEntry)
    let saveID = CloudRecordID.snip(saved.id, in: zone)
    let deleteID = CloudRecordID.snip(deleted.id, in: zone)
    let unrelatedID = CloudRecordID.snip(unrelated.id, in: zone)
    let writer = FakeCloudRecordTransport(server: server, namespace: namespace)
    try await writer.start(state: nil)
    let savedDraft = try CloudFullRecordCodec.snipDraft(saved, in: zone)
    var fields = savedDraft.encryptedFields
    fields["futureField"] = .string("keep me")
    let seed = try await writer.send(CloudOutboundBatch(operations: [
      .save(try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: zone)),
      .save(CloudRecordDraft(id: savedDraft.id, recordType: savedDraft.recordType,
        schemaVersion: savedDraft.schemaVersion, routingFields: savedDraft.routingFields, encryptedFields: fields)),
      .save(try CloudFullRecordCodec.snipDraft(deleted, in: zone)),
      .save(try CloudFullRecordCodec.snipDraft(unrelated, in: zone)),
    ]))
    try await writer.confirmApplied(seed.id)
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone)
    let transport = FakeCloudRecordTransport(server: server, namespace: namespace)
    let coordinator = CloudFullSyncCoordinator(store: store, transport: transport)
    try await coordinator.fetchRemote()
    let local = await library.snapshot(sortedBy: .manual)
    for snip in local.snips where snip.id != deleted.id {
      _ = try await library.perform(.update(id: snip.id, content: "edited \(snip.content)",
        attachmentURLs: nil, expectedUpdatedAt: snip.updatedAt,
        now: snip.updatedAt.addingTimeInterval(10)), sortedBy: .manual)
    }
    _ = try await library.perform(.delete(ids: [deleted.id]), sortedBy: .manual)
    await transport.failNextFetchedItem(saveID, failure: failure)
    await transport.failNextFetchedItem(deleteID, failure: failure)
    try await coordinator.fetchThenSend()
    let saveCount = await server.acceptedOperationCount(for: saveID)
    let unrelatedCount = await server.acceptedOperationCount(for: unrelatedID)
    let remoteDeleted = await server.fullSnapshot(for: deleteID)
    XCTAssertEqual(saveCount, 1)
    XCTAssertEqual(unrelatedCount, 2)
    XCTAssertNotNil(remoteDeleted)

    let reopenedLibrary = try SwiftDataSnipLibrary(storeURL: url)
    let reopenedStore = CloudFullSyncPersistence(library: reopenedLibrary, namespace: namespace, dataZone: zone)
    let reopenedTransport = FakeCloudRecordTransport(server: server, namespace: namespace)
    let reopened = CloudFullSyncCoordinator(store: reopenedStore, transport: reopenedTransport)
    // A successful incremental fetch with no matching records cannot clear their evidence.
    try await reopened.fetchThenSend()
    let blocked = try await reopenedStore.pendingChanges()
    XCTAssertFalse(blocked.operations.contains { $0.id == saveID || $0.id == deleteID })
    let durable = try await reopenedLibrary.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    XCTAssertEqual(try CloudFullSyncPersistence.failedFetchRecordIDs(durable), [saveID, deleteID])

    // Try Again must refetch unchanged records; one success clears only its own block.
    try await reopened.prepareManualRetry()
    await reopenedTransport.failNextFetchedItem(deleteID, failure: failure)
    try await reopened.fetchThenSend()
    let partiallyRecovered = try await reopenedLibrary.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    XCTAssertEqual(try CloudFullSyncPersistence.failedFetchRecordIDs(partiallyRecovered), [deleteID])
    let updated = await server.fullSnapshot(for: saveID)
    XCTAssertEqual(updated?.encryptedFields["futureField"], .string("keep me"))
    let updatedSaveCount = await server.acceptedOperationCount(for: saveID)
    XCTAssertEqual(updatedSaveCount, 2)
    let stillPresent = await server.fullSnapshot(for: deleteID)
    XCTAssertNotNil(stillPresent)

    try await reopened.prepareManualRetry()
    try await reopened.fetchThenSend()
    let removed = await server.fullSnapshot(for: deleteID)
    XCTAssertNil(removed)
    let recovered = try await reopenedLibrary.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    XCTAssertTrue(try CloudFullSyncPersistence.failedFetchRecordIDs(recovered).isEmpty)
  }

  func testDirectReturnedFetchCommitsAfterAnEarlierQueuedCheckpoint() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("DirectFetch-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let namespace = makeNamespace()
    let zone = try XCTUnwrap(namespace.zones.first)
    let snip = Snip(content: "returned directly", origin: .quickEntry)
    let drafts = [try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: zone),
      try CloudFullRecordCodec.snipDraft(snip, in: zone)]
    let finalState = CloudEngineStateEnvelope(namespace: namespace, serialization: Data("final".utf8),
      requiresInitialFetch: false)
    let fetched = CloudFetchedBatch(id: UUID(), items: try drafts.map {
      .record(try CloudKitRecordMapper.snapshot(CloudKitRecordMapper.record(for: $0)))
    }, engineState: finalState)
    let checkpoint = CloudEngineStateEnvelope(namespace: namespace, serialization: Data("earlier".utf8))
    let transport = DirectCheckpointFetchTransport(batch: fetched, checkpoint: checkpoint)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone)
    let coordinator = CloudFullSyncCoordinator(store: store, transport: transport)

    try await coordinator.fetchRemote()

    let local = await library.snapshot(sortedBy: .manual)
    XCTAssertEqual(local.snips.map(\.content), [snip.content])
    let storedState = try await store.loadEngineState()
    XCTAssertEqual(storedState, finalState)
    let confirmations = await transport.confirmed()
    XCTAssertEqual(confirmations.last, fetched.id)
    XCTAssertEqual(confirmations.count, 2)
  }
}

private actor DirectCheckpointFetchTransport: CloudRecordTransport {
  let batch: CloudFetchedBatch
  let checkpoint: CloudEngineStateEnvelope
  let mailbox = CloudRecordTransportMailbox()
  var confirmations: [UUID] = []
  init(batch: CloudFetchedBatch, checkpoint: CloudEngineStateEnvelope) {
    self.batch = batch
    self.checkpoint = checkpoint
  }
  func start(state: CloudEngineStateEnvelope?) {}
  func fetch(scope: CloudFetchScope) -> CloudFetchedBatch {
    mailbox.append(.checkpoint(UUID(), checkpoint))
    return batch
  }
  func pendingEvent() -> CloudRecordTransportEvent? { mailbox.first }
  func confirmApplied(_ id: UUID) throws {
    _ = try mailbox.confirm(id)
    confirmations.append(id)
  }
  func confirmed() -> [UUID] { confirmations }
  func send(_ batch: CloudOutboundBatch) throws -> CloudSentBatch { throw CloudTransportError.invalidRecord }
  func fetchRecord(_ id: CloudRecordID, fields: Set<String>) -> CloudRecordSnapshot? { nil }
  func fetchAsset(_ id: CloudRecordID, field: String, destination: CloudAssetDestination) -> CloudAssetReceipt? { nil }
}
