import Foundation
import SnipSnapCore
import SnipSnapPersistence
import Synchronization
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// Deleting a snip whose file is only in iCloud: the delete waits until Undo ends.
/// The peer never downloads the file unless a test says so.
extension CloudAttachmentTransferTests {
  struct Deletion {
    let session: SavedSnipsSession
    let token = UUID()

    func undo() async throws {
      _ = try await session.restoreDeletion(token: token, sortedBy: .manual)
    }
  }

  func startDelete(
    on client: AttachmentClient, ids: Set<UUID>? = nil, library: (any SnipLibrary)? = nil
  ) async throws -> Deletion {
    let deletion = Deletion(session: SavedSnipsSession(library: library ?? client.library))
    _ = try await deletion.session.delete(
      ids: ids ?? [client.snipID], token: deletion.token, sortedBy: .manual)
    return deletion
  }

  private func addSnip(_ content: String, file: URL? = nil, to client: AttachmentClient) async throws -> UUID {
    let result = try await client.library.perform(.add(
      content: content, origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
      attachmentURLs: file.map { [$0] } ?? [], requestID: UUID(), now: Date()
    ), sortedBy: .manual)
    guard case .add(.added(let id)) = result.outcome else { throw SnipLibraryError.snipNotFound }
    return id
  }

  private func texts(on client: AttachmentClient) async throws -> [String] {
    try await client.library.checkedSnapshot(sortedBy: .manual).snips.map(\.content).sorted()
  }

  func assertDeletedEverywhere(
    _ clients: [AttachmentClient], file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    for client in clients {
      let remaining = try await texts(on: client)
      XCTAssertEqual(remaining, [], file: file, line: line)
    }
    for zone in [Self.dataZone, Self.payloadZone] {
      let types = await clients[0].server.storedRecordTypes(in: zone)
      XCTAssertFalse(types.contains("Snip"), file: file, line: line)
      XCTAssertFalse(types.contains(CloudAttachmentRecordCodec.metadataRecordType), file: file, line: line)
      XCTAssertFalse(types.contains(CloudAttachmentRecordCodec.payloadRecordType), file: file, line: line)
    }
  }

  private func assertNothingDeleted(
    _ client: AttachmentClient, file: StaticString = #filePath, line: UInt = #line
  ) async {
    let deletions = await client.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0, "iCloud got no delete", file: file, line: line)
  }

  // MARK: Undo

  func testUndoKeepsAFileThatWasNeverDownloaded() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let before = try await snapshot(creator.library, creator.namespace).publications.map(\.metadata)

    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)
    await assertNothingDeleted(peer)
    try await deletion.undo()
    for client in [peer, creator, peer, creator] { try await settle(client) }

    try await assertOneFileEverywhere([peer, creator], "never downloaded")
    let after = try await snapshot(creator.library, creator.namespace).publications.map(\.metadata)
    XCTAssertEqual(after, before, "The file keeps its identity and doesn't upload again")
  }

  func testUndoKeepsAFileWhoseDownloadIsDamaged() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await assertFileOpens(on: peer, "downloaded")
    let downloaded = try await peer.library.checkedSnapshot(sortedBy: .manual)
    try Data("damaged  payload".utf8).write(to: XCTUnwrap(downloaded.attachmentURLs.values.first))

    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)
    await assertNothingDeleted(peer)
    try await deletion.undo()
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertOneFileEverywhere([peer, creator], "damaged download")
  }

  func testRetryUndoStillKeepsTheFile() async throws {
    let (creator, original) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let fails = Mutex(false)
    let library = try SwiftDataSnipLibrary(
      storeURL: original.storeURL, attachmentCacheRootURL: original.cacheRoot,
      afterMutationBeforeSave: { if fails.withLock({ $0 }) { throw SnipLibraryError.storeUnavailable } })
    let peer = attachmentClient(
      root: original.root, storeURL: original.storeURL, cacheRoot: original.cacheRoot, library: library,
      namespace: original.namespace, server: original.server, snipID: original.snipID)

    let deletion = try await startDelete(on: peer)
    fails.withLock { $0 = true }
    do {
      try await deletion.undo()
      XCTFail("The first Undo must fail")
    } catch {}
    fails.withLock { $0 = false }
    try await settle(peer, waits: true)
    await assertNothingDeleted(peer)
    try await deletion.undo()
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertOneFileEverywhere([peer, creator], "retried")
  }

  // MARK: The end of Undo

  func testDismissingUndoSendsTheDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)

    let wasWaiting = await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)
    XCTAssertTrue(wasWaiting, "The caller must start a sync")
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertDeletedEverywhere([peer, creator])
  }

  func testAnotherChangeSendsTheDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)

    _ = try await deletion.session.perform(
      .createList(name: "Later", systemImage: "folder", color: nil), sortedBy: .manual)
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertDeletedEverywhere([peer, creator])
  }

  func testASecondDeleteSendsTheFirst() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let other = try await addSnip("Text only", to: peer)
    try await settle(peer)
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)

    _ = try await deletion.session.delete(ids: [other], token: UUID(), sortedBy: .manual)
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertDeletedEverywhere([peer, creator])
  }

  func testShowingAnotherLibrarySendsTheDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)

    let next = try SwiftDataSnipLibrary(storeURL: creator.root.appendingPathComponent("next/store"))
    await deletion.session.replaceLibrary(next, recoveryScope: nil, sortedBy: .manual)
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertDeletedEverywhere([peer, creator])
  }

  func testAnUndoTheAppNoLongerOffersSendsTheDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)

    let wasWaiting = await deletion.session.stopHoldingDeletion(token: deletion.token)
    XCTAssertTrue(wasWaiting)
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertDeletedEverywhere([peer, creator])
  }

  func testRelaunchingSendsTheDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    _ = try await startDelete(on: peer)
    try await settle(peer, waits: true)

    let relaunched = try reopened(peer)
    for client in [relaunched, creator, relaunched] { try await settle(client) }

    try await assertDeletedEverywhere([relaunched, creator])
  }

  // MARK: Other work

  func testASnipWithNoMissingFileDeletedInTheSameStepDoesNotWait() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let other = try await addSnip("Text only", to: peer)
    for client in [peer, creator] { try await settle(client) }

    let deletion = try await startDelete(on: peer, ids: [peer.snipID, other])
    try await settle(peer, waits: true)
    try await settle(creator)
    let remaining = try await texts(on: creator)
    XCTAssertEqual(remaining, ["attachment fixture"], "Only the snip with the missing file waits")

    try await deletion.undo()
    for client in [peer, creator, peer, creator] { try await settle(client) }
    for client in [peer, creator] {
      let restored = try await texts(on: client)
      XCTAssertEqual(restored, ["Text only", "attachment fixture"])
      let contents = try await openedFiles(on: client)
      XCTAssertEqual(contents, [Data("original payload".utf8)])
    }
  }

  func testAWaitingDeleteBlocksNothingElse() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let edited = try await addSnip("Before the edit", to: peer)
    let deleted = try await addSnip("Deleted elsewhere in the app", to: peer)
    for client in [peer, creator] { try await settle(client) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)

    // Changes from outside the session, such as a share import, don't end its Undo.
    let source = creator.root.appendingPathComponent("new.txt")
    try Data("new payload".utf8).write(to: source)
    _ = try await addSnip("Added while waiting", file: source, to: peer)
    try await editText(ofSnip: edited, to: "After the edit", in: peer.library)
    _ = try await peer.library.perform(.delete(ids: [deleted]), sortedBy: .manual)
    try await settle(peer, waits: true)
    try await settle(creator)

    let received = try await texts(on: creator)
    XCTAssertEqual(received, ["Added while waiting", "After the edit", "attachment fixture"])
    let contents = try await openedFiles(on: creator)
    XCTAssertEqual(Set(contents), [Data("original payload".utf8), Data("new payload".utf8)])
    try await deletion.undo()
    for client in [peer, creator, peer, creator] { try await settle(client) }
    for client in [peer, creator] {
      let kept = try await openedFiles(on: client)
      XCTAssertEqual(Set(kept), [Data("original payload".utf8), Data("new payload".utf8)])
    }
  }

  func testADeleteDoesNotWaitWhenEveryFileIsHere() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await assertFileOpens(on: peer, "downloaded")

    _ = try await startDelete(on: peer)
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertDeletedEverywhere([peer, creator])
  }

  // MARK: Another device

  func testAnotherDevicesEditWinsWhileTheDeleteWaits() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)
    try await editText(ofSnip: creator.snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)
    try await settle(peer)

    let back = try await texts(on: peer)
    XCTAssertEqual(back, ["typed elsewhere"])
    await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertOneFileEverywhere([peer, creator], "edited elsewhere")
    let kept = try await texts(on: creator)
    XCTAssertEqual(kept, ["typed elsewhere"])
  }

  func testUndoAfterAnotherDevicesEditKeepsTheEditAndTheFile() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)
    try await editText(ofSnip: creator.snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)
    try await settle(peer)

    try await deletion.undo()
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertOneFileEverywhere([peer, creator], "edited elsewhere, then undone")
    let kept = try await texts(on: creator)
    XCTAssertEqual(kept, ["typed elsewhere"])
  }

  /// The other device removed the file from iCloud, so only the snip can come back.
  func testUndoAfterAnotherDeviceDeletedTheSnipTooBringsBackTheSnip() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)
    _ = try await creator.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await settle(creator)
    try await settle(peer)

    try await deletion.undo()
    for client in [peer, creator, peer, creator] { try await settle(client) }

    for client in [peer, creator] {
      let kept = try await texts(on: client)
      XCTAssertEqual(kept, ["attachment fixture"])
    }
  }

  // MARK: A damaged record

  /// Reads the snip's record again from iCloud, which brings back a snip deleted here.
  private func recoverDamagedRecord(on client: AttachmentClient) async throws {
    try await client.sync.prepareManualRetry()
    try await settle(client)
  }

  private func assertOriginalSnipEverywhere(
    _ clients: [AttachmentClient], _ label: String, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    for client in clients {
      let snips = try await client.library.checkedSnapshot(sortedBy: .manual).snips
      XCTAssertEqual(snips.map(\.id), [client.snipID], label, file: file, line: line)
    }
    try await assertOneFileEverywhere(clients, label, file: file, line: line)
  }

  func testUndoBeforeADamagedRecordRecoversKeepsTheFile() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)
    try await damageAcceptedSnip(of: peer)
    let planned = try await peer.store.pendingChanges()
    XCTAssertEqual(planned.operations.map(\.id), [])

    try await deletion.undo()
    try await recoverDamagedRecord(on: peer)
    for client in [creator, peer, creator] { try await settle(client) }

    try await assertOriginalSnipEverywhere([peer, creator], "undone, then recovered")
  }

  func testUndoAfterADamagedRecordRecoversKeepsTheFile() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)
    try await damageAcceptedSnip(of: peer)

    try await recoverDamagedRecord(on: peer)
    try await deletion.undo()
    for client in [peer, creator, peer, creator] { try await settle(client) }

    try await assertOriginalSnipEverywhere([peer, creator], "recovered, then undone")
  }

  /// As for any queued delete, recovering the record brings the snip back. It must have its file.
  func testUndoEndingBeforeADamagedRecordRecoversKeepsTheSnipWhole() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)
    try await damageAcceptedSnip(of: peer)

    await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)
    let planned = try await peer.store.pendingChanges()
    XCTAssertEqual(planned.operations.map(\.id), [])
    try await recoverDamagedRecord(on: peer)
    for client in [creator, peer, creator] { try await settle(client) }

    try await assertOriginalSnipEverywhere([peer, creator], "Undo ended, then recovered")
  }

  // MARK: Sync mode

  func testTurningSyncOffSendsTheDelete() async throws {
    let creator = try await makeAttachmentClient(fileNames: ["original"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let (lifecycle, _, library, _) = try await syncModeMissingItsFile(creator)
    _ = try await startDelete(on: creator, library: library)
    _ = try await lifecycle.retrySynchronization()
    await assertNothingDeleted(creator)
    try await lifecycle.disableICloudSync(.refreshThenCopy)
    try await settle(creator)

    try await assertDeletedEverywhere([creator])
    let local = try await lifecycle.activeLibrary().library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(local.snips, [])
  }

  /// Sync stays on and Undo is still offered, so the delete must go on waiting.
  func testFailingToTurnSyncOffKeepsTheDeleteWaiting() async throws {
    let creator = try await makeAttachmentClient(fileNames: ["original"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let (lifecycle, transport, library, file) = try await syncModeMissingItsFile(creator)
    let deletion = try await startDelete(on: creator, library: library)
    await transport.base.failNextFetch()
    do {
      try await lifecycle.disableICloudSync(.refreshThenCopy)
      XCTFail("Sync can't turn off this way without iCloud")
    } catch CloudTransportError.fetchFailed {}

    _ = try await lifecycle.retrySynchronization()
    await assertNothingDeleted(creator)
    try await deletion.undo()
    // Sync can't read a local file that's missing, so put it back.
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("original payload".utf8).write(to: file)
    _ = try await lifecycle.retrySynchronization()
    await assertNothingDeleted(creator)
    let restored = try await library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(restored.snips.map(\.id), [creator.snipID])
    XCTAssertEqual(restored.snips.first?.attachments.count, 1)
  }

  /// The sync engine keeps work it couldn't send, so the delete has to be taken back from it.
  func testFailingToSendTheDeleteWhileTurningSyncOffTakesItBack() async throws {
    let creator = try await makeAttachmentClient(fileNames: ["original"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let (lifecycle, transport, library, _) = try await syncModeMissingItsFile(creator)
    _ = try await startDelete(on: creator, library: library)
    await transport.base.failNextSend()
    do {
      try await lifecycle.disableICloudSync(.refreshThenCopy)
      XCTFail("Sync can't turn off this way when the delete can't be sent")
    } catch CloudTransportError.sendFailed {}

    let queued = await transport.queued
    XCTAssertEqual(queued.map(\.id), [], "The engine has no delete left to send")
    await assertNothingDeleted(creator)
  }

  /// Turning sync off fails whenever something couldn't be fetched, so the delete mustn't go first.
  func testAFailedFetchOfAnotherRecordKeepsTheDeleteWaiting() async throws {
    let creator = try await makeAttachmentClient(fileNames: ["original"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let (lifecycle, transport, library, _) = try await syncModeMissingItsFile(creator)
    _ = try await startDelete(on: creator, library: library)
    await transport.base.failNextFetchedItem(
      CloudRecordID(zone: Self.dataZone, name: "another record"), failure: .attachmentUnavailable)
    do {
      try await lifecycle.disableICloudSync(.refreshThenCopy)
      XCTFail("Sync can't turn off this way after a failed fetch")
    } catch is CloudSyncIssueError {}

    await assertNothingDeleted(creator)
  }

  /// An unsettled review stops sync from turning off, so Undo stays and the delete mustn't go.
  func testAnotherSnipsReviewKeepsTheDeleteWaiting() async throws {
    let creator = try await makeAttachmentClient(fileNames: ["original"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let (lifecycle, _, library, _) = try await syncModeMissingItsFile(creator)
    let deletion = try await startDelete(on: creator, library: library)
    let added = try await library.perform(.add(
      content: "base", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
      attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
    let reviewed = try XCTUnwrap(added.snapshot.snips.first)
    _ = try await lifecycle.retrySynchronization()
    try await settle(creator)
    for (device, edit) in [(library, "edit here"), (creator.library, "edit there")] as [(any SnipLibrary, String)] {
      _ = try await device.perform(.update(
        id: reviewed.id, content: edit, attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()
      ), sortedBy: .manual)
    }
    try await settle(creator)

    do {
      try await lifecycle.disableICloudSync(.refreshThenCopy)
      XCTFail("Sync can't turn off with an unsettled review")
    } catch CloudSyncRetryableError.itemFailure {}

    await assertNothingDeleted(creator)
    try await deletion.undo()
    let restored = try await library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(restored.snips.first { $0.id == creator.snipID }?.attachments.count, 1)
  }

  /// Turns sync on for a device that has the creator's snip, then leaves its file only in iCloud.
  private func syncModeMissingItsFile(_ creator: AttachmentClient) async throws -> (
    lifecycle: SnipSnapICloudSyncLifecycle, transport: QueueingTransport, library: any SnipLibrary,
    file: URL
  ) {
    try await settle(creator)
    let namespace = creator.namespace
    let server = creator.server
    let collection = CloudCollectionDescriptor(
      generation: namespace.generation, metadataZone: Self.dataZone, payloadZone: Self.payloadZone)
    await server.seedControl(collection)
    let transport = QueueingTransport(base: FakeCloudRecordTransport(
      server: server, namespace: namespace, automaticallyFetchedZones: [Self.dataZone]))
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: creator.root.appendingPathComponent("mode"),
      attachmentCacheRootURL: creator.root.appendingPathComponent("mode-cache"),
      sourceLibrary: try JSONSnipLibrary(fileURL: creator.root.appendingPathComponent("source.json")),
      syncModeStore: nil, cloudScope: namespace.cloudScope, accountLineage: namespace.accountLineage,
      ownerName: Self.dataZone.ownerName, controlTransport: FakeCloudControlTransport(server: server),
      makeRecordTransport: { _ in transport }, makeDescriptor: { collection })
    try await lifecycle.enableICloudSync()
    _ = try await lifecycle.retrySynchronization()
    let library = try await lifecycle.activeLibrary().library
    let received = try await library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(received.snips.map(\.id), [creator.snipID])
    // Turning sync on downloads the file.
    let file = try XCTUnwrap(received.attachmentURLs.values.first)
    try FileManager.default.removeItem(at: file)
    return (lifecycle, transport, library, file)
  }

  /// A plan made as soon as the delete is saved must already leave it out.
  func testTheDeleteIsHeldBeforeItIsSaved() async throws {
    let (creator, original) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let held = HeldCloudDeletes()
    let store = SnipLibraryStore(url: original.storeURL.appendingPathExtension("lock"))
    let heldAtSave = Mutex<Set<UUID>?>(nil)
    let library = try SwiftDataSnipLibrary(
      storeURL: original.storeURL, attachmentCacheRootURL: original.cacheRoot, heldDeletes: held,
      afterMutationBeforeSave: { heldAtSave.withLock { $0 = held.snipIDs(in: store) } })

    _ = try await startDelete(on: original, library: library)

    XCTAssertEqual(heldAtSave.withLock { $0 }, [original.snipID])
    let elsewhere = SnipLibraryStore(url: creator.root.appendingPathComponent("another store"))
    XCTAssertEqual(held.snipIDs(in: elsewhere), [], "Another library's deletes don't wait")
  }

  /// The app and sync open the active library separately, so the delete must wait for both.
  func testTheDeleteWaitsWhenSyncOpensTheLibraryItself() async throws {
    let (creator, _) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let persistence = try SwiftDataSyncModePersistence(
      rootURL: creator.root.appendingPathComponent("mode"),
      attachmentCacheRootURL: creator.root.appendingPathComponent("mode-cache"))
    try await persistence.seedEmptyActiveStore(namespace: creator.namespace.binding)
    let active = try await persistence.snapshot().activeStore
    let storeURL = await persistence.storeFileURL(active)
    func syncClient() async throws -> AttachmentClient {
      attachmentClient(
        root: creator.root, storeURL: storeURL,
        library: try await persistence.libraryForTransition(storeID: active.id),
        namespace: creator.namespace, server: creator.server, snipID: creator.snipID)
    }
    let first = try await syncClient()
    try await first.sync.fetchRemote()

    let deletion = try await startDelete(on: first, library: persistence.lazyActiveLibrary())
    let second = try await syncClient()
    try await settle(second, waits: true)
    await assertNothingDeleted(second)
    try await deletion.undo()
    for client in [second, creator, second] { try await settle(client) }

    for client in [second, creator] {
      let contents = try await openedFiles(on: client)
      XCTAssertEqual(contents, [Data("original payload".utf8)])
    }
  }
}

/// Keeps the last work it was given, as the real sync engine does until it's sent or replaced.
actor QueueingTransport: CloudRecordTransport, CloudAutomaticSyncScheduling {
  let base: FakeCloudRecordTransport
  private(set) var queued: [CloudOutboundOperation] = []

  init(base: FakeCloudRecordTransport) { self.base = base }

  func scheduleAutomaticSync(_ batch: CloudOutboundBatch) { queued = batch.operations }
  func requestFetch() {}
  func checkBeforeDeletes() {}

  func send(_ batch: CloudOutboundBatch) async throws -> CloudSentBatch {
    queued = batch.operations
    let sent = try await base.send(batch)
    queued = []
    return sent
  }

  func start(state: CloudEngineStateEnvelope?) async throws { try await base.start(state: state) }
  func reset() async { await base.reset() }
  func fetch(scope: CloudFetchScope) async throws -> CloudFetchedBatch { try await base.fetch(scope: scope) }
  func confirmApplied(_ batchID: UUID) async throws { try await base.confirmApplied(batchID) }

  func fetchRecord(_ id: CloudRecordID, fields: Set<String>) async throws -> CloudRecordSnapshot? {
    try await base.fetchRecord(id, fields: fields)
  }

  func fetchAsset(
    _ id: CloudRecordID, field: String, destination: CloudAssetDestination
  ) async throws -> CloudAssetReceipt? {
    try await base.fetchAsset(id, field: field, destination: destination)
  }
}
