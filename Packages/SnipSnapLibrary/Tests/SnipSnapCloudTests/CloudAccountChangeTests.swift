import Foundation
import SnipSnapCore
import SnipSnapTestSupport
@testable import SnipSnapCloud
@testable import SnipSnapPersistence
import Synchronization
import XCTest

final class CloudAccountChangeTests: XCTestCase {
  func testRefreshThenCopyStopsWhenOneRemoteSnipCannotBeFetched() async throws {
    let fixture = try await Fixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    _ = try await fixture.lifecycle.retrySynchronization()
    let initial = try await fixture.persistence.snapshot()
    let remote = Snip(content: "still in iCloud", origin: .quickEntry)
    let zone = fixture.descriptor.metadataZone
    _ = try await fixture.server.send(CloudOutboundBatch(operations: [
      .save(CloudFullRecordCodec.snipDraft(remote, in: zone))
    ]), failures: [:])
    await fixture.records.failNextFetchedItem(.snip(remote.id, in: zone), failure: .networkUnavailable)

    do {
      try await fixture.lifecycle.disableICloudSync(.refreshThenCopy)
      XCTFail("A partial refresh must not authorize a local copy")
    } catch let error as CloudSyncIssueError {
      XCTAssertEqual(error.issue, .waitingForConnection)
    }
    let after = try await fixture.persistence.snapshot()
    XCTAssertEqual(after.activeStore.id, initial.activeStore.id)
    XCTAssertEqual(after.activeStore.namespace, fixture.namespace.binding)
    XCTAssertNil(after.transition)
    let deletes = await fixture.server.acceptedDeletionCount()
    XCTAssertEqual(deletes, 0)
  }

  func testAccountSwitchDuringRefreshKeepsTheOriginalLibraryBoundToItsAccount() async throws {
    for removeControl in [false, true] {
      let results = Mutex<[SnipSnapCloudSyncResult]>([])
      let fixture = try await Fixture.make(onResult: { result in results.withLock { $0.append(result) } })
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let library = try await fixture.persistence.activeLibrary()
      _ = try await add("original library", to: library)
      _ = try await fixture.lifecycle.retrySynchronization()
      results.withLock { $0.removeAll() }
      let original = try await fixture.persistence.snapshot().activeStore
      let added = try await add("unsent", to: library)
      let unsent = try XCTUnwrap(added.snapshot.snips.first { $0.content == "unsent" })
      let id = CloudRecordID.snip(unsent.id, in: fixture.descriptor.metadataZone)
      let pending = try await fixture.cloudRecords(for: original.id).pendingChanges()
      XCTAssertTrue(pending.operations.contains { $0.id == id })
      await fixture.records.pauseNextFetch()
      let disable = Task { try await fixture.lifecycle.disableICloudSync(.refreshThenCopy) }
      await fixture.records.waitUntilFetchPauses()
      await fixture.account.set(.available(accountLineage: "account-b"))
      let before = await fixture.records.events().count
      if removeControl { await fixture.control.removeControl() }
      await fixture.records.resumeFetch()
      try await disable.value

      let events = await fixture.records.events()
      for case .sent in events.dropFirst(before) {
        XCTFail("The old account must not send after the switch")
      }
      XCTAssertEqual(results.withLock { $0 }, [.iCloudAccountChanged])
      let kept = try await fixture.persistence.snapshot()
      XCTAssertEqual(kept.activeStore.id, original.id)
      XCTAssertEqual(kept.activeStore.kind, .localOnly)
      XCTAssertEqual(kept.activeStore.quarantinedNamespace, fixture.namespace.binding)
      XCTAssertEqual(kept.attentionReason, .accountChanged)
      let local = try await library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(Set(local.snips.map(\.content)), ["original library", "unsent"])
      let uploaded = await fixture.server.fullSnapshot(for: id)
      XCTAssertNil(uploaded)
    }
  }

  func testAccountSwitchDuringCopyKeepsTheOriginalBinding() async throws {
    for choice: SyncedContentDisableChoice in [.refreshThenCopy, .useCurrentCache] {
      let results = Mutex<[SnipSnapCloudSyncResult]>([])
      let armed = Mutex(false)
      let fixture = try await Fixture.make(onRead: { account in
        if armed.withLock({ $0 }) { await account.set(.available(accountLineage: "account-b")) }
      }, onResult: { result in results.withLock { $0.append(result) } })
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      _ = try await add("original", to: fixture.persistence.activeLibrary())
      _ = try await fixture.lifecycle.retrySynchronization()
      results.withLock { $0.removeAll() }
      let original = try await fixture.persistence.snapshot().activeStore
      armed.withLock { $0 = true }
      try await fixture.lifecycle.disableICloudSync(choice)
      let kept = try await fixture.persistence.snapshot()
      XCTAssertEqual(kept.activeStore.id, original.id)
      XCTAssertEqual(kept.activeStore.quarantinedNamespace, fixture.namespace.binding)
      XCTAssertNil(kept.transition)
      // The refresh downloads before the copy, where the account switches.
      XCTAssertEqual(results.withLock { $0 },
        choice == .refreshThenCopy ? [.contentUpdated, .iCloudAccountChanged] : [.iCloudAccountChanged])
      do {
        _ = try await fixture.lifecycle.enableICloudSync()
        XCTFail("Another account must not enroll the kept library")
      } catch ICloudAccountGateError.accountChanged {}
    }
  }

  func testTemporaryAccountFailureDuringCopyLeavesTheCloudLibraryActive() async throws {
    let armed = Mutex(false)
    let fixture = try await Fixture.make(onRead: { account in
      if armed.withLock({ $0 }) { await account.set(.temporarilyUnavailable) }
    })
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    _ = try await fixture.lifecycle.retrySynchronization()
    let original = try await fixture.persistence.snapshot().activeStore
    armed.withLock { $0 = true }
    do {
      try await fixture.lifecycle.disableICloudSync(.refreshThenCopy)
      XCTFail("Do not switch libraries while the account is unknown")
    } catch CloudSyncRetryableError.itemFailure {}
    let after = try await fixture.persistence.snapshot()
    XCTAssertEqual(after.activeStore, original)
    XCTAssertNil(after.transition)
  }

  func testCachedCopyPreservesUnresolvedLocalEditsAcrossReopen() async throws {
    let results = Mutex<[SnipSnapCloudSyncResult]>([])
    let fixture = try await Fixture.make(onResult: { result in results.withLock { $0.append(result) } })
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let library = try await fixture.persistence.activeLibrary()
    let update = try await add("base", to: library)
    let snip = try XCTUnwrap(update.snapshot.snips.first)
    _ = try await fixture.lifecycle.retrySynchronization()
    results.withLock { $0.removeAll() }
    let other = try SwiftDataSnipLibrary(storeURL: fixture.root.appendingPathComponent("peer.store"))
    let peer = CloudFullSyncCoordinator(
      store: CloudFullSyncPersistence(library: other, namespace: fixture.namespace,
        dataZone: fixture.descriptor.metadataZone, payloadZone: fixture.descriptor.payloadZone),
      transport: FakeCloudRecordTransport(server: fixture.server, namespace: fixture.namespace)
    )
    _ = try await peer.fetchRemote()
    _ = try await library.perform(.update(id: snip.id, content: "local edit",
      attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
    _ = try await other.perform(.update(id: snip.id, content: "remote edit",
      attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
    try await peer.sendPendingUntilSettled()

    for choice: SyncedContentDisableChoice in [.refreshThenCopy, .useCurrentCache] {
      do {
        try await fixture.lifecycle.disableICloudSync(choice)
        XCTFail("Resolve pending edits before retiring the library")
      } catch CloudSyncRetryableError.itemFailure {}
      let delivered = results.withLock { values in
        defer { values.removeAll() }
        return values
      }
      // The refresh reports its download, then the review it left behind.
      XCTAssertEqual(delivered, choice == .refreshThenCopy ? [.contentUpdated, .contentUpdated] : [.contentUpdated])
      let active = try await fixture.lifecycle.activeLibrary()
      let scope = try XCTUnwrap(active.recoveryScope)
      let live = try await active.library.recoverySnapshot(in: scope)
      XCTAssertEqual(live.pendingSnips.first?.recovered.content, "local edit")
    }
    let reopened = try SwiftDataSyncModePersistence(rootURL: fixture.root)
    let active = try await reopened.snapshot().activeStore
    XCTAssertEqual(active.namespace, fixture.namespace.binding)
    let source = try await reopened.libraryForTransition(storeID: active.id)
    let scope = SnipRecoveryScope(fixture.namespace.namespaceKey.rawValue)
    let pending = try await source.recoverySnapshot(in: scope)
    let review = try XCTUnwrap(pending.pendingSnips.first)
    XCTAssertEqual(review.recovered.content, "local edit")
    let current = try await source.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(current.snips.first?.content, "remote edit")
    _ = try await source.resolveRecovery(review.id, in: scope, choice: .keepBoth)
    let mode = ICloudSyncModeCoordinator(persistence: reopened, namespace: fixture.namespace,
      textZone: fixture.descriptor.metadataZone, payloadZone: fixture.descriptor.payloadZone,
      makeTransport: { fixture.records })
    let status = try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
    XCTAssertEqual(status.state, .off)
    let copied = try await reopened.activeLibrary().checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(Set(copied.snips.map(\.content)), ["local edit", "remote edit"])
  }

  func testStagedChangesAfterRefreshStayAvailableForReplay() async throws {
    let fixture = try await Fixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    _ = try await fixture.lifecycle.retrySynchronization()
    let original = try await fixture.persistence.snapshot().activeStore
    let cloud = try await fixture.cloudRecords(for: original.id)
    let batchID = UUID()
    let snip = Snip(content: "pending download", origin: .quickEntry)
    let draft = try CloudFullRecordCodec.snipDraft(snip, in: fixture.descriptor.metadataZone)
    _ = try await fixture.server.send(CloudOutboundBatch(operations: [.save(draft)]), failures: [:])
    let record = await fixture.server.fullSnapshot(for: draft.id)
    let batch = try CloudFetchedBatch(id: batchID, items: [.record(XCTUnwrap(record))], engineState: nil)
    try await cloud.stage(.fetched(batch), outbound: nil)

    do {
      _ = try await fixture.copyAfterRefresh()
      XCTFail("A staged batch must be replayed before copying the refreshed library")
    } catch CloudSyncRetryableError.itemFailure {}
    let after = try await fixture.persistence.snapshot()
    XCTAssertEqual(after.activeStore.id, original.id)
    XCTAssertNil(after.transition)
    let staged = try await cloud.stagedBatches()
    XCTAssertEqual(staged.map(\.batchID), [batchID])
    try await fixture.lifecycle.disableICloudSync(.refreshThenCopy)
    let retried = try await fixture.persistence.snapshot()
    XCTAssertEqual(retried.activeStore.kind, .localOnly)
    let copied = try await fixture.persistence.activeLibrary().checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(copied.snips.map(\.content), [snip.content])
  }

  func testStagedResetAfterRefreshRetiresTheGenerationBeforeReenable() async throws {
    let fixture = try await Fixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let library = try await fixture.persistence.activeLibrary()
    _ = try await add("keep this snip", to: library)
    _ = try await fixture.lifecycle.retrySynchronization()
    let original = try await fixture.persistence.snapshot().activeStore
    let cloud = try await fixture.cloudRecords(for: original.id)
    try await cloud.stage(.fetched(CloudFetchedBatch(id: UUID(), items: [],
      databaseEvents: [.zoneDeleted(fixture.descriptor.metadataZone, reason: .purged)],
      engineState: nil)), outbound: nil)

    let result = try await fixture.copyAfterRefresh()
    XCTAssertEqual(result.attentionReason, .namespaceChanged)
    let reopened = try SwiftDataSyncModePersistence(rootURL: fixture.root)
    let kept = try await reopened.snapshot()
    XCTAssertTrue(kept.keptAfterCloudReset)
    XCTAssertEqual(kept.activeStore.id, original.id)
    XCTAssertEqual(kept.activeStore.quarantinedNamespace, fixture.namespace.binding)
    XCTAssertNil(kept.transition)
    let local = try await reopened.activeLibrary()
    let snapshot = try await local.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(snapshot.snips.map(\.content), ["keep this snip"])

    let fresh = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: fixture.root, sourceLibrary: local, syncModeStore: SnipSyncModeStore(reopened),
      cloudScope: "private", accountLineage: "account-a", accountStateSource: fixture.account,
      ownerName: "owner", controlTransport: fixture.control,
      makeRecordTransport: { [server = fixture.server] in
        FakeCloudRecordTransport(server: server, namespace: $0.namespace)
      }, makeDescriptor: { fresh }
    )
    _ = try await lifecycle.enableICloudSync()
    let enabled = try await reopened.snapshot().activeStore
    XCTAssertEqual(enabled.namespace, fresh.namespace(cloudScope: "private", accountLineage: "account-a").binding)
  }

  func testSignOutKeepsLocalBytesAndTheOriginalAccountCanResume() async throws {
    let fixture = try await Fixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let local = try await fixture.persistence.activeLibrary()
    let file = fixture.root.appendingPathComponent("note.txt")
    let bytes = Data("on-device attachment".utf8)
    try bytes.write(to: file)
    let added = try await add("before sign-out", to: local, files: [file])
    let attachment = try XCTUnwrap(added.snapshot.snips.first?.attachments.first)

    await fixture.account.set(.noAccount)
    let stop = try await fixture.lifecycle.synchronize()
    XCTAssertEqual(stop, .iCloudSignedOut)
    let kept = try await fixture.persistence.snapshot()
    XCTAssertEqual(kept.activeStore.kind, .localOnly)
    XCTAssertEqual(kept.activeStore.quarantinedNamespace, fixture.namespace.binding)
    XCTAssertEqual(kept.attentionReason, .accountSignedOut)
    let localEdit = try await add("edited offline", to: local)
    XCTAssertEqual(Set(localEdit.snapshot.snips.map(\.content)), ["before sign-out", "edited offline"])
    let savedFile = try XCTUnwrap(localEdit.snapshot.attachmentURLs[attachment.id])
    XCTAssertEqual(try Data(contentsOf: savedFile), bytes)

    let reopened = try SwiftDataSyncModePersistence(rootURL: fixture.root)
    let persisted = try await reopened.activeLibrary().checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(Set(persisted.snips.map(\.content)), ["before sign-out", "edited offline"])
    await fixture.account.set(.available(accountLineage: "account-a"))
    let resumed = try await fixture.lifecycle.enableICloudSync()
    XCTAssertEqual(resumed, .enabled)
    let active = try await fixture.persistence.snapshot()
    XCTAssertEqual(active.activeStore.namespace, fixture.namespace.binding)
    _ = try await fixture.lifecycle.retrySynchronization()
    let events = await fixture.records.events()
    XCTAssertTrue(events.contains { if case .sent = $0 { return true }; return false })
  }

  func testResumingChecksRemoteEditsBeforePlanningOfflineDeletes() async throws {
    let fixture = try await Fixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let local = try await fixture.persistence.activeLibrary()
    let added = try await add("common version", to: local)
    let snip = try XCTUnwrap(added.snapshot.snips.first)
    _ = try await fixture.lifecycle.retrySynchronization()
    let acceptedID = CloudRecordID.snip(snip.id, in: fixture.descriptor.metadataZone)
    let accepted = await fixture.server.fullSnapshot(for: acceptedID)
    XCTAssertNotNil(accepted)

    await fixture.account.set(.noAccount)
    let stopped = try await fixture.lifecycle.synchronize()
    XCTAssertEqual(stopped, .iCloudSignedOut)
    _ = try await local.perform(.delete(ids: [snip.id]), sortedBy: .manual)

    let other = try SwiftDataSnipLibrary(storeURL: fixture.root.appendingPathComponent("other.store"))
    let remote = CloudFullSyncCoordinator(
      store: CloudFullSyncPersistence(library: other, namespace: fixture.namespace,
        dataZone: fixture.descriptor.metadataZone, payloadZone: fixture.descriptor.payloadZone),
      transport: FakeCloudRecordTransport(server: fixture.server, namespace: fixture.namespace)
    )
    _ = try await remote.fetchRemote()
    _ = try await other.perform(.update(id: snip.id, content: "edited on another device",
      attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
    try await remote.sendPendingUntilSettled()

    await fixture.account.set(.available(accountLineage: "account-a"))
    let resumed = try await fixture.lifecycle.enableICloudSync()
    XCTAssertEqual(resumed, .enabled)
    try await fixture.lifecycle.scheduleAutomaticSync()
    let activeID = try await fixture.persistence.snapshot().activeStore.id
    let active = try await fixture.persistence.libraryForTransition(storeID: activeID)
    let recordState = try await active.cloudFullStorageSnapshot(namespaceKey: fixture.namespace.namespaceKey)
    XCTAssertEqual(recordState.conflicts.map(\.reference), [])
    let restored = try await active.checkedSnapshot(sortedBy: .manual).snips.first { $0.id == snip.id }
    XCTAssertEqual(restored?.content, "edited on another device", "The later remote edit wins over the offline delete")
    let remoteRecord = await fixture.server.fullSnapshot(for: acceptedID)
    XCTAssertNotNil(remoteRecord, "The offline delete must not erase the later remote edit")
  }

  func testNewAccountCannotUploadTheKeptLibraryEvenAfterExplicitEnable() async throws {
    let fixture = try await Fixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let previous = try await fixture.persistence.activeLibrary()
    _ = try await add("account A data", to: previous)
    await fixture.account.set(.available(accountLineage: "account-b"))

    let result = try await fixture.lifecycle.retrySynchronization()
    XCTAssertEqual(result, .iCloudAccountChanged)
    let active = try await fixture.lifecycle.activeLibrary()
    XCTAssertEqual(active.recoveryScope,
      SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: fixture.namespace.binding))
    XCTAssertNil(SyncModeActivationManifestReader.activeCloudNamespace(atSyncModeRootURL: fixture.root))
    let edit = try await add("local edit", to: active.library)
    XCTAssertEqual(Set(edit.snapshot.snips.map(\.content)), ["account A data", "local edit"])
    do {
      _ = try await fixture.lifecycle.enableICloudSync()
      XCTFail("A kept library cannot join a different Apple Account")
    } catch ICloudAccountGateError.accountChanged {}
    let controlEvents = await fixture.control.events()
    let recordEvents = await fixture.records.events()
    XCTAssertTrue(controlEvents.isEmpty)
    XCTAssertTrue(recordEvents.isEmpty)
  }

  func testTemporaryAccountAndCloudKitErrorsPreserveTheActiveCache() async throws {
    let fixture = try await Fixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let library = try await fixture.persistence.activeLibrary()
    _ = try await add("keep me", to: library)
    let original = try await fixture.persistence.snapshot().activeStore
    await fixture.account.set(.temporarilyUnavailable)
    do {
      _ = try await fixture.lifecycle.synchronize()
      XCTFail("Sync must report the temporary failure")
    } catch ICloudAccountGateError.temporarilyUnavailable {}
    await fixture.account.set(.available(accountLineage: "account-a"))
    await fixture.records.failNextFetch()
    do {
      _ = try await fixture.lifecycle.retrySynchronization()
      XCTFail("Sync must report the fetch failure")
    } catch CloudTransportError.fetchFailed {}
    let current = try await fixture.persistence.snapshot().activeStore
    XCTAssertEqual(current, original)
    let updated = try await add("still writable", to: library)
    XCTAssertEqual(Set(updated.snapshot.snips.map(\.content)), ["keep me", "still writable"])
    let lookups = await fixture.account.lookups
    XCTAssertEqual(lookups, 2)
  }

  func testPurgeKeepsAWritableLibraryAndPromotesDownloadedBytes() async throws {
    try await verifyResetKeepsLocalLibrary(.purged)
  }

  func testEncryptedResetKeepsAWritableLibraryAndPromotesDownloadedBytes() async throws {
    try await verifyResetKeepsLocalLibrary(.encryptedDataReset)
  }

  private func verifyResetKeepsLocalLibrary(_ reason: CloudZoneDeletionReason) async throws {
    let fixture = try await Fixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let library = try await fixture.persistence.activeLibrary()
    let storeID = try await fixture.persistence.snapshot().activeStore.id
    let store = try await fixture.persistence.libraryForTransition(storeID: storeID)
    let listUpdate = try await library.perform(
      .createList(name: "Reading", systemImage: "book", color: nil), sortedBy: .manual
    )
    let list = try XCTUnwrap(listUpdate.snapshot.lists.first { $0.name == "Reading" })
    let file = fixture.root.appendingPathComponent("download.txt")
    let bytes = Data("keep these bytes".utf8)
    try bytes.write(to: file)
    let added = try await library.perform(.add(content: "keep this snip", origin: .quickEntry,
      source: nil, listID: list.id, attachmentURLs: [file], requestID: UUID(), now: .distantPast
    ), sortedBy: .manual)
    let snip = try XCTUnwrap(added.snapshot.snips.first)
    let attachment = try XCTUnwrap(snip.attachments.first)
    let durable = try XCTUnwrap(added.snapshot.attachmentURLs[attachment.id])
    let key = fixture.namespace.namespaceKey
    try await store.reconcileCloudAttachments(namespaceKey: key,
      metadataZoneName: fixture.descriptor.metadataZone.name,
      metadataOwnerName: fixture.descriptor.metadataZone.ownerName,
      payloadZoneName: fixture.descriptor.payloadZone.name,
      payloadOwnerName: fixture.descriptor.payloadZone.ownerName)
    let stored = try await store.cloudAttachmentStorageSnapshot(namespaceKey: key)
    let publication = try XCTUnwrap(stored.publications.first)
    try await store.commitCloudAttachmentTransitions(namespaceKey: key,
      transitions: [.remoteMetadataAccepted(metadata: publication.metadata,
        metadataIdentity: publication.metadataIdentity, shadowData: Data(), systemFields: Data())])
    let downloaded = try await CacheInstallingAttachment(library: store, namespaceKey: key)
      .prepare(attachmentID: attachment.id, for: .open)
    try FileManager.default.removeItem(at: durable)

    await fixture.server.emitZoneDeletion(fixture.descriptor.metadataZone, reason: reason)
    let result = try await fixture.lifecycle.retrySynchronization()
    XCTAssertEqual(result, .iCloudDataReset)
    let stopped = try await fixture.persistence.snapshot()
    XCTAssertEqual(stopped.activeStore.id, storeID)
    XCTAssertEqual(stopped.activeStore.kind, .localOnly)
    let eventsAtStop = await fixture.records.events()
    XCTAssertFalse(eventsAtStop.contains { if case .sent = $0 { return true }; return false })

    XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.path))
    let editedSnip = try await library.perform(.update(id: snip.id, content: "edited locally",
      attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
    XCTAssertEqual(editedSnip.snapshot.snips.first?.content, "edited locally")
    let editedList = try await library.perform(
      .updateList(id: list.id, name: "Reading later", systemImage: "book"), sortedBy: .manual
    )
    XCTAssertEqual(editedList.snapshot.lists.first { $0.id == list.id }?.name, "Reading later")
    let keptURL = try XCTUnwrap(editedList.snapshot.attachmentURLs[attachment.id])
    XCTAssertEqual(try Data(contentsOf: keptURL), bytes)
    _ = try await library.perform(.update(id: snip.id, content: "edited attachment",
      attachmentURLs: [file], expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)

    let next = try await fixture.lifecycle.synchronize()
    XCTAssertEqual(next, .noChange)
    try await fixture.lifecycle.scheduleAutomaticSync()
    let laterEvents = await fixture.records.events()
    XCTAssertEqual(laterEvents, eventsAtStop)
    let cloud = try await store.cloudFullStorageSnapshot(namespaceKey: key)
    XCTAssertTrue(cloud.readyEntities.isEmpty)
    XCTAssertTrue(cloud.pendingDeletes.isEmpty)
    let attachments = try await store.cloudAttachmentStorageSnapshot(namespaceKey: key)
    XCTAssertTrue(attachments.publications.isEmpty)
  }

  func testRecordedPurgeKeepsTheLibraryOnSignOutOrAccountSwitch() async throws {
    for account: ICloudAccountState in [.noAccount, .available(accountLineage: "account-b")] {
      let fixture = try await Fixture.make()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let library = try await fixture.persistence.activeLibrary()
      _ = try await add("purged data", to: library)
      let storeID = try await fixture.persistence.snapshot().activeStore.id
      let cloud = try await fixture.cloudRecords(for: storeID)
      try await cloud.stage(.fetched(CloudFetchedBatch(id: UUID(), items: [],
        databaseEvents: [.zoneDeleted(fixture.descriptor.metadataZone, reason: .purged)],
        engineState: nil)), outbound: nil)
      await fixture.account.set(account)
      let result = try await fixture.lifecycle.synchronize()
      XCTAssertEqual(result, .iCloudDataReset)
      let writable = try await add("after reset", to: library)
      XCTAssertEqual(Set(writable.snapshot.snips.map(\.content)), ["after reset", "purged data"])
      let events = await fixture.records.events()
      XCTAssertTrue(events.isEmpty)
    }
  }

  func testMissingControlWhileSignedOutLeavesSyncOffOnReturn() async throws {
    let fixture = try await Fixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let library = try await fixture.persistence.activeLibrary()
    _ = try await add("keep after sign-out and reset", to: library)
    await fixture.account.set(.noAccount)
    let stopped = try await fixture.lifecycle.synchronize()
    XCTAssertEqual(stopped, .iCloudSignedOut)

    await fixture.control.removeControl()
    await fixture.account.set(.available(accountLineage: "account-a"))
    do {
      _ = try await fixture.lifecycle.enableICloudSync()
      XCTFail("Setup should report the reset before uploading")
    } catch let error as CloudSyncIssueError {
      XCTAssertEqual(error.issue, .iCloudDataReset)
    }
    let storage = try await fixture.persistence.snapshot()
    XCTAssertTrue(storage.keptAfterCloudReset)
    let background = try await fixture.lifecycle.synchronize()
    XCTAssertEqual(background, .noChange)
    let snapshot = try await add("still writable", to: library)
    XCTAssertEqual(Set(snapshot.snapshot.snips.map(\.content)),
      ["keep after sign-out and reset", "still writable"])
    let recordEvents = await fixture.records.events()
    XCTAssertTrue(recordEvents.isEmpty)
    let control = await fixture.server.controlDescriptor()
    XCTAssertNil(control)
  }

  func testSignedOutLibraryThatReturnsToAnotherGenerationJoinsItOnTheNextEnable() async throws {
    let fixture = try await Fixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let library = try await fixture.persistence.activeLibrary()
    _ = try await add("kept through sign-out", to: library)
    await fixture.account.set(.noAccount)
    let stopped = try await fixture.lifecycle.synchronize()
    XCTAssertEqual(stopped, .iCloudSignedOut)

    // While this device was signed out, another device reset iCloud and turned sync on again.
    let next = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let nextNamespace = next.namespace(cloudScope: "private", accountLineage: "account-a")
    await fixture.control.seedControl(next)
    let inbox = try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: next.metadataZone)
    _ = try await fixture.server.send(
      CloudOutboundBatch(operations: [.save(inbox)], zonesToSave: next.zones), failures: [:]
    )
    await fixture.account.set(.available(accountLineage: "account-a"))
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: fixture.root, sourceLibrary: library,
      syncModeStore: SnipSyncModeStore(fixture.persistence),
      cloudScope: "private", accountLineage: "account-a", accountStateSource: fixture.account,
      ownerName: "owner", controlTransport: fixture.control,
      makeRecordTransport: { [server = fixture.server] in
        FakeCloudRecordTransport(server: server, namespace: $0.namespace)
      },
      makeDescriptor: {
        XCTFail("The kept library must join the current generation")
        return next
      }
    )
    do {
      _ = try await lifecycle.enableICloudSync()
      XCTFail("Setup should report the reset before joining another generation")
    } catch let error as CloudSyncIssueError {
      XCTAssertEqual(error.issue, .iCloudDataReset)
    }
    let kept = try await fixture.persistence.snapshot()
    XCTAssertTrue(kept.keptAfterCloudReset)
    let stillLocal = try await add("still writable", to: library)
    XCTAssertEqual(Set(stillLocal.snapshot.snips.map(\.content)), ["kept through sign-out", "still writable"])

    let enabled = try await lifecycle.enableICloudSync()
    XCTAssertEqual(enabled, .enabled)
    let active = try await fixture.persistence.snapshot().activeStore
    XCTAssertEqual(active.namespace, nextNamespace.binding)
    _ = try await lifecycle.retrySynchronization()
    let uploaded = await fixture.server.storedTextValues()
    XCTAssertTrue(Set(uploaded).isSuperset(of: ["kept through sign-out", "still writable"]))
  }

  func testAccountChangeKeepsAStoreAwaitingACloudZone() async throws {
    let fixture = try await Fixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let library = try await fixture.persistence.activeLibrary()
    _ = try await add("keep even with a missing zone", to: library)
    _ = try await fixture.lifecycle.retrySynchronization()
    let storeID = try await fixture.persistence.snapshot().activeStore.id
    let store = try await fixture.persistence.libraryForTransition(storeID: storeID)
    let cloud = CloudFullSyncPersistence(library: store, namespace: fixture.namespace,
      dataZone: fixture.descriptor.metadataZone, payloadZone: fixture.descriptor.payloadZone)
    let missing = CloudFetchedBatch(id: UUID(), items: [],
      zoneEvents: [.failed(fixture.descriptor.metadataZone, .zoneMissing)], engineState: nil)
    try await cloud.stage(.fetched(missing), outbound: nil)
    try await cloud.applyStaged(missing.id)
    let enrollment = try await store.cloudFullStorageSnapshot(namespaceKey: fixture.namespace.namespaceKey)
    XCTAssertEqual(enrollment.namespaceState.phase, .blocked)

    await fixture.account.set(.noAccount)
    let result = try await fixture.lifecycle.synchronize()
    XCTAssertEqual(result, .iCloudSignedOut)
    let edit = try await add("local edit", to: library)
    XCTAssertEqual(Set(edit.snapshot.snips.map(\.content)), ["keep even with a missing zone", "local edit"])

    await fixture.account.set(.available(accountLineage: "account-a"))
    do {
      _ = try await fixture.lifecycle.enableICloudSync()
      XCTFail("A blocked collection must leave the local library writable")
    } catch CloudCollectionError.syncNeedsAttention {}
    let afterEnable = try await add("still local", to: library)
    XCTAssertEqual(afterEnable.snapshot.snips.count, 3)
  }

  func testLegacyManifestKeepsBothStoresAndIgnoresRetiredFields() async throws {
    for swapped in [false, true] {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let persistence = try SwiftDataSyncModePersistence(rootURL: root)
      let replacement = try await persistence.snapshot().activeStore
      let replacementLibrary = try await persistence.activeLibrary()
      if swapped { _ = try await add("edited after isolation", to: replacementLibrary) }
      let binding = CloudCollectionDescriptor.fresh(ownerName: "owner")
        .namespace(cloudScope: "private", accountLineage: "account-a").binding
      try await persistence.seedEmptyActiveStore(namespace: binding)
      let cache = try await persistence.snapshot().activeStore
      let cacheLibrary = try await persistence.libraryForTransition(storeID: cache.id)
      _ = try await add("old account cache", to: cacheLibrary)
      if swapped {
        try LegacySyncModeFixture.markReadOnly(storeDirectory: await persistence.storeURL(cache))
      }

      let activation = root.appendingPathComponent("activation.json")
      let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: activation))
      var manifest = try XCTUnwrap(raw as? [String: Any])
      var stores = try XCTUnwrap(manifest["stores"] as? [[String: Any]])
      for index in stores.indices {
        let id = stores[index]["id"] as? String
        if id == replacement.id.uuidString { stores[index]["lifecycle"] = swapped ? "ready" : "creating" }
        if id == cache.id.uuidString {
          stores[index]["lifecycle"] = swapped ? "isolated" : "ready"
        }
      }
      manifest["stores"] = stores
      manifest["activeStoreID"] = (swapped ? replacement : cache).id.uuidString
      manifest["accountIsolation"] = [
        "id": UUID().uuidString, "storeID": cache.id.uuidString,
        "replacementStoreID": replacement.id.uuidString,
        "resolution": "keepingLocalCopy", "retiredKey": true,
      ]
      manifest["attentionReason"] = "accountSignedOut"
      manifest["writeReservation"] = ["retired": true]
      try JSONSerialization.data(withJSONObject: manifest).write(to: activation)

      let reopened = try SwiftDataSyncModePersistence(rootURL: root)
      let active = try await reopened.snapshot().activeStore
      XCTAssertEqual(active.kind, .localOnly)
      XCTAssertEqual(active.quarantinedNamespace, binding)
      XCTAssertEqual(active.syncProtocol, .fullRecordV1)
      let library = try await reopened.activeLibrary()
      let edited = try await add("new local edit", to: library)
      var expected: Set<String> = ["old account cache", "new local edit"]
      if swapped { expected.insert("edited after isolation") }
      XCTAssertEqual(Set(edited.snapshot.snips.map(\.content)), expected)
      let upgradedJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: activation))
      XCTAssertNil((upgradedJSON as? [String: Any])?["accountIsolation"])
    }
  }

  private func add(_ text: String, to library: any SnipLibrary, files: [URL] = []) async throws
    -> SnipLibraryUpdate
  {
    try await library.perform(.add(content: text, origin: .quickEntry, source: nil,
      listID: SnipList.inboxID, attachmentURLs: files, requestID: UUID(), now: Date()), sortedBy: .manual)
  }

  private struct Fixture {
    let root: URL
    let persistence: SwiftDataSyncModePersistence
    let namespace: CloudSyncNamespace
    let descriptor: CloudCollectionDescriptor
    let server: FakeCloudServer
    let control: FakeCloudControlTransport
    let records: FakeCloudRecordTransport
    let account: Account
    let lifecycle: SnipSnapICloudSyncLifecycle

    func cloudRecords(for storeID: UUID) async throws -> CloudFullSyncPersistence {
      let source = try await persistence.libraryForTransition(storeID: storeID)
      return CloudFullSyncPersistence(library: source, namespace: namespace,
        dataZone: descriptor.metadataZone, payloadZone: descriptor.payloadZone)
    }

    func copyAfterRefresh() async throws -> ICloudSyncModeStatus {
      let mode = ICloudSyncModeCoordinator(persistence: persistence, namespace: namespace,
        textZone: descriptor.metadataZone, payloadZone: descriptor.payloadZone,
        makeTransport: { records }, accountStateSource: account)
      return try await mode.optOut(.refreshed(namespace))
    }

    static func make(
      onRead: @escaping @Sendable (Account) async -> Void = { _ in },
      onResult: @escaping @Sendable (SnipSnapCloudSyncResult) -> Void = { _ in }
    ) async throws -> Fixture {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let account = Account()
      let persistence = try SwiftDataSyncModePersistence(rootURL: root, readHook: { await onRead(account) })
      let descriptor = CloudCollectionDescriptor.fresh(ownerName: "owner")
      let namespace = descriptor.namespace(cloudScope: "private", accountLineage: "account-a")
      let server = FakeCloudServer()
      let control = FakeCloudControlTransport(server: server)
      await control.seedControl(descriptor)
      let inbox = try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: descriptor.metadataZone)
      _ = try await server.send(CloudOutboundBatch(operations: [.save(inbox)]), failures: [:])
      try await persistence.seedEmptyActiveStore(namespace: namespace.binding)
      let source = try await persistence.activeLibrary()
      try Data("1".utf8).write(to: persistence.initialImportMarkerURL)
      let records = FakeCloudRecordTransport(server: server, namespace: namespace)
      let lifecycle = SnipSnapICloudSyncLifecycle(
        rootURL: root, sourceLibrary: source, syncModeStore: SnipSyncModeStore(persistence),
        cloudScope: "private", accountLineage: "account-a", accountStateSource: account,
        ownerName: "owner", controlTransport: control,
        makeRecordTransport: { _ in records }, makeDescriptor: { descriptor }, automaticResultHandler: onResult
      )
      return Fixture(root: root, persistence: persistence, namespace: namespace,
        descriptor: descriptor, server: server, control: control,
        records: records, account: account, lifecycle: lifecycle)
    }
  }

  private actor Account: ICloudAccountStateSource {
    private var state: ICloudAccountState = .available(accountLineage: "account-a")
    private(set) var lookups = 0
    func currentAccountState() -> ICloudAccountState {
      lookups += 1
      return state
    }
    func set(_ state: ICloudAccountState) { self.state = state }
  }
}
