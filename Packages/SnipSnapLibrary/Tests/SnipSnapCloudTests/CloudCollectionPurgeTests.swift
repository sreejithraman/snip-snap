import Foundation
import SnipSnapCore
import SnipSnapTestSupport
@testable import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudCollectionCoordinatorTests {
  func testKnownClientTreatsMissingControlAsPurgeAndNeverSendsOldCache() async throws {
    let old = descriptor(
      generation: "77777777-7777-7777-7777-777777777777",
      metadata: "purged-metadata",
      payload: "purged-payload"
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(old)
    await transport.removeControl()
    let local = TestCloudCollectionLocalStore(active: namespace(old), hasSyncedBefore: true)
    let driver = TestCloudCollectionSyncDriver()
    let coordinator = CloudCollectionCoordinator(
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      localStore: local,
      transport: transport,
      syncDriver: driver,
      makeDescriptor: { old }
    )

    let status = try await coordinator.synchronize()

    let state = await local.state()
    let events = await driver.events()
    let localEvents = await local.events()
    XCTAssertEqual(status, .purged)
    XCTAssertTrue(state.hasSyncedBefore)
    XCTAssertNil(state.activeNamespace)
    XCTAssertTrue(state.keptAfterReset)
    XCTAssertEqual(localEvents, [.purged])
    XCTAssertTrue(events.isEmpty)
  }

  func testEncryptedDataResetReportedBySendPurgesTheCollection() async throws {
    let old = descriptor(
      generation: "90909090-9090-9090-9090-909090909090",
      metadata: "send-reset-metadata",
      payload: "send-reset-payload"
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(old)
    let local = TestCloudCollectionLocalStore(active: namespace(old), hasSyncedBefore: true)
    let driver = TestCloudCollectionSyncDriver()
    await driver.resetNextSend(.purged)
    let coordinator = CloudCollectionCoordinator(
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      localStore: local,
      transport: transport,
      syncDriver: driver,
      makeDescriptor: { old }
    )

    let resetResult = try await coordinator.synchronize()

    let state = await local.state()
    let events = await driver.events()
    XCTAssertEqual(resetResult, .purged)
    XCTAssertNil(state.activeNamespace)
    XCTAssertTrue(state.keptAfterReset)
    XCTAssertEqual(events.filter { if case .sent = $0 { true } else { false } }.count, 1)
  }

  func testEncryptedDataResetPurgesEachDeviceWithoutSeedingFreshContent() async throws {
    let old = descriptor(
      generation: "91919191-9191-9191-9191-919191919191",
      metadata: "encrypted-old-metadata",
      payload: "encrypted-old-payload"
    )
    let server = FakeCloudServer()
    let firstTransport = FakeCloudControlTransport(server: server)
    let secondTransport = FakeCloudControlTransport(server: server)
    await firstTransport.seedControl(old)
    let firstLocal = TestCloudCollectionLocalStore(active: namespace(old), hasSyncedBefore: true)
    let secondLocal = TestCloudCollectionLocalStore(active: namespace(old), hasSyncedBefore: true)
    let firstDriver = TestCloudCollectionSyncDriver()
    let secondDriver = TestCloudCollectionSyncDriver()
    await firstDriver.resetNextFetch(.purged)
    await secondDriver.resetNextFetch(.purged)
    let first = CloudCollectionCoordinator(
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      localStore: firstLocal,
      transport: firstTransport,
      syncDriver: firstDriver,
      makeDescriptor: {
        XCTFail("A reset must not seed a new collection")
        return old
      }
    )
    let second = CloudCollectionCoordinator(
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      localStore: secondLocal,
      transport: secondTransport,
      syncDriver: secondDriver,
      makeDescriptor: {
        XCTFail("A reset must not seed a new collection")
        return old
      }
    )

    let firstResetResult = try await first.synchronize()
    let secondResetResult = try await second.synchronize()
    let firstState = await firstLocal.state()
    let secondState = await secondLocal.state()
    let firstDriverEvents = await firstDriver.events()
    let secondDriverEvents = await secondDriver.events()
    XCTAssertEqual(firstResetResult, .purged)
    XCTAssertEqual(secondResetResult, .purged)
    XCTAssertNil(firstState.activeNamespace)
    XCTAssertNil(secondState.activeNamespace)
    XCTAssertTrue(firstState.keptAfterReset)
    XCTAssertTrue(secondState.keptAfterReset)
    XCTAssertFalse(firstDriverEvents.contains { if case .sent = $0 { true } else { false } })
    XCTAssertFalse(secondDriverEvents.contains { if case .sent = $0 { true } else { false } })
  }

  func testPurgeKeepsSyncOffEvenAfterAnotherCollectionAppears() async throws {
    let old = descriptor(
      generation: "94949494-9494-9494-9494-949494949494",
      metadata: "off-old-metadata",
      payload: "off-old-payload"
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(old)
    await transport.removeControl()
    let local = TestCloudCollectionLocalStore(active: namespace(old), hasSyncedBefore: true)
    let driver = TestCloudCollectionSyncDriver()
    let coordinator = CloudCollectionCoordinator(
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      localStore: local,
      transport: transport,
      syncDriver: driver,
      makeDescriptor: {
        XCTFail("Keeping sync off must not make a collection")
        return old
      }
    )

    let resetResult = try await coordinator.synchronize()
    let replacement = descriptor(
      generation: "94949494-9494-9494-9494-949494949496",
      metadata: "off-replacement-metadata",
      payload: "off-replacement-payload"
    )
    await transport.seedControl(replacement)
    let laterResult = try await coordinator.synchronize()
    let control = await server.controlDescriptor()
    let localState = await local.state()
    let driverEvents = await driver.events()
    XCTAssertEqual(resetResult, .purged)
    XCTAssertEqual(laterResult, .requiresEnable)

    XCTAssertEqual(control, replacement)
    XCTAssertNil(localState.activeNamespace)
    XCTAssertTrue(localState.keptAfterReset)
    XCTAssertTrue(driverEvents.isEmpty)
  }

  func testLegacyEncryptedResetMarkerKeepsBothStoresOnReopen() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("EncryptedResetRecovery-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let old = descriptor(
      generation: "94949494-9494-9494-9494-949494949495",
      metadata: "reopen-old-metadata",
      payload: "reopen-old-payload"
    )
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(old))
    let oldStoreID = try await persistence.snapshot().activeStore.id
    let oldLibrary = try await persistence.libraryForTransition(storeID: oldStoreID)
    let source = root.appendingPathComponent("reset-attachment.txt")
    let bytes = Data("attachment kept through reset".utf8)
    try bytes.write(to: source)
    let added = try await oldLibrary.perform(
      .add(
        content: "keep through encrypted reset",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    guard case .add(.added(let snipID)) = added.outcome else {
      return XCTFail("Expected a saved snip")
    }
    try await oldLibrary.reconcileCloudAttachments(
      namespaceKey: namespace(old).namespaceKey,
      metadataZoneName: old.metadataZone.name,
      metadataOwnerName: old.metadataZone.ownerName,
      payloadZoneName: old.payloadZone.name,
      payloadOwnerName: old.payloadZone.ownerName
    )
    let unavailableAttachmentID = UUID()
    try await oldLibrary.commitCloudAttachmentTransitions(
      namespaceKey: namespace(old).namespaceKey,
      transitions: [.remoteMetadataAccepted(
        metadata: CloudAttachmentMetadataValue(
          attachmentID: unavailableAttachmentID,
          snipID: snipID,
          position: 1,
          fileName: "not-downloaded.txt",
          contentType: "text/plain",
          byteCount: 10,
          sha256: Data(repeating: 1, count: 32),
          payloadIdentity: CloudTextStorageIdentity(
            zoneName: old.payloadZone.name,
            ownerName: old.payloadZone.ownerName,
            recordName: UUID().uuidString.lowercased()
          )
        ),
        metadataIdentity: CloudTextStorageIdentity(
          zoneName: old.metadataZone.name,
          ownerName: old.metadataZone.ownerName,
          recordName: "a-\(unavailableAttachmentID.uuidString.lowercased())"
        ),
        shadowData: Data("shadow".utf8),
        systemFields: Data("fields".utf8)
      )]
    )
    // A pre-#122 build already swapped to an empty local store and kept the old one as a
    // read-only recovery copy before it quit.
    try await persistence.seedEmptyActiveStore(namespace: nil)
    try LegacySyncModeFixture.makeRecoveryCopy(storeID: oldStoreID, inSyncModeRoot: root)
    let replacement = try await persistence.activeLibrary()
    _ = try await replacement.perform(.add(
      content: "edit in the replacement", origin: .quickEntry, source: nil,
      listID: SnipList.inbox.id, attachmentURLs: [], requestID: UUID(), now: Date()
    ), sortedBy: .manual)
    try JSONEncoder().encode(CollectionStateFile(version: 1, hasSyncedBefore: true,
      cleanupZones: [], deletionState: nil,
      encryptedDataReset: .init(id: UUID(), priorNamespace: namespace(old), recoveryStoreID: oldStoreID)
    )).write(to: collectionStateURL(at: root))

    let reopened = try SwiftDataSyncModePersistence(rootURL: root)
    let local = try SwiftDataCloudCollectionLocalStore(rootURL: root, persistence: reopened)
    let state = try await local.state()
    let library = try await reopened.activeLibrary()
    let active = try await library.checkedSnapshot(sortedBy: .manual)

    XCTAssertTrue(state.keptAfterReset)
    XCTAssertNil(state.activeNamespace)
    XCTAssertEqual(Set(active.snips.map(\.content)),
      ["keep through encrypted reset", "edit in the replacement"])
    let kept = try XCTUnwrap(active.snips.first { $0.id == snipID })
    XCTAssertEqual(kept.attachments.count, 2)
    let path = try XCTUnwrap(active.attachmentURLs[kept.attachments[0].id])
    XCTAssertEqual(try Data(contentsOf: path), bytes)
    _ = try await library.perform(.update(id: snipID, content: "updated after reopen",
      attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
  }

  func testInterruptedMissingControlPurgeKeepsTheRetiredSourceOnReopen() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudLegacyPurge-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let descriptor = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(descriptor))
    let source = try await persistence.snapshot().activeStore
    let library = try await persistence.libraryForTransition(storeID: source.id)
    _ = try await library.perform(.add(content: "before the purge", origin: .quickEntry,
      source: nil, listID: SnipList.inboxID, attachmentURLs: [], requestID: UUID(), now: Date()),
      sortedBy: .manual)
    // The previous purge swap marked its source read-only before selecting an empty local store.
    try await persistence.seedEmptyActiveStore(namespace: nil)
    let sourceDirectory = try LegacySyncModeFixture.storeDirectory(storeID: source.id, inSyncModeRoot: root) {
      $0["lifecycle"] = "deleting"
    }
    try LegacySyncModeFixture.markReadOnly(storeDirectory: sourceDirectory, quarantined: true)

    let reopened = try SwiftDataSyncModePersistence(rootURL: root)
    let storage = try await reopened.snapshot()
    XCTAssertEqual(storage.activeStore.id, source.id)
    XCTAssertTrue(storage.keptAfterCloudReset)
    let writable = try await reopened.activeLibrary()
    let snapshot = try await writable.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(snapshot.snips.first)
    XCTAssertEqual(snip.content, "before the purge")
    _ = try await writable.perform(.update(id: snip.id, content: "edited after reopen",
      attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
  }

  func testModeLifecycleReopensAfterPurgeAndRequiresExplicitEnable() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("EncryptedResetLifecycleReopen-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let old = descriptor(
      generation: "96969696-9696-9696-9696-969696969696",
      metadata: "lifecycle-old-metadata",
      payload: "lifecycle-old-payload"
    )
    let fresh = descriptor(
      generation: "97979797-9797-9797-9797-979797979797",
      metadata: "lifecycle-fresh-metadata",
      payload: "lifecycle-fresh-payload"
    )
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(old))
    let modeStore = SnipSyncModeStore(persistence)
    let source = try JSONSnipLibrary(
      fileURL: root.appendingPathComponent("source.json", isDirectory: false)
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    await transport.seedControl(old)
    await transport.removeControl()
    func lifecycle() -> SnipSnapICloudSyncLifecycle {
      SnipSnapICloudSyncLifecycle(
        rootURL: root,
        sourceLibrary: source,
        syncModeStore: modeStore,
        cloudScope: "private",
        accountLineage: "account-a",
        ownerName: "owner",
        controlTransport: transport,
        makeRecordTransport: { context in
          FakeCloudRecordTransport(server: server, namespace: context.namespace)
        },
        makeDescriptor: { fresh }
      )
    }

    let firstResult = try await lifecycle().synchronize()
    let reopened = lifecycle()
    let controlBeforeChoice = await server.controlDescriptor()
    let reopenedResult = try await reopened.synchronize()
    let enableResult = try await reopened.enableICloudSync()

    XCTAssertEqual(firstResult, .iCloudDataReset)
    XCTAssertNil(controlBeforeChoice)
    XCTAssertEqual(reopenedResult, .noChange)
    XCTAssertEqual(enableResult, .enabled)
  }

  func testSyncHistorySurvivesPurgeAndReopen() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudSyncHistory-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let active = descriptor(
      generation: "61616161-6161-6161-6161-616161616161",
      metadata: "history-metadata",
      payload: "history-payload"
    )
    let cleanup = CloudZoneID(name: "history-cleanup", ownerName: "owner")
    let first = try SwiftDataCloudCollectionLocalStore(rootURL: root)
    let initial = try await first.state()
    XCTAssertFalse(initial.hasSyncedBefore)
    try await first.stageCleanup([cleanup])

    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    let staged = try SwiftDataCloudCollectionLocalStore(rootURL: root, persistence: persistence)
    let stagedState = try await staged.state()
    XCTAssertFalse(stagedState.hasSyncedBefore)
    XCTAssertEqual(stagedState.cleanupZones, [cleanup])

    try await persistence.seedEmptyActiveStore(namespace: binding(active))
    let activeState = try await staged.state()
    XCTAssertTrue(activeState.hasSyncedBefore)
    XCTAssertEqual(activeState.activeNamespace, namespace(active))

    let stopped = try await staged.stopAfterDataReset(in: namespace(active))
    XCTAssertTrue(stopped)
    let purgedState = try await staged.state()
    XCTAssertTrue(purgedState.hasSyncedBefore)
    XCTAssertNil(purgedState.activeNamespace)

    let reopened = try reopenedCollectionStore(at: root)
    let reopenedState = try await reopened.state()
    XCTAssertTrue(reopenedState.hasSyncedBefore)
    XCTAssertNil(reopenedState.activeNamespace)
    XCTAssertEqual(reopenedState.cleanupZones, [cleanup])
  }
}
