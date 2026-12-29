import Foundation
import SnipSnapCore
@testable import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudCollectionCoordinatorTests {
  @MainActor
  func testSimulatedAutomaticSyncPublishesResultAndActivatesWritableCloudLibrary() async throws {
    let root = temporaryRoot("SimulatedAutomaticSync")
    let original = try SwiftDataSnipLibrary(
      storeURL: root.appendingPathComponent("original.store", isDirectory: false)
    )
    let assembly = SnipLibraryAssembly(
      library: original,
      syncModeRootURL: root,
      initializeSyncModeStore: true
    )
    let services = SnipSnapCloudAppAssembly.simulatedServices(
      rootURL: root,
      syncModeStore: try XCTUnwrap(assembly.syncModeStore)
    )
    let session = try XCTUnwrap(services.syncSession)
    let receivedResult = expectation(description: "Scheduled fake sync publishes its result")
    var result: SnipSnapCloudSyncResult?
    let observer = Task {
      var iterator = session.automaticSyncResults.makeAsyncIterator()
      result = await iterator.next()
      receivedResult.fulfill()
    }
    defer { observer.cancel() }

    await session.scheduleAutomaticSync()
    await fulfillment(of: [receivedResult], timeout: 5)
    observer.cancel()
    await observer.value

    XCTAssertEqual(result, .contentUpdated)
    let active = try await session.activeLibrary()
    XCTAssertNotNil(active.recoveryScope)
    _ = try await active.library.perform(
      .add(
        content: "written after scheduled sync",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [],
        requestID: UUID(),
        now: Date(timeIntervalSince1970: 5)
      ),
      sortedBy: .manual
    )
    let snapshot = await active.library.snapshot(sortedBy: .manual)
    XCTAssertEqual(snapshot.snips.map(\.content), ["written after scheduled sync"])
  }

  func testDurableLocalAdapterKeepsTheLibraryWhenAnotherGenerationAppears() async throws {
    let root = temporaryRoot("CloudCollectionLocalStore")
    let old = descriptor(
      generation: "cccccccc-cccc-cccc-cccc-cccccccccccc",
      metadata: "durable-old-metadata",
      payload: "durable-old-payload"
    )
    let fresh = descriptor(
      generation: "dddddddd-dddd-dddd-dddd-dddddddddddd",
      metadata: "durable-fresh-metadata",
      payload: "durable-fresh-payload"
    )
    let mode = try SwiftDataSyncModePersistence(rootURL: root)
    try await mode.seedEmptyActiveStore(namespace: binding(old))
    let oldStore = try await mode.snapshot().activeStore
    let oldLibrary = try await mode.libraryForTransition(storeID: oldStore.id)
    let attachmentSource = root.appendingPathComponent("kept-note.txt")
    let attachmentBytes = Data("keep this attachment".utf8)
    try attachmentBytes.write(to: attachmentSource)
    _ = try await oldLibrary.perform(
      .add(
        content: "unsynced local edit",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [attachmentSource],
        requestID: UUID(),
        now: Date(timeIntervalSince1970: 1)
      ),
      sortedBy: .manual
    )
    let oldCloudPersistence = CloudFullSyncPersistence(
      library: oldLibrary,
      namespace: namespace(old),
      dataZone: old.metadataZone
    )
    let engineBatch = CloudFetchedBatch(
      id: UUID(),
      items: [],
      zoneEvents: [.fetched(old.metadataZone)],
      engineState: CloudEngineStateEnvelope(
        namespace: namespace(old),
        serialization: Data([1, 2, 3])
      )
    )
    try await oldCloudPersistence.stage(.fetched(engineBatch))
    try await oldCloudPersistence.applyStaged(engineBatch.id)
    let seededEngine = try await oldCloudPersistence.loadEngineState()
    XCTAssertNotNil(seededEngine)
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(fresh)
    let driver = TestCloudCollectionSyncDriver()
    let coordinator = makeCollectionCoordinator(
      local: try SwiftDataCloudCollectionLocalStore(rootURL: root, persistence: mode),
      transport: transport,
      driver: driver,
      makeDescriptor: { fresh }
    )

    let status = try await coordinator.synchronize()

    XCTAssertEqual(status, .purged)
    XCTAssertEqual(syncResult(for: status), .iCloudDataReset)
    let driverEvents = await driver.events()
    XCTAssertTrue(driverEvents.isEmpty)
    let clearedEngine = try await oldCloudPersistence.loadEngineState()
    XCTAssertNil(clearedEngine)
    let kept = try await mode.snapshot()
    XCTAssertEqual(kept.activeStore.id, oldStore.id)
    XCTAssertEqual(kept.activeStore.kind, .localOnly)
    XCTAssertEqual(kept.activeStore.quarantinedNamespace, binding(old))
    XCTAssertTrue(kept.keptAfterCloudReset)
    let manifest = try Data(contentsOf: root.appendingPathComponent("activation.json"))
    XCTAssertFalse(String(decoding: manifest, as: UTF8.self).contains(#""recovery""#))
    let library = try await mode.activeLibrary()
    let edited = try await library.perform(
      .add(
        content: "written after the stop",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [],
        requestID: UUID(),
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )
    XCTAssertEqual(
      Set(edited.snapshot.snips.map(\.content)), ["unsynced local edit", "written after the stop"]
    )
    let keptSnip = try XCTUnwrap(edited.snapshot.snips.first { $0.content == "unsynced local edit" })
    let attachmentURL = try XCTUnwrap(
      edited.snapshot.attachmentURLs[try XCTUnwrap(keptSnip.attachments.first?.id)]
    )
    XCTAssertEqual(try Data(contentsOf: attachmentURL), attachmentBytes)

    let reopened = try reopenedCollectionStore(at: root)
    let reopenedState = try await reopened.state()
    XCTAssertTrue(reopenedState.keptAfterReset)
    XCTAssertNil(reopenedState.activeNamespace)
    let later = try await makeCollectionCoordinator(
      local: reopened, transport: transport, driver: driver, makeDescriptor: { fresh }
    ).synchronize()
    XCTAssertEqual(later, .requiresEnable)
  }

  func testNormalSchedulingLeavesRecordFetchesAndSendsToTheEngine() async throws {
    let active = descriptor(
      generation: "22222222-3333-4444-5555-666666666666",
      metadata: "automatic-metadata", payload: "automatic-payload"
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(active)
    let driver = TestCloudCollectionSyncDriver()
    let coordinator = CloudCollectionCoordinator(
      cloudScope: "private", accountLineage: "account-a", ownerName: "owner",
      localStore: TestCloudCollectionLocalStore(active: namespace(active), hasSyncedBefore: true),
      transport: transport, syncDriver: driver, makeDescriptor: { active }
    )

    let normal = try await coordinator.scheduleSynchronization()
    let events = await driver.events()

    XCTAssertEqual(normal, .scheduled(namespace(active)))
    XCTAssertEqual(events, [.scheduled(namespace(active))])
  }

  func testDifferentGenerationStopsWithKeepLocalOnEveryRequest() async throws {
    let stale = descriptor(
      generation: "88888888-8888-8888-8888-888888888888",
      metadata: "stale-request-metadata", payload: "stale-request-payload"
    )
    let current = descriptor(
      generation: "99999999-9999-9999-9999-999999999999",
      metadata: "current-request-metadata", payload: "current-request-payload"
    )
    let requests: [(String, @Sendable (CloudCollectionCoordinator) async throws -> CloudCollectionStatus)] = [
      ("schedule", { try await $0.scheduleSynchronization() }),
      ("transfer", { try await $0.synchronize() }),
      ("retry", { try await $0.retrySynchronization() }),
    ]
    for (name, request) in requests {
      let server = FakeCloudServer()
      let transport = FakeCloudControlTransport(server: server)
      await transport.seedControl(current)
      let local = TestCloudCollectionLocalStore(active: namespace(stale), hasSyncedBefore: true)
      let driver = TestCloudCollectionSyncDriver()
      let accountChecks = LifecycleCallCounter()
      let coordinator = CloudCollectionCoordinator(
        cloudScope: "private", accountLineage: "account-a", ownerName: "owner",
        localStore: local, transport: transport, syncDriver: driver,
        makeDescriptor: {
          XCTFail("A stale device must not create a collection")
          return current
        },
        beforeReplacingCollection: { await accountChecks.record() }
      )

      let status = try await request(coordinator)

      let state = await local.state()
      let localEvents = await local.events()
      let driverEvents = await driver.events()
      let checks = await accountChecks.value()
      let control = await server.controlDescriptor()
      XCTAssertEqual(status, .purged, name)
      XCTAssertEqual(syncResult(for: status), .iCloudDataReset, name)
      XCTAssertEqual(checks, 1, name)
      XCTAssertNil(state.activeNamespace, name)
      XCTAssertTrue(state.keptAfterReset, name)
      XCTAssertEqual(localEvents, [.purged], name)
      XCTAssertTrue(driverEvents.isEmpty, name)
      XCTAssertEqual(control, current, name)
      let later = try await request(coordinator)
      XCTAssertEqual(later, .requiresEnable, name)
    }
  }

  func testWithoutAnActiveCollectionSyncRequiresEnableEvenWhenAControlRecordExists() async throws {
    let remote = descriptor(
      generation: "87878787-8787-8787-8787-878787878787",
      metadata: "no-active-metadata", payload: "no-active-payload"
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(remote)
    let local = TestCloudCollectionLocalStore(active: nil, hasSyncedBefore: true)
    let driver = TestCloudCollectionSyncDriver()
    let coordinator = makeCollectionCoordinator(
      local: local, transport: transport, driver: driver, makeDescriptor: { remote }
    )

    let scheduled = try await coordinator.scheduleSynchronization()
    let transferred = try await coordinator.synchronize()
    let retried = try await coordinator.retrySynchronization()

    XCTAssertEqual([scheduled, transferred, retried], [.requiresEnable, .requiresEnable, .requiresEnable])
    let localEvents = await local.events()
    let driverEvents = await driver.events()
    let activeNamespace = await local.activeNamespace()
    XCTAssertTrue(localEvents.isEmpty)
    XCTAssertTrue(driverEvents.isEmpty)
    XCTAssertNil(activeNamespace)
  }

  func testNormalSchedulingUsesCachedDescriptorButTryAgainWaitsForFetch() async throws {
    let root = temporaryRoot("CloudEngineFirstLifecycle")
    let active = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(active))
    let source = try JSONSnipLibrary(fileURL: root.appendingPathComponent("source.json"))
    let server = FakeCloudServer()
    let control = FakeCloudControlTransport(server: server)
    await control.seedControl(active)
    let records = LifecycleAutomaticTransportProbe(namespace: namespace(active))
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root, sourceLibrary: source, syncModeStore: SnipSyncModeStore(persistence),
      cloudScope: "private", accountLineage: "account-a", ownerName: "owner",
      controlTransport: control, makeRecordTransport: { _ in records }, makeDescriptor: { active }
    )

    try await lifecycle.scheduleAutomaticSync()
    try await lifecycle.scheduleAutomaticSync()
    let automaticControlEvents = await control.events()
    let retried = try await lifecycle.retrySynchronization()
    let events = await records.events()

    XCTAssertEqual(automaticControlEvents, [])
    // The probe returns no records, so the retry reports an unsettled fetch.
    XCTAssertEqual(retried, .contentUpdated)
    // Nothing is left to send, so the engine is told to drop any older work.
    XCTAssertEqual(events, ["started", "fetched", "scheduled"])
  }

  func testTryAgainStopsWhenAnotherGenerationAppearsBeforeItsSend() async throws {
    let old = descriptor(
      generation: "30303030-1111-2222-3333-444444444444",
      metadata: "retry-change-old-metadata", payload: "retry-change-old-payload"
    )
    let current = descriptor(
      generation: "40404040-1111-2222-3333-444444444444",
      metadata: "retry-change-new-metadata", payload: "retry-change-new-payload"
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(old)
    let driver = TestCloudCollectionSyncDriver()
    await driver.pauseNextFetch()
    let local = TestCloudCollectionLocalStore(active: namespace(old), hasSyncedBefore: true)
    let coordinator = CloudCollectionCoordinator(
      cloudScope: "private", accountLineage: "account-a", ownerName: "owner",
      localStore: local, transport: transport, syncDriver: driver, makeDescriptor: { current }
    )

    let retry = Task { try await coordinator.retrySynchronization() }
    await driver.waitUntilFetchPauses()
    await transport.seedControl(current)
    await driver.resumeFetch()
    let status = try await retry.value

    XCTAssertEqual(status, .purged)
    let events = await driver.events()
    XCTAssertEqual(events, [
      .preparedManualRetry(namespace(old)),
      .fetched(namespace(old)),
    ])
    let state = await local.state()
    XCTAssertTrue(state.keptAfterReset)
  }

  func testReadingTheLibraryKeepsItsEngineAliveUntilTheDelayedFetchCommits() async throws {
    let root = temporaryRoot("CloudLibraryOwner")
    let current = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(current))
    let source = try JSONSnipLibrary(fileURL: root.appendingPathComponent("source.json"))
    let server = FakeCloudServer()
    let control = FakeCloudControlTransport(server: server)
    await control.seedControl(current)
    let snipID = UUID()
    let remoteID = CloudRecordID.snip(snipID, in: current.metadataZone)
    _ = try await server.send(CloudOutboundBatch(
      operations: [.save(.text(id: remoteID, snipID: snipID, text: "arrived after the read"))],
      zonesToSave: current.zones
    ), failures: [:])
    let fetcher = FakeCloudRecordTransport(server: server, namespace: namespace(current))
    let fetched = try await fetcher.fetch(scope: .all)
    let records = LifecycleAutomaticTransportProbe()
    let delivered = expectation(description: "The engine delivers its fetch")
    // One fetch reports when it's saved and again when its run ends.
    delivered.assertForOverFulfill = false
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root, sourceLibrary: source, syncModeStore: SnipSyncModeStore(persistence),
      cloudScope: "private", accountLineage: "account-a", ownerName: "owner",
      controlTransport: control, makeRecordTransport: { _ in records }, makeDescriptor: { current },
      automaticResultHandler: { result in
        if result == .contentUpdated || result == .syncCompleted { delivered.fulfill() }
      }
    )

    let result = try await lifecycle.synchronize()
    let active = try await lifecycle.activeLibrary()
    XCTAssertEqual(result, .syncScheduled)
    await records.enqueue(.fetched(fetched))
    await fulfillment(of: [delivered], timeout: 2)

    let snapshot = try await active.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(snapshot.snips.map(\.content), ["arrived after the read"])
    let events = await records.events()
    XCTAssertEqual(events.filter { $0 == "started" }.count, 1)
  }

  func testTryAgainReportsADownloadBeforeItsUploadFinishes() async throws {
    let root = temporaryRoot("CloudDownloadBeforeUpload")
    let current = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(current))
    let server = FakeCloudServer()
    let control = FakeCloudControlTransport(server: server)
    await control.seedControl(current)
    let snipID = UUID()
    _ = try await server.send(CloudOutboundBatch(
      operations: [.save(.text(
        id: .snip(snipID, in: current.metadataZone), snipID: snipID, text: "from the Mac"
      ))],
      zonesToSave: current.zones
    ), failures: [:])
    let records = FakeCloudRecordTransport(server: server, namespace: namespace(current))
    let delivered = expectation(description: "The download is reported while the upload is paused")
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root, sourceLibrary: try JSONSnipLibrary(fileURL: root.appendingPathComponent("source.json")),
      syncModeStore: SnipSyncModeStore(persistence),
      cloudScope: "private", accountLineage: "account-a", ownerName: "owner",
      controlTransport: control, makeRecordTransport: { _ in records }, makeDescriptor: { current },
      automaticResultHandler: { if $0 == .contentUpdated { delivered.fulfill() } }
    )
    let library = try await lifecycle.activeLibrary().library
    _ = try await library.perform(
      .add(
        content: "waiting to upload", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
        attachmentURLs: [], requestID: UUID(), now: Date(timeIntervalSince1970: 1)
      ),
      sortedBy: .manual
    )
    await records.pauseNextSend()
    await records.failNextSend()

    let retry = Task { try await lifecycle.retrySynchronization() }
    await records.waitUntilSendPauses()
    await fulfillment(of: [delivered], timeout: 2)
    let visible = try await library.checkedSnapshot(sortedBy: .manual).snips.map(\.content)
    XCTAssertEqual(Set(visible), ["from the Mac", "waiting to upload"])

    await records.resumeSend()
    do {
      _ = try await retry.value
      XCTFail("The failed upload must still be reported")
    } catch {}
  }

  func testQueuedOldPurgeCannotPublishAResultAfterTheDeviceKeepsItsLibrary() async throws {
    try await verifyReplacedRecordWork(purge: true)
  }

  func testOldRecordSendIsDeniedAfterTheDeviceKeepsItsLibrary() async throws {
    try await verifyReplacedRecordWork(purge: false)
  }

  private func verifyReplacedRecordWork(purge: Bool) async throws {
    let root = temporaryRoot("CloudOldOwner")
    let old = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let fresh = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(old))
    let original = try await persistence.snapshot().activeStore
    let source = try JSONSnipLibrary(fileURL: root.appendingPathComponent("source.json"))
    let server = FakeCloudServer()
    let control = FakeCloudControlTransport(server: server)
    await control.seedControl(old)
    let checkedControl = PausingCollectionControlTransport(base: control)
    let oldRecords = LifecycleAutomaticTransportProbe()
    let freshRecords = LifecycleAutomaticTransportProbe()
    let results = CollectionResultRecorder()
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root, sourceLibrary: source, syncModeStore: SnipSyncModeStore(persistence),
      cloudScope: "private", accountLineage: "account-a", ownerName: "owner",
      controlTransport: checkedControl,
      makeRecordTransport: { $0.namespace.generation == old.generation ? oldRecords : freshRecords },
      makeDescriptor: { fresh }, automaticResultHandler: results.append
    )
    _ = try await lifecycle.synchronize()
    let pause = CollectionWorkPause()
    defer { Task { await pause.resume() } }
    let paused = expectation(description: "Old record work reached the control fetch")
    await checkedControl.pauseNextFetch(pause) { paused.fulfill() }
    let finished = expectation(description: "Old record work returns after replacement")
    let sendTask: Task<Bool, Never>?
    if purge {
      await oldRecords.onNextWorkCompletion { finished.fulfill() }
      await oldRecords.enqueue(.fetched(CloudFetchedBatch(id: UUID(), items: [],
        databaseEvents: [.zoneDeleted(old.metadataZone, reason: .purged)], engineState: nil)))
      sendTask = nil
    } else {
      sendTask = Task {
        defer { finished.fulfill() }
        do { try await oldRecords.authorizeSend(); return true }
        catch { return false }
      }
    }
    guard await XCTWaiter.fulfillment(of: [paused], timeout: 2) == .completed else {
      XCTFail("Old record work did not reach the control fetch")
      return
    }

    await control.seedControl(fresh)
    let stopped = try await lifecycle.synchronize()
    XCTAssertEqual(stopped, .iCloudDataReset)
    let active = try await lifecycle.activeLibrary()
    _ = try await active.library.perform(.add(content: "kept library edit", origin: .quickEntry,
      source: nil, listID: SnipList.inbox.id, attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
    let beforeRelease = try await persistence.snapshot().activeStore
    XCTAssertEqual(beforeRelease.id, original.id)
    await pause.resume()
    guard await XCTWaiter.fulfillment(of: [finished], timeout: 2) == .completed else {
      XCTFail("Old record work did not finish after the control fetch resumed")
      return
    }
    if let sendTask {
      let allowed = await sendTask.value
      XCTAssertFalse(allowed)
    }

    let after = try await persistence.snapshot()
    let snapshot = try await active.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(after.activeStore.id, original.id)
    XCTAssertTrue(after.keptAfterCloudReset)
    XCTAssertEqual(after.activeStore.quarantinedNamespace, binding(old))
    XCTAssertEqual(snapshot.snips.map(\.content), ["kept library edit"])
    XCTAssertFalse(results.values().contains(.iCloudDataReset))
    XCTAssertFalse(results.values().contains { if case .syncIssue = $0 { true } else { false } })
    let oldEvents = await oldRecords.events()
    let freshEvents = await freshRecords.events()
    XCTAssertTrue(oldEvents.contains("reset"))
    XCTAssertFalse(oldEvents.contains("sent"))
    XCTAssertTrue(freshEvents.isEmpty)
  }

  func testEngineRecordWorkThatFindsAnotherGenerationKeepsTheLibraryAndReportsTheReset() async throws {
    let root = temporaryRoot("CloudEngineReset")
    let old = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let next = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(old))
    let original = try await persistence.snapshot().activeStore
    let source = try JSONSnipLibrary(fileURL: root.appendingPathComponent("source.json"))
    let library = try await persistence.activeLibrary()
    _ = try await library.perform(.add(content: "unsynced before the reset", origin: .quickEntry,
      source: nil, listID: SnipList.inbox.id, attachmentURLs: [], requestID: UUID(), now: Date()),
      sortedBy: .manual)
    let control = FakeCloudControlTransport(server: FakeCloudServer())
    await control.seedControl(old)
    let records = LifecycleAutomaticTransportProbe()
    let results = CollectionResultRecorder()
    let reported = expectation(description: "The engine path reports the reset")
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root, sourceLibrary: source, syncModeStore: SnipSyncModeStore(persistence),
      cloudScope: "private", accountLineage: "account-a", ownerName: "owner",
      controlTransport: control, makeRecordTransport: { _ in records },
      makeDescriptor: {
        XCTFail("Engine work must not create a collection")
        return next
      },
      automaticResultHandler: { result in
        results.append(result)
        if result == .iCloudDataReset { reported.fulfill() }
      }
    )
    let scheduled = try await lifecycle.synchronize()
    XCTAssertEqual(scheduled, .syncScheduled)

    // Another device reset iCloud and turned sync on again before this engine fetched.
    await control.seedControl(next)
    await records.enqueue(.fetched(CloudFetchedBatch(id: UUID(), items: [], engineState: nil)))
    await fulfillment(of: [reported], timeout: 2)

    let storage = try await persistence.snapshot()
    XCTAssertEqual(storage.activeStore.id, original.id)
    XCTAssertTrue(storage.keptAfterCloudReset)
    XCTAssertEqual(storage.activeStore.quarantinedNamespace, binding(old))
    XCTAssertEqual(results.values().filter { $0 == .iCloudDataReset }.count, 1)
    let edited = try await library.perform(.add(content: "written after the reset",
      origin: .quickEntry, source: nil, listID: SnipList.inbox.id, attachmentURLs: [],
      requestID: UUID(), now: Date()), sortedBy: .manual)
    XCTAssertEqual(Set(edited.snapshot.snips.map(\.content)),
      ["unsynced before the reset", "written after the reset"])
    let events = await records.events()
    XCTAssertFalse(events.contains("sent"))
    let later = try await lifecycle.synchronize()
    XCTAssertEqual(later, .noChange)
  }

  func testSourceBoundPurgeAndRecordMutationsRejectAReplacedStore() async throws {
    let root = temporaryRoot("CloudBoundMutation")
    let old = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let fresh = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(old))
    let original = try await persistence.snapshot().activeStore
    let oldLibrary = try await persistence.libraryForTransition(storeID: original.id)
    let lease = try await persistence.activeCloudMutation(storeID: original.id)
    let store = CloudFullSyncPersistence(library: oldLibrary, namespace: namespace(old),
      dataZone: old.metadataZone, payloadZone: old.payloadZone, activeMutation: lease)
    let batch = CloudFetchedBatch(id: UUID(), items: [], engineState: nil)
    try await store.stage(.fetched(batch), outbound: nil)
    try await persistence.seedEmptyActiveStore(namespace: binding(fresh))
    let activeBefore = try await persistence.snapshot().activeStore

    do { try await store.applyStaged(batch.id); XCTFail("Old apply must fail admission") }
    catch SyncModePersistenceError.namespaceMismatch {}
    do { try await store.stage(.fetched(batch), outbound: nil); XCTFail("Old stage must fail admission") }
    catch SyncModePersistenceError.namespaceMismatch {}
    let stopped = try await persistence.keepCloudCacheLocally(
      storeID: original.id, namespace: binding(old), reason: .namespaceChanged)
    XCTAssertEqual(stopped, .sourceReplaced)
    let activeAfter = try await persistence.snapshot().activeStore
    XCTAssertEqual(activeAfter, activeBefore)
  }

  func testLibraryReadCannotReleaseAnActiveRecordCommitBeforeStoreReplacement() async throws {
    let root = temporaryRoot("CloudMutationAdmission")
    let old = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let fresh = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(old))
    let original = try await persistence.snapshot().activeStore
    let library = try await persistence.libraryForTransition(storeID: original.id)
    let lease = try await persistence.activeCloudMutation(storeID: original.id)
    let pause = CollectionWorkPause()
    let store = CloudFullSyncPersistence(library: library, namespace: namespace(old),
      dataZone: old.metadataZone, activeMutation: lease, afterCommitHook: { await pause.suspend() })
    let batch = CloudFetchedBatch(id: UUID(), items: [], engineState: nil)
    try await store.stage(.fetched(batch), outbound: nil)
    let applying = Task { try await store.applyStaged(batch.id) }
    await pause.waitUntilSuspended()

    let activeLibrary = try await persistence.activeLibrary()
    _ = try await activeLibrary.checkedSnapshot(sortedBy: .manual)
    do { try await persistence.seedEmptyActiveStore(namespace: binding(fresh)); XCTFail("Store replacement must wait for mutation admission") }
    catch SyncModePersistenceError.transitionInProgress {}
    await pause.resume()
    try await applying.value
    try await persistence.seedEmptyActiveStore(namespace: binding(fresh))
    let active = try await persistence.snapshot().activeStore
    XCTAssertEqual(active.namespace, binding(fresh))
  }

  func testExplicitDriverReportsItsFetchIssueAfterSendingUnrelatedWork() async throws {
    let root = temporaryRoot("CloudExplicitFetchIssue")
    let active = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(active))
    let storage = try await persistence.snapshot()
    let library = try await persistence.libraryForTransition(storeID: storage.activeStore.id)
    _ = try await library.perform(.add(
      content: "unrelated local edit", origin: .quickEntry, source: nil,
      listID: SnipList.inbox.id, attachmentURLs: [], requestID: UUID(), now: Date()
    ), sortedBy: .manual)
    let localSnapshot = try await library.checkedSnapshot(sortedBy: .manual)
    let local = try XCTUnwrap(localSnapshot.snips.first)
    let remoteSnipID = UUID()
    let remoteID = CloudRecordID.snip(remoteSnipID, in: active.metadataZone)
    let server = FakeCloudServer()
    let transport = FakeCloudRecordTransport(server: server, namespace: namespace(active))
    let driver = CloudFullRecordCollectionSyncDriver(persistence: persistence, makeTransport: { _ in transport })
    _ = try await server.send(CloudOutboundBatch(
      operations: [.save(.text(id: remoteID, snipID: remoteSnipID, text: "unavailable remote item"))],
      zonesToSave: active.zones
    ), failures: [:])
    _ = try await driver.fetch(CloudCollectionSyncContext(
      namespace: namespace(active), metadataZone: active.metadataZone, payloadZone: active.payloadZone
    ))
    await transport.failNextFetchedItem(remoteID, failure: .attachmentUnavailable)
    let control = FakeCloudControlTransport(server: server)
    await control.seedControl(active)
    let coordinator = CloudCollectionCoordinator(
      cloudScope: "private", accountLineage: "account-a", ownerName: "owner",
      localStore: TestCloudCollectionLocalStore(active: namespace(active), hasSyncedBefore: true),
      transport: control, syncDriver: driver, makeDescriptor: { active }
    )

    do {
      _ = try await coordinator.synchronize()
      XCTFail("The current fetch issue must survive the successful send")
    } catch let error as CloudSyncIssueError {
      XCTAssertEqual(error.issue, .attachmentUnavailable)
    }
    let uploaded = try await server.snapshot(for: .snip(local.id, in: active.metadataZone), fields: [])
    let events = await transport.events()
    XCTAssertNotNil(uploaded, "Transport events: \(events)")
  }

  func testOnlyExplicitRetryPreparesUserRecoverableFailures() async throws {
    let active = descriptor(
      generation: "22222222-3333-4444-5555-666666666666",
      metadata: "manual-retry-metadata",
      payload: "manual-retry-payload"
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(active)
    let driver = TestCloudCollectionSyncDriver()
    let coordinator = makeCollectionCoordinator(
      local: TestCloudCollectionLocalStore(active: namespace(active), hasSyncedBefore: true),
      transport: transport, driver: driver, makeDescriptor: { active }
    )

    await driver.resetNextSend(.settled)
    let transferred = try await coordinator.synchronize()
    let retried = try await coordinator.retrySynchronization()
    let events = await driver.events()
    XCTAssertEqual(transferred, .settled(namespace(active)))
    XCTAssertEqual(retried, .on(namespace(active)))

    XCTAssertEqual(
      events,
      [
        .fetched(namespace(active)),
        .sent(namespace(active)),
        .preparedManualRetry(namespace(active)),
        .fetched(namespace(active)),
        .sent(namespace(active)),
      ]
    )
  }

  func testLongLivedSyncSessionUsesTheGenerationGatedNormalSendPath() async throws {
    let active = descriptor(
      generation: "23232323-2323-2323-2323-232323232323",
      metadata: "session-active-metadata",
      payload: "session-active-payload"
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(active)
    let local = TestCloudCollectionLocalStore(
      active: namespace(active), hasSyncedBefore: true
    )
    let driver = TestCloudCollectionSyncDriver()
    let coordinator = makeCollectionCoordinator(
      local: local, transport: transport, driver: driver, makeDescriptor: { active }
    )
    let session = SnipSnapCloudSyncSession(
      synchronize: {
        _ = try await coordinator.synchronize()
        return .contentUpdated
      },
      enable: { .enabled },
      activeLibrary: { throw SyncModePersistenceError.missingStore },
      activeRecoveryScope: { throw SyncModePersistenceError.missingStore }
    )

    let result = try await session.synchronize()

    XCTAssertEqual(result, .contentUpdated)
    let driverEvents = await driver.events()
    let transportEvents = await transport.events()
    XCTAssertEqual(
      driverEvents,
      [.fetched(namespace(active)), .sent(namespace(active))]
    )
    XCTAssertEqual(
      transportEvents.filter { $0 == .fetchedControl }.count,
      2
    )
  }

  func testResetBetweenFetchAndSendStopsTheOldGenerationSend() async throws {
    let old = descriptor(
      generation: "55555555-5555-5555-5555-555555555555",
      metadata: "old-race-metadata",
      payload: "old-race-payload"
    )
    let current = descriptor(
      generation: "66666666-6666-6666-6666-666666666666",
      metadata: "current-race-metadata",
      payload: "current-race-payload"
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(old)
    let local = TestCloudCollectionLocalStore(active: namespace(old), hasSyncedBefore: true)
    let driver = TestCloudCollectionSyncDriver()
    await driver.pauseNextFetch()
    let coordinator = makeCollectionCoordinator(
      local: local, transport: transport, driver: driver, makeDescriptor: { current }
    )

    let syncing = Task { try await coordinator.synchronize() }
    await driver.waitUntilFetchPauses()
    await transport.seedControl(current)
    await driver.resumeFetch()
    let status = try await syncing.value

    let events = await driver.events()
    XCTAssertEqual(status, .purged)
    XCTAssertEqual(events, [.fetched(namespace(old))])
    let state = await local.state()
    XCTAssertTrue(state.keptAfterReset)
  }

  func testZoneCleanupFailureFailsTheSyncAndRetriesLater() async throws {
    let active = descriptor(
      generation: "64646464-6464-6464-6464-646464646464",
      metadata: "cleanup-failure-active-metadata",
      payload: "cleanup-failure-active-payload"
    )
    let leftover = descriptor(
      generation: "65656565-6565-6565-6565-656565656565",
      metadata: "cleanup-failure-leftover-metadata",
      payload: "cleanup-failure-leftover-payload"
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(active)
    await server.createZones(leftover.zones)
    let local = TestCloudCollectionLocalStore(active: namespace(active), hasSyncedBefore: true)
    await local.stageCleanup(leftover.zones)
    let driver = TestCloudCollectionSyncDriver()
    let coordinator = makeCollectionCoordinator(
      local: local,
      transport: transport,
      driver: driver,
      makeDescriptor: { active }
    )

    await transport.failNextZoneDelete()
    do {
      let status = try await coordinator.synchronize()
      XCTFail("Expected the failed zone cleanup to fail the sync, got \(status)")
    } catch {
      XCTAssertEqual(error as? CloudTransportError, .sendFailed)
    }
    let failedState = await local.state()
    let failedDriverEvents = await driver.events()
    let failedTransportEvents = await transport.events()
    let leftoverKeptMetadata = await server.hasZone(leftover.metadataZone)
    XCTAssertEqual(failedState.cleanupZones, leftover.zones)
    XCTAssertEqual(failedState.activeNamespace, namespace(active))
    XCTAssertTrue(failedDriverEvents.isEmpty)
    XCTAssertFalse(failedTransportEvents.contains(.deletedZones(leftover.zones)))
    XCTAssertTrue(leftoverKeptMetadata)

    let status = try await coordinator.synchronize()
    let cleanedState = await local.state()
    let transportEvents = await transport.events()
    let leftoverMetadataRemains = await server.hasZone(leftover.metadataZone)
    let leftoverPayloadRemains = await server.hasZone(leftover.payloadZone)
    let activeMetadataExists = await server.hasZone(active.metadataZone)
    let activePayloadExists = await server.hasZone(active.payloadZone)
    XCTAssertEqual(status, .on(namespace(active)))
    XCTAssertTrue(cleanedState.cleanupZones.isEmpty)
    XCTAssertTrue(transportEvents.contains(.deletedZones(leftover.zones)))
    XCTAssertFalse(leftoverMetadataRemains)
    XCTAssertFalse(leftoverPayloadRemains)
    XCTAssertTrue(activeMetadataExists)
    XCTAssertTrue(activePayloadExists)
  }
}

private actor CollectionWorkPause {
  private var suspended = false
  private var released = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var release: CheckedContinuation<Void, Never>?
  func suspend(onEntry: @Sendable () -> Void = {}) async {
    if released { return }
    suspended = true
    waiters.forEach { $0.resume() }
    waiters = []
    await withCheckedContinuation {
      release = $0
      onEntry()
    }
  }
  func waitUntilSuspended() async {
    if suspended { return }
    await withCheckedContinuation { waiters.append($0) }
  }
  func resume() { released = true; release?.resume(); release = nil }
}

private actor PausingCollectionControlTransport: CloudCollectionControlTransport {
  private let base: FakeCloudControlTransport
  private var pause: (CollectionWorkPause, @Sendable () -> Void)?

  init(base: FakeCloudControlTransport) { self.base = base }

  func pauseNextFetch(_ value: CollectionWorkPause, onEntry: @escaping @Sendable () -> Void) {
    pause = (value, onEntry)
  }

  func fetchControl() async -> CloudCollectionControlRecord? {
    let next = pause
    pause = nil
    let record = await base.fetchControl()
    if let (pause, onEntry) = next { await pause.suspend(onEntry: onEntry) }
    return record
  }

  func createZones(_ zones: Set<CloudZoneID>) async { await base.createZones(zones) }

  func saveControl(
    _ descriptor: CloudCollectionDescriptor, replacing version: Data?
  ) async -> CloudCollectionControlSaveResult {
    await base.saveControl(descriptor, replacing: version)
  }

  func deleteZones(_ zones: Set<CloudZoneID>) async throws { try await base.deleteZones(zones) }
}

private final class CollectionResultRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var results: [SnipSnapCloudSyncResult] = []
  func append(_ value: SnipSnapCloudSyncResult) { lock.withLock { results.append(value) } }
  func values() -> [SnipSnapCloudSyncResult] { lock.withLock { results } }
}
