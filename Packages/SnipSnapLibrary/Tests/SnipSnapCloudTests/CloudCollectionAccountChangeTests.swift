import Foundation
import SnipSnapCore
@testable import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudCollectionCoordinatorTests {
  func testAutomaticAccountChangeReachesTheResultStream() async {
    let results = AsyncStream.makeStream(of: SnipSnapCloudSyncResult.self)
    let session = SnipSnapCloudSyncSession(
      synchronize: { .noChange },
      scheduleAutomaticSync: { throw ICloudAccountGateError.accountChanged },
      enable: { .enabled },
      activeLibrary: { throw SyncModePersistenceError.missingStore },
      activeRecoveryScope: { throw SyncModePersistenceError.missingStore },
      automaticSyncResults: results.stream,
      automaticErrorHandler: { error in
        results.continuation.yield(automaticSyncResult(for: error))
      }
    )
    var iterator = results.stream.makeAsyncIterator()

    await session.scheduleAutomaticSync()
    let result = await iterator.next()

    XCTAssertEqual(result, .iCloudAccountChanged)
    results.continuation.finish()
  }

  func testModeLifecycleKeepsCloudStoreLocallyBeforeSyncWhenAppleAccountChanges() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudAccountLifecycleGate-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let active = descriptor(
      generation: "91919191-9191-9191-9191-919191919191",
      metadata: "account-gate-metadata",
      payload: "account-gate-payload"
    )
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(active))
    let source = try JSONSnipLibrary(
      fileURL: root.appendingPathComponent("source.json", isDirectory: false)
    )
    let server = FakeCloudServer()
    let control = FakeCloudControlTransport(server: server)
    await control.seedControl(active)
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root,
      sourceLibrary: source,
      syncModeStore: SnipSyncModeStore(persistence),
      cloudScope: "private",
      accountLineage: "account-a",
      accountStateSource: FixedICloudAccountStateSource(
        state: .available(accountLineage: "account-b")
      ),
      ownerName: "owner",
      controlTransport: control,
      makeRecordTransport: { context in
        FakeCloudRecordTransport(server: server, namespace: context.namespace)
      },
      makeDescriptor: { active }
    )

    let result = try await lifecycle.synchronize()
    XCTAssertEqual(result, .iCloudAccountChanged)

    let storage = try await persistence.snapshot()
    XCTAssertEqual(storage.activeStore.kind, .localOnly)
    XCTAssertEqual(storage.attentionReason, .accountChanged)
    XCTAssertEqual(storage.activeStore.quarantinedNamespace?.accountLineage, "account-a")
  }

  func testMailboxAccountChangeStopsTheActiveEngineAndKeepsItsLibrary() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let previous = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(previous))
    let source = try await persistence.activeLibrary()
    _ = try await source.perform(.add(content: "keep from the old account", origin: .quickEntry,
      source: nil, listID: SnipList.inboxID, attachmentURLs: [], requestID: UUID(),
      now: .distantPast), sortedBy: .manual)
    let control = FakeCloudControlTransport(server: FakeCloudServer())
    await control.seedControl(previous)
    let account = MutableCollectionAccountStateSource("account-a")
    let records = LifecycleAutomaticTransportProbe()
    let stopped = expectation(description: "Engine account event stops sync")
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root, sourceLibrary: source, syncModeStore: SnipSyncModeStore(persistence),
      cloudScope: "private", accountLineage: "account-a", accountStateSource: account,
      ownerName: "owner", controlTransport: control, makeRecordTransport: { _ in records },
      makeDescriptor: { previous }, automaticResultHandler: {
        if $0 == .iCloudAccountChanged { stopped.fulfill() }
      }
    )
    _ = try await lifecycle.synchronize()
    await account.setLineage("account-b")
    await control.removeControl()
    let earlierBatch = CloudFetchedBatch(id: UUID(), items: [], engineState: nil)
    await records.enqueueAccountChange(after: .fetched(earlierBatch))
    await fulfillment(of: [stopped], timeout: 5)
    let snapshot = try await source.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(snapshot.snips.map(\.content), ["keep from the old account"])
    let storage = try await persistence.snapshot()
    XCTAssertEqual(storage.activeStore.kind, .localOnly)
    let events = await records.events()
    XCTAssertTrue(events.contains("reset"))
    XCTAssertFalse(events.contains("sent"))
  }

  func testAutomaticSchedulingDoesNoCloudWorkWhileAccountIsTemporarilyUnavailable() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudAutomaticAccountPause-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let active = descriptor(
      generation: "92929292-9292-9292-9292-929292929292",
      metadata: "account-pause-metadata",
      payload: "account-pause-payload"
    )
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(active))
    let source = try JSONSnipLibrary(
      fileURL: root.appendingPathComponent("source.json", isDirectory: false)
    )
    let server = FakeCloudServer()
    let control = FakeCloudControlTransport(server: server)
    let records = FakeCloudRecordTransport(server: server, namespace: namespace(active))
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root,
      sourceLibrary: source,
      syncModeStore: SnipSyncModeStore(persistence),
      cloudScope: "private",
      accountLineage: "account-a",
      accountStateSource: FixedICloudAccountStateSource(state: .temporarilyUnavailable),
      ownerName: "owner",
      controlTransport: control,
      makeRecordTransport: { _ in records },
      makeDescriptor: { active }
    )

    do {
      try await lifecycle.scheduleAutomaticSync()
      XCTFail("Automatic sync must pause while the Apple Account is unavailable")
    } catch {
      XCTAssertEqual(error as? ICloudAccountGateError, .temporarilyUnavailable)
    }
    let recordEvents = await records.events()
    XCTAssertEqual(recordEvents, [])
    XCTAssertEqual(
      automaticSyncResult(for:
        ICloudAccountGateError.noAccount
      ),
      .iCloudSignedOut
    )
    XCTAssertEqual(
      automaticSyncResult(for:
        ICloudAccountGateError.accountChanged
      ),
      .iCloudAccountChanged
    )
  }

  func testEnableDoesNotBindACollectionAfterTheAppleAccountChangesDuringBootstrap() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudEnableAccountRace-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let fresh = descriptor(
      generation: "92929292-9292-9292-9292-929292929292",
      metadata: "enable-account-race-metadata",
      payload: "enable-account-race-payload"
    )
    let source = try JSONSnipLibrary(
      fileURL: root.appendingPathComponent("source.json", isDirectory: false)
    )
    let account = MutableCollectionAccountStateSource("account-a")
    let server = FakeCloudServer()
    let control = FakeCloudControlTransport(server: server)
    await control.pauseNextControlSave()
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root,
      sourceLibrary: source,
      syncModeStore: nil,
      cloudScope: "private",
      accountLineage: "account-a",
      accountStateSource: account,
      ownerName: "owner",
      controlTransport: control,
      makeRecordTransport: { context in
        FakeCloudRecordTransport(server: server, namespace: context.namespace)
      },
      makeDescriptor: { fresh }
    )

    let enable = Task { try await lifecycle.enableICloudSync() }
    await control.waitUntilControlSavePauses()
    await account.setLineage("account-b")
    await control.resumeControlSave()

    do {
      _ = try await enable.value
      XCTFail("Enable must stop when the Apple Account changes")
    } catch {
      XCTAssertEqual(error as? ICloudAccountGateError, .accountChanged)
    }
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    let storage = try await persistence.snapshot()
    XCTAssertEqual(storage.activeStore.kind, .localOnly)
    XCTAssertNil(storage.activeStore.namespace)
  }
}

private actor MutableCollectionAccountStateSource: ICloudAccountStateSource {
  private var lineage: String

  init(_ lineage: String) { self.lineage = lineage }

  func currentAccountState() -> ICloudAccountState {
    .available(accountLineage: lineage)
  }

  func setLineage(_ lineage: String) { self.lineage = lineage }
}
