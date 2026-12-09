import Foundation
import SnipSnapCore
@testable import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudCollectionCoordinatorTests {
  @MainActor
  func testExplicitModeEnableImportsLocalLibraryThenUsesGenerationGatedForegroundSync() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ICloudSyncLifecycle-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = try JSONSnipLibrary(
      fileURL: root.appendingPathComponent("legacy.json", isDirectory: false)
    )
    let attachmentURL = root.appendingPathComponent("seed-attachment.txt")
    try Data("attachment bytes".utf8).write(to: attachmentURL)
    _ = try await source.perform(
      .add(
        content: "keep this local snip",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [attachmentURL],
        requestID: UUID(),
        now: Date(timeIntervalSince1970: 1)
      ),
      sortedBy: .manual
    )
    let active = descriptor(
      generation: "15151515-1515-1515-1515-151515151515",
      metadata: "mode-enable-metadata",
      payload: "mode-enable-payload"
    )
    let server = FakeCloudServer()
    let control = FakeCloudControlTransport(server: server)
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root.appendingPathComponent("SyncMode", isDirectory: true),
      sourceLibrary: source,
      syncModeStore: nil,
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      controlTransport: control,
      makeRecordTransport: { context in
        FakeCloudRecordTransport(server: server, namespace: context.namespace)
      },
      makeDescriptor: { active }
    )
    let session = SnipSnapCloudSyncSession(
      synchronize: { try await lifecycle.synchronize() },
      enable: { try await lifecycle.enableICloudSync() },
      activeLibrary: { try await lifecycle.activeLibrary() },
      activeRecoveryScope: { try await lifecycle.activeRecoveryScope() }
    )
    let model = SyncedContentSettingsModel(
      mode: .localOnly,
      enableAction: { try await session.enableICloudSync() }
    )
    model.setEnableCompletionAction {
      _ = try await session.activeLibrary()
    }

    await model.enableICloudSync()
    let foreground = try await session.synchronize()
    _ = try await session.synchronize()
    let library = try await session.activeLibrary()
    let snapshot = try await library.library.checkedSnapshot(sortedBy: .manual)
    let storedControl = await server.controlDescriptor()
    let metadataRecordTypes = await server.storedRecordTypes(in: active.metadataZone)
    let payloadRecordTypes = await server.storedRecordTypes(in: active.payloadZone)

    XCTAssertEqual(model.mode, .iCloudSync)
    XCTAssertEqual(model.state, .ready)
    XCTAssertEqual(snapshot.snips.map(\.content), ["keep this local snip"])
    XCTAssertEqual(storedControl, active)
    XCTAssertTrue(metadataRecordTypes.contains("AttachmentMetadata"))
    XCTAssertTrue(payloadRecordTypes.contains("AttachmentPayload"))
    XCTAssertEqual(foreground, .syncScheduled)
  }

  func testModeLifecycleTurnsSyncOffWithoutDeletingCloudContent() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ICloudSyncDisable-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = try JSONSnipLibrary(
      fileURL: root.appendingPathComponent("source.json", isDirectory: false)
    )
    _ = try await source.perform(
      .add(
        content: "keep this after turning sync off",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    let active = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let server = FakeCloudServer()
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root.appendingPathComponent("SyncMode", isDirectory: true),
      sourceLibrary: source,
      syncModeStore: nil,
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      controlTransport: FakeCloudControlTransport(server: server),
      makeRecordTransport: { context in
        FakeCloudRecordTransport(server: server, namespace: context.namespace)
      },
      makeDescriptor: { active }
    )

    try await lifecycle.enableICloudSync()
    _ = try await lifecycle.retrySynchronization()
    try await lifecycle.disableICloudSync(.refreshThenCopy)

    let local = try await lifecycle.activeLibrary().library.checkedSnapshot(sortedBy: .manual)
    let manifest = SyncModeActivationManifestReader.activeCloudNamespace(
      atSyncModeRootURL: root.appendingPathComponent("SyncMode", isDirectory: true)
    )
    let cloudControl = await server.controlDescriptor()
    let cloudSnips = await server.storedTextValues()
    XCTAssertEqual(cloudSnips, ["keep this after turning sync off"])
    XCTAssertEqual(local.snips.map(\.content), ["keep this after turning sync off"])
    XCTAssertNil(manifest)
    XCTAssertEqual(cloudControl, active)
  }

  func testStartupReaderDoesNotTreatPendingOrFailedEnableAsActiveCloud() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ICloudStartupState-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    let namespace = ICloudSyncNamespaceBinding(
      scope: "private",
      accountLineage: "account-a",
      generation: UUID(),
      zones: [ICloudSyncZoneBinding(name: "snips-test", ownerName: "owner")]
    )
    _ = try await persistence.beginTransition(to: .iCloudSync, namespace: namespace)

    XCTAssertNil(SyncModeActivationManifestReader.activeCloudNamespace(
      atSyncModeRootURL: root
    ))
    XCTAssertEqual(
      SyncModeActivationManifestReader.iCloudStartupState(atSyncModeRootURL: root),
      .settingUp(namespace)
    )

    try await persistence.recordAttention(.terminalFetchFailure)

    XCTAssertNil(SyncModeActivationManifestReader.activeCloudNamespace(
      atSyncModeRootURL: root
    ))
    XCTAssertEqual(
      SyncModeActivationManifestReader.iCloudStartupState(atSyncModeRootURL: root),
      .needsAttention(namespace)
    )
  }

  func testCancelPendingEnableRemovesCandidateAndLeavesLocalStoreActive() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CancelPendingICloudEnable-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    let namespace = ICloudSyncNamespaceBinding(
      scope: "private",
      accountLineage: "account-a",
      generation: UUID(),
      zones: [ICloudSyncZoneBinding(name: "snips-test", ownerName: "owner")]
    )
    _ = try await persistence.beginTransition(to: .iCloudSync, namespace: namespace)

    try await persistence.cancelPendingICloudEnable()

    let snapshot = try await persistence.snapshot()
    XCTAssertEqual(snapshot.activeStore.kind, .localOnly)
    XCTAssertNil(snapshot.transition)
    XCTAssertNil(snapshot.attentionReason)
    XCTAssertEqual(
      SyncModeActivationManifestReader.iCloudStartupState(atSyncModeRootURL: root),
      .localOnly
    )
  }

  func testBackgroundExpiryKeepsEnablePendingAndResumesOnLaterSync() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ICloudSyncPendingEnable-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try JSONSnipLibrary(
      fileURL: root.appendingPathComponent("source.json", isDirectory: false)
    )
    _ = try await source.add(content: "keep local", origin: .quickEntry)
    let server = FakeCloudServer()
    let control = FakeCloudControlTransport(server: server)
    let descriptor = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let syncRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
    func lifecycle() -> SnipSnapICloudSyncLifecycle {
      SnipSnapICloudSyncLifecycle(
        rootURL: syncRoot,
        sourceLibrary: source,
        syncModeStore: nil,
        cloudScope: "private",
        accountLineage: "account-a",
        ownerName: "owner",
        controlTransport: control,
        makeRecordTransport: { context in
          FakeCloudRecordTransport(server: server, namespace: context.namespace)
        },
        makeDescriptor: { descriptor }
      )
    }

    let first = try await SnipStoreBackgroundActivity.$runner.withValue({ expire in
      expire()
      return {}
    }) {
      try await lifecycle().enableICloudSync()
    }
    XCTAssertEqual(first, .settingUp(.someChangesPending))
    XCTAssertNil(SyncModeActivationManifestReader.activeCloudNamespace(
      atSyncModeRootURL: syncRoot
    ))

    let resumed = try await lifecycle().synchronize()

    XCTAssertEqual(resumed, .iCloudSyncEnabled)
    XCTAssertNotNil(SyncModeActivationManifestReader.activeCloudNamespace(
      atSyncModeRootURL: syncRoot
    ))
  }

  func testOfflineEnableStaysPendingAndResumesOnLaterSync() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ICloudSyncPendingEnable-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try JSONSnipLibrary(
      fileURL: root.appendingPathComponent("source.json", isDirectory: false)
    )
    _ = try await source.add(content: "keep local", origin: .quickEntry)
    let server = FakeCloudServer()
    let control = OfflineThenOnlineControlTransport(server: server)
    let descriptor = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let syncRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
    func lifecycle() -> SnipSnapICloudSyncLifecycle {
      SnipSnapICloudSyncLifecycle(
        rootURL: syncRoot,
        sourceLibrary: source,
        syncModeStore: nil,
        cloudScope: "private",
        accountLineage: "account-a",
        ownerName: "owner",
        controlTransport: control,
        makeRecordTransport: { context in
          FakeCloudRecordTransport(server: server, namespace: context.namespace)
        },
        makeDescriptor: { descriptor }
      )
    }

    let first = try await lifecycle().enableICloudSync()
    XCTAssertEqual(first, .settingUp(.waitingForConnection))
    XCTAssertNil(SyncModeActivationManifestReader.activeCloudNamespace(
      atSyncModeRootURL: syncRoot
    ))

    await control.goOnline()
    let resumed = try await lifecycle().synchronize()

    XCTAssertEqual(resumed, .iCloudSyncEnabled)
    XCTAssertNotNil(SyncModeActivationManifestReader.activeCloudNamespace(
      atSyncModeRootURL: syncRoot
    ))
  }

  func testTemporaryAndUnknownAccountFailuresKeepTypedEnableStateAfterRelaunch() async throws {
    let cases: [(ICloudAccountState, SyncedContentSyncIssue)] = [
      (.temporarilyUnavailable, .accountTemporarilyUnavailable),
      (.couldNotDetermine, .checkingAccount),
    ]
    for (accountState, expectedIssue) in cases {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("AccountEnable-\(UUID().uuidString)")
      defer { try? FileManager.default.removeItem(at: root) }
      let source = try JSONSnipLibrary(fileURL: root.appendingPathComponent("source.json"))
      let syncRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
      let lifecycle = SnipSnapICloudSyncLifecycle(
        rootURL: syncRoot,
        sourceLibrary: source,
        syncModeStore: nil,
        cloudScope: "private",
        accountLineage: "account-a",
        accountStateSource: FixedICloudAccountStateSource(state: accountState),
        ownerName: "owner",
        controlTransport: FakeCloudControlTransport(server: FakeCloudServer()),
        makeRecordTransport: { context in
          FakeCloudRecordTransport(server: FakeCloudServer(), namespace: context.namespace)
        },
        makeDescriptor: { CloudCollectionDescriptor.fresh(ownerName: "owner") }
      )

      let outcome = try await lifecycle.enableICloudSync()
      let restarted = SnipSnapCloudAppAssembly.settingsStartupState(
        rootURL: syncRoot,
        startupState: SyncModeActivationManifestReader.iCloudStartupState(
          atSyncModeRootURL: syncRoot
        )
      )

      XCTAssertEqual(outcome, .settingUp(expectedIssue))
      XCTAssertEqual(restarted.state, .enabling(expectedIssue))
    }
  }

  func testPendingOfflineEnableCanBeCanceledBeforeConnectivityReturns() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CancelOfflineICloudEnable-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try JSONSnipLibrary(fileURL: root.appendingPathComponent("source.json"))
    _ = try await source.add(content: "stay local", origin: .quickEntry)
    let server = FakeCloudServer()
    let control = OfflineThenOnlineControlTransport(server: server)
    let syncRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: syncRoot,
      sourceLibrary: source,
      syncModeStore: nil,
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      controlTransport: control,
      makeRecordTransport: { context in
        FakeCloudRecordTransport(server: server, namespace: context.namespace)
      },
      makeDescriptor: { CloudCollectionDescriptor.fresh(ownerName: "owner") }
    )

    let enableOutcome = try await lifecycle.enableICloudSync()
    XCTAssertEqual(enableOutcome, .settingUp(.waitingForConnection))
    try await lifecycle.cancelPendingEnable()
    await control.goOnline()

    let syncOutcome = try await lifecycle.synchronize()
    XCTAssertEqual(syncOutcome, .noChange)
    XCTAssertEqual(
      SyncModeActivationManifestReader.iCloudStartupState(atSyncModeRootURL: syncRoot),
      .localOnly
    )
    let snapshot = try await lifecycle.activeLibrary().library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(snapshot.snips.map(\.content), ["stay local"])
  }

  @MainActor
  func testTerminalEnableFailureRestartsAsLocalNeedsAttention() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("TerminalICloudEnable-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try JSONSnipLibrary(fileURL: root.appendingPathComponent("source.json"))
    let syncRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: syncRoot,
      sourceLibrary: source,
      syncModeStore: nil,
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      controlTransport: TerminalSetupControlTransport(),
      makeRecordTransport: { context in
        FakeCloudRecordTransport(server: FakeCloudServer(), namespace: context.namespace)
      },
      makeDescriptor: { CloudCollectionDescriptor.fresh(ownerName: "owner") }
    )

    do {
      _ = try await lifecycle.enableICloudSync()
      XCTFail("Expected terminal setup failure")
    } catch {}

    let restarted = SnipSnapCloudAppAssembly.settingsStartupState(
      rootURL: syncRoot,
      startupState: SyncModeActivationManifestReader.iCloudStartupState(
        atSyncModeRootURL: syncRoot
      )
    )
    XCTAssertEqual(restarted.mode, .localOnly)
    XCTAssertEqual(restarted.state, .failed(.appDataIssue))
  }

  func testAccountSetupFailureKeepsItsExactMessageAfterRestart() async throws {
    let cases: [(ICloudAccountState, SyncedContentSyncIssue)] = [
      (.noAccount, .signInRequired),
      (.restricted, .accountRestricted),
    ]
    for (accountState, expectedIssue) in cases {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("AccountSetupFailure-\(UUID().uuidString)")
      defer { try? FileManager.default.removeItem(at: root) }
      let source = try JSONSnipLibrary(fileURL: root.appendingPathComponent("source.json"))
      let syncRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
      let lifecycle = SnipSnapICloudSyncLifecycle(
        rootURL: syncRoot,
        sourceLibrary: source,
        syncModeStore: nil,
        cloudScope: "private",
        accountLineage: "account-a",
        accountStateSource: FixedICloudAccountStateSource(state: accountState),
        ownerName: "owner",
        controlTransport: FakeCloudControlTransport(server: FakeCloudServer()),
        makeRecordTransport: { context in
          FakeCloudRecordTransport(server: FakeCloudServer(), namespace: context.namespace)
        },
        makeDescriptor: { CloudCollectionDescriptor.fresh(ownerName: "owner") }
      )

      do {
        _ = try await lifecycle.enableICloudSync()
        XCTFail("Expected account setup failure")
      } catch {}

      let restarted = SnipSnapCloudAppAssembly.settingsStartupState(
        rootURL: syncRoot,
        startupState: SyncModeActivationManifestReader.iCloudStartupState(
          atSyncModeRootURL: syncRoot
        )
      )
      XCTAssertEqual(restarted.state, .failed(expectedIssue))
    }
  }

  func testFullRecordFetchRetryKeepsItsExactMessageAfterRestart() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("FullRecordFetchRetry-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let descriptor = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let namespace = descriptor.namespace(cloudScope: "private", accountLineage: "account-a")
    let server = FakeCloudServer()
    let writerSource = try JSONSnipLibrary(fileURL: root.appendingPathComponent("writer.json"))
    let added = try await writerSource.add(content: "remote fetch", origin: .quickEntry)
    let remoteSnip = try XCTUnwrap(added)
    let writer = SnipSnapICloudSyncLifecycle(
      rootURL: root.appendingPathComponent("Writer", isDirectory: true),
      sourceLibrary: writerSource,
      syncModeStore: nil,
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      controlTransport: FakeCloudControlTransport(server: server),
      makeRecordTransport: { context in
        FakeCloudRecordTransport(server: server, namespace: context.namespace)
      },
      makeDescriptor: { descriptor }
    )
    let writerOutcome = try await writer.enableICloudSync()
    XCTAssertEqual(writerOutcome, .enabled)
    _ = try await writer.retrySynchronization()

    let readerRoot = root.appendingPathComponent("Reader", isDirectory: true)
    let readerTransport = FakeCloudRecordTransport(server: server, namespace: namespace)
    await readerTransport.failNextFetchedItem(
      .snip(remoteSnip.id, in: descriptor.metadataZone),
      failure: .networkUnavailable
    )
    let reader = SnipSnapICloudSyncLifecycle(
      rootURL: readerRoot,
      sourceLibrary: try JSONSnipLibrary(fileURL: root.appendingPathComponent("reader.json")),
      syncModeStore: nil,
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      controlTransport: FakeCloudControlTransport(server: server),
      makeRecordTransport: { _ in readerTransport },
      makeDescriptor: { descriptor }
    )

    let outcome = try await reader.enableICloudSync()
    let restarted = SnipSnapCloudAppAssembly.settingsStartupState(
      rootURL: readerRoot,
      startupState: SyncModeActivationManifestReader.iCloudStartupState(
        atSyncModeRootURL: readerRoot
      )
    )

    XCTAssertEqual(outcome, .settingUp(.waitingForConnection))
    XCTAssertEqual(restarted.state, .enabling(.waitingForConnection))

    let retryResult = try await reader.synchronize()
    let active = try await reader.activeLibrary().library.snapshot(sortedBy: .manual)
    XCTAssertEqual(retryResult, .iCloudSyncEnabled)
    XCTAssertTrue(active.snips.contains(where: { $0.id == remoteSnip.id }))
  }

  func testExplicitEnableStagesConflictZonesBeforeCleanupAndRetriesOnForeground() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ICloudSyncConflict-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let losing = descriptor(
      generation: "45454545-4545-4545-4545-454545454545",
      metadata: "enable-losing-metadata",
      payload: "enable-losing-payload"
    )
    let winning = descriptor(
      generation: "46464646-4646-4646-4646-464646464646",
      metadata: "enable-winning-metadata",
      payload: "enable-winning-payload"
    )
    let server = FakeCloudServer()
    let losingTransport = FakeCloudControlTransport(server: server)
    let winningTransport = FakeCloudControlTransport(server: server)
    await losingTransport.pauseNextControlSave()
    let losingLifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root.appendingPathComponent("losing", isDirectory: true),
      sourceLibrary: try JSONSnipLibrary(
        fileURL: root.appendingPathComponent("losing.json", isDirectory: false)
      ),
      syncModeStore: nil,
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      controlTransport: losingTransport,
      makeRecordTransport: { context in
        FakeCloudRecordTransport(server: server, namespace: context.namespace)
      },
      makeDescriptor: { losing }
    )
    let winningLifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root.appendingPathComponent("winning", isDirectory: true),
      sourceLibrary: try JSONSnipLibrary(
        fileURL: root.appendingPathComponent("winning.json", isDirectory: false)
      ),
      syncModeStore: nil,
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      controlTransport: winningTransport,
      makeRecordTransport: { context in
        FakeCloudRecordTransport(server: server, namespace: context.namespace)
      },
      makeDescriptor: { winning }
    )

    let losingEnable = Task { try await losingLifecycle.enableICloudSync() }
    await losingTransport.waitUntilControlSavePauses()
    try await winningLifecycle.enableICloudSync()
    await losingTransport.failNextZoneDelete()
    await losingTransport.resumeControlSave()
    try await losingEnable.value

    let losingMetadataExists = await server.hasZone(losing.metadataZone)
    let losingPayloadExists = await server.hasZone(losing.payloadZone)
    XCTAssertTrue(losingMetadataExists)
    XCTAssertTrue(losingPayloadExists)

    _ = try await losingLifecycle.synchronize()

    let losingMetadataRemains = await server.hasZone(losing.metadataZone)
    let losingPayloadRemains = await server.hasZone(losing.payloadZone)
    let winningMetadataExists = await server.hasZone(winning.metadataZone)
    let winningPayloadExists = await server.hasZone(winning.payloadZone)
    XCTAssertFalse(losingMetadataRemains)
    XCTAssertFalse(losingPayloadRemains)
    XCTAssertTrue(winningMetadataExists)
    XCTAssertTrue(winningPayloadExists)
  }

  func testKnownClientWithoutAnActiveStoreRequiresExplicitEnableBeforeCreatingAGeneration() async throws {
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
    let local = TestCloudCollectionLocalStore(active: nil, hasSyncedBefore: true)
    let driver = TestCloudCollectionSyncDriver()
    let coordinator = CloudCollectionCoordinator(
      cloudScope: "private",
      accountLineage: "account-a",
      ownerName: "owner",
      localStore: local,
      transport: transport,
      syncDriver: driver,
      makeDescriptor: {
        XCTFail("Only an explicit enable may create a collection")
        return CloudCollectionDescriptor.fresh(ownerName: "owner")
      }
    )

    let needsChoice = try await coordinator.synchronize()

    let events = await driver.events()
    let control = await server.controlDescriptor()
    XCTAssertEqual(needsChoice, .requiresEnable)
    XCTAssertNil(control)
    XCTAssertTrue(events.isEmpty)
  }

  func testExplicitEnableAfterPurgeMergesTheKeptLibraryIntoAFreshGeneration() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("EncryptedResetLifecycleEnable-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let old = descriptor(
      generation: "98989898-9898-9898-9898-989898989898",
      metadata: "enable-again-old-metadata",
      payload: "enable-again-old-payload"
    )
    let fresh = descriptor(
      generation: "99999999-9999-9999-9999-999999999999",
      metadata: "enable-again-fresh-metadata",
      payload: "enable-again-fresh-payload"
    )
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: binding(old))
    let oldLibrary = try await persistence.activeLibrary()
    let added = try await oldLibrary.perform(
      .add(
        content: "unresolved local draft",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    let keptSnip = try XCTUnwrap(added.snapshot.snips.first)
    let oldStoreID = try await persistence.snapshot().activeStore.id
    let oldStore = try await persistence.libraryForTransition(storeID: oldStoreID)
    var remoteSnip = keptSnip
    remoteSnip.content = "kept local snip"
    let serverRecord = try CloudKitRecordMapper.snapshot(
      CloudKitRecordMapper.record(for: CloudFullRecordCodec.snipDraft(remoteSnip, in: old.metadataZone))
    )
    let cloud = CloudFullSyncPersistence(library: oldStore, namespace: namespace(old),
      dataZone: old.metadataZone, payloadZone: old.payloadZone)
    let change = CloudFetchedBatch(id: UUID(), items: [.record(serverRecord)], engineState: nil)
    try await cloud.stage(.fetched(change))
    try await cloud.applyStaged(change.id)
    let missingID = UUID()
    try await oldStore.commitCloudAttachmentTransitions(
      namespaceKey: namespace(old).namespaceKey,
      transitions: [.remoteMetadataAccepted(
        metadata: CloudAttachmentMetadataValue(
          attachmentID: missingID, snipID: keptSnip.id, position: 0, fileName: "evicted.txt",
          contentType: "text/plain", byteCount: 3, sha256: Data(repeating: 1, count: 32),
          payloadIdentity: CloudTextStorageIdentity(zoneName: old.payloadZone.name,
            ownerName: old.payloadZone.ownerName, recordName: UUID().uuidString.lowercased())),
        metadataIdentity: CloudTextStorageIdentity(zoneName: old.metadataZone.name,
          ownerName: old.metadataZone.ownerName, recordName: "a-\(missingID.uuidString.lowercased())"),
        shadowData: Data(), systemFields: Data()
      )]
    )
    try Data("1".utf8).write(to: persistence.initialImportMarkerURL)
    let modeStore = SnipSyncModeStore(persistence)
    let source = try JSONSnipLibrary(
      fileURL: root.appendingPathComponent("source.json", isDirectory: false)
    )
    let server = FakeCloudServer()
    let transport = FakeCloudControlTransport(server: server)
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
    await transport.seedControl(old)
    await transport.removeControl()
    let first = lifecycle()
    let purgeResult = try await first.synchronize()
    let localLibrary = try await persistence.activeLibrary()
    _ = try await localLibrary.perform(
      .add(
        content: "new local work",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [],
        requestID: UUID(),
        now: Date(timeIntervalSince1970: 1)
      ),
      sortedBy: .manual
    )

    await transport.seedControl(old)
    let reopened = lifecycle()
    let enable = try await reopened.enableICloudSync()
    XCTAssertEqual(enable, .enabled)
    _ = try await reopened.retrySynchronization()
    let activeSnapshot = try await persistence.activeLibrary().checkedSnapshot(sortedBy: .manual)
    let cloudText = await server.storedTextValues()
    let oldRecords = await server.storedRecordTypes(in: old.metadataZone)
    XCTAssertTrue(oldRecords.isEmpty)

    let state = try await SwiftDataCloudCollectionLocalStore(
      rootURL: root,
      persistence: persistence
    ).state()
    XCTAssertEqual(purgeResult, .iCloudDataReset)
    XCTAssertEqual(state.activeNamespace, namespace(fresh))
    XCTAssertFalse(state.keptAfterReset)
    XCTAssertEqual(Set(activeSnapshot.snips.map(\.content)), ["kept local snip", "new local work"])
    XCTAssertEqual(cloudText, ["new local work"], "The unresolved snip stays off the wire")
    let keptAfterEnable = try XCTUnwrap(activeSnapshot.snips.first { $0.id == keptSnip.id })
    XCTAssertEqual(keptAfterEnable.attachments.map(\.id), [missingID])
    XCTAssertNil(activeSnapshot.attachmentURLs[missingID])
    let active = try await reopened.activeLibrary()
    let scope = try XCTUnwrap(active.recoveryScope)
    let recovery = try await active.library.recoverySnapshot(in: scope)
    let choice = try XCTUnwrap(recovery.pendingSnips.first)
    XCTAssertEqual(choice.recovered.content, "unresolved local draft")
    let resolved = try await active.library.resolveRecovery(choice.id, in: scope, choice: .useRecovered)
    XCTAssertEqual(resolved.snips.first { $0.id == keptSnip.id }?.content, "unresolved local draft")

    _ = try await reopened.retrySynchronization()
    let syncedAfterReview = await server.storedTextValues()
    XCTAssertEqual(Set(syncedAfterReview), ["unresolved local draft", "new local work"])
    try await reopened.disableICloudSync(.useCurrentCache)
    let local = try await reopened.activeLibrary().library.checkedSnapshot(sortedBy: .manual)
    let localSnip = try XCTUnwrap(local.snips.first { $0.id == keptSnip.id })
    XCTAssertEqual(localSnip.attachments.map(\.id), [missingID])
    XCTAssertNil(local.attachmentURLs[missingID])
  }
}

private actor TerminalSetupControlTransport: CloudCollectionControlTransport {
  func fetchControl() async throws -> CloudCollectionControlRecord? {
    throw CloudCollectionError.invalidDescriptor
  }

  func createZones(_ zones: Set<CloudZoneID>) async throws {}

  func saveControl(
    _ descriptor: CloudCollectionDescriptor,
    replacing version: Data?
  ) async throws -> CloudCollectionControlSaveResult {
    throw CloudCollectionError.invalidDescriptor
  }

  func deleteZones(_ zones: Set<CloudZoneID>) async throws {}
}

private actor OfflineThenOnlineControlTransport: CloudCollectionControlTransport {
  private let base: FakeCloudControlTransport
  private var isOffline = true

  init(server: FakeCloudServer) {
    base = FakeCloudControlTransport(server: server)
  }

  func goOnline() { isOffline = false }

  func fetchControl() async throws -> CloudCollectionControlRecord? {
    guard !isOffline else { throw CloudSyncIssueError(.waitingForConnection) }
    return try await base.fetchControl()
  }

  func createZones(_ zones: Set<CloudZoneID>) async throws {
    try await base.createZones(zones)
  }

  func saveControl(
    _ descriptor: CloudCollectionDescriptor,
    replacing version: Data?
  ) async throws -> CloudCollectionControlSaveResult {
    try await base.saveControl(descriptor, replacing: version)
  }

  func deleteZones(_ zones: Set<CloudZoneID>) async throws {
    try await base.deleteZones(zones)
  }
}
