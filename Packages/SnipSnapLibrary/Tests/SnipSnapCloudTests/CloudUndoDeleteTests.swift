import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

/// Undo keeps a deleted snip on every device (ADR 0023), however far its deletion got.
final class CloudUndoDeleteTests: XCTestCase {
  private let namespace = CloudSyncNamespace(
    cloudScope: "private", accountLineage: "account",
    generation: UUID(uuidString: "cdcdcdcd-cdcd-cdcd-cdcd-cdcdcdcdcdcd")!,
    zones: [CloudZoneID(name: "SnipSnap", ownerName: "owner")]
  )
  private var zone: CloudZoneID { namespace.zones.first! }

  private struct Device {
    let url: URL
    let library: SwiftDataSnipLibrary
    let store: CloudFullSyncPersistence
    let transport: FakeCloudRecordTransport
    let coordinator: CloudFullSyncCoordinator
  }

  private struct Pair {
    let server: FakeCloudServer
    /// Deletes the snip and undoes it.
    let device: Device
    let peer: Device
    let snip: Snip
  }

  private func makeDevice(_ url: URL, server: FakeCloudServer) throws -> Device {
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone)
    let transport = FakeCloudRecordTransport(server: server, namespace: namespace)
    return Device(url: url, library: library, store: store, transport: transport,
      coordinator: CloudFullSyncCoordinator(store: store, transport: transport))
  }

  private func makeSyncedPair() async throws -> Pair {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudUndoDelete-\(UUID().uuidString)")
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let server = FakeCloudServer()
    let writer = FakeCloudRecordTransport(server: server, namespace: namespace)
    try await writer.start(state: nil)
    let sent = try await writer.send(CloudOutboundBatch(operations: [
      .save(try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: zone)),
      .save(try CloudFullRecordCodec.snipDraft(Snip(content: "base", origin: .quickEntry), in: zone)),
    ]))
    try await writer.confirmApplied(sent.id)
    let device = try makeDevice(root.appendingPathComponent("device.store"), server: server)
    let peer = try makeDevice(root.appendingPathComponent("peer.store"), server: server)
    try await device.coordinator.fetchRemote()
    try await peer.coordinator.fetchRemote()
    let received = await snips(device)
    return Pair(server: server, device: device, peer: peer, snip: try XCTUnwrap(received.first))
  }

  private func snips(_ device: Device) async -> [Snip] {
    await device.library.snapshot(sortedBy: .manual).snips
  }

  private func delete(_ snip: Snip, on device: Device) async throws {
    _ = try await device.library.perform(.delete(ids: [snip.id]), sortedBy: .manual)
  }

  private func undoDelete(of snip: Snip, on device: Device) async throws {
    _ = try await device.library.perform(.undoDelete(snips: [snip]), sortedBy: .manual)
  }

  private func edit(_ snip: Snip, to text: String, on device: Device) async throws {
    _ = try await device.library.perform(.update(
      id: snip.id, content: text, attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()
    ), sortedBy: .manual)
  }

  private func pendingDeletes(_ device: Device) async throws -> [UUID] {
    try await device.library.cloudFullStorageSnapshot(namespaceKey: namespace.namespaceKey)
      .pendingDeletes.map(\.reference.domainID)
  }

  private func sync(
    _ device: Device, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    try await device.coordinator.fetchRemote()
    let outcome = try await device.coordinator.sendPendingUntilSettled()
    XCTAssertNil(outcome.issue, file: file, line: line)
    XCTAssertTrue(outcome.settled, file: file, line: line)
  }

  /// Settles both devices, reopens the first, and checks the snip on each and on the server.
  private func assertKept(
    _ pair: Pair, text: String, on device: Device? = nil,
    file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let device = device ?? pair.device
    try await sync(device, file: file, line: line)
    try await sync(pair.peer, file: file, line: line)
    let reopened = try makeDevice(device.url, server: pair.server)
    try await sync(reopened, file: file, line: line)
    for (name, client) in [("device", reopened), ("peer", pair.peer)] {
      let kept = await snips(client)
      XCTAssertEqual(kept.map(\.id), [pair.snip.id], name, file: file, line: line)
      XCTAssertEqual(kept.map(\.content), [text], name, file: file, line: line)
    }
    let serverTexts = await pair.server.storedTextValues()
    XCTAssertEqual(serverTexts, [text], file: file, line: line)
    let pending = try await pendingDeletes(reopened)
    XCTAssertEqual(pending, [], "no deletion stays queued", file: file, line: line)
  }

  func testUndoAndEditAfterTheDeleteWasPlanned() async throws {
    let pair = try await makeSyncedPair()
    try await delete(pair.snip, on: pair.device)
    _ = try await pair.device.store.pendingChanges()
    let queued = try await pendingDeletes(pair.device)
    XCTAssertEqual(queued, [pair.snip.id])
    try await undoDelete(of: pair.snip, on: pair.device)
    try await edit(pair.snip, to: "typed after Undo", on: pair.device)

    let plan = try await pair.device.store.pendingChanges()
    XCTAssertFalse(plan.operations.contains { if case .delete = $0 { true } else { false } })
    _ = try await pair.device.coordinator.sendPendingUntilSettled()

    try await assertKept(pair, text: "typed after Undo")
    let deletions = await pair.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)
  }

  func testUndoWithoutAnEditAfterTheDeleteWasPlanned() async throws {
    let pair = try await makeSyncedPair()
    try await delete(pair.snip, on: pair.device)
    _ = try await pair.device.store.pendingChanges()
    try await undoDelete(of: pair.snip, on: pair.device)

    _ = try await pair.device.coordinator.sendPendingUntilSettled()

    try await assertKept(pair, text: "base")
    let deletions = await pair.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)
  }

  /// Also the state an earlier version leaves behind: a restored snip and its stored deletion.
  func testUndoAndEditWhileOfflineThenReopen() async throws {
    let pair = try await makeSyncedPair()
    let sendOffline = {
      await pair.device.transport.failNextSend()
      do {
        _ = try await pair.device.coordinator.sendPendingUntilSettled()
        XCTFail("Expected the send to fail")
      } catch {}
    }
    try await delete(pair.snip, on: pair.device)
    await sendOffline()
    try await undoDelete(of: pair.snip, on: pair.device)
    try await edit(pair.snip, to: "typed offline", on: pair.device)
    await sendOffline()

    let reopened = try makeDevice(pair.device.url, server: pair.server)
    try await assertKept(pair, text: "typed offline", on: reopened)
    let deletions = await pair.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)
  }

  func testUndoWhileTheDeleteIsInFlight() async throws {
    for edits in [true, false] {
      let pair = try await makeSyncedPair()
      try await delete(pair.snip, on: pair.device)
      await pair.device.transport.pauseNextSend()
      let sending = Task { try await pair.device.coordinator.sendPendingUntilSettled() }
      await pair.device.transport.waitUntilSendPauses()
      try await undoDelete(of: pair.snip, on: pair.device)
      if edits { try await edit(pair.snip, to: "typed in flight", on: pair.device) }
      // Scheduling replans while the deletion is still unanswered.
      _ = try await pair.device.store.pendingChanges()
      await pair.device.transport.resumeSend()
      _ = try await sending.value

      try await assertKept(pair, text: edits ? "typed in flight" : "base")
      let deletions = await pair.server.acceptedDeletionCount()
      XCTAssertEqual(deletions, 1, "iCloud had already accepted the deletion")
    }
  }

  /// The app ends after iCloud accepts the deletion, before or after its result is stored.
  func testUndoThenReopenBeforeTheDeleteResultIsApplied() async throws {
    for storesResult in [true, false] {
      for edits in [true, false] {
        let pair = try await makeSyncedPair()
        try await delete(pair.snip, on: pair.device)
        let outbound = try await pair.device.store.pendingChanges()
        let sent = try await pair.server.send(outbound, failures: [:])
        if storesResult { try await pair.device.store.stage(.sent(sent), outbound: outbound) }
        try await undoDelete(of: pair.snip, on: pair.device)
        if edits { try await edit(pair.snip, to: "typed before quitting", on: pair.device) }

        let reopened = try makeDevice(pair.device.url, server: pair.server)
        try await assertKept(pair, text: edits ? "typed before quitting" : "base", on: reopened)
      }
    }
  }

  func testUndoAfterTheDeleteWasConfirmedUploadsTheSnipAgain() async throws {
    for peerSawDeletion in [true, false] {
      let pair = try await makeSyncedPair()
      try await delete(pair.snip, on: pair.device)
      try await sync(pair.device)
      if peerSawDeletion {
        try await sync(pair.peer)
        let gone = await snips(pair.peer)
        XCTAssertEqual(gone, [])
      }
      try await undoDelete(of: pair.snip, on: pair.device)
      try await edit(pair.snip, to: "typed after Undo", on: pair.device)

      try await assertKept(pair, text: "typed after Undo")
    }
  }

  func testUndoKeepsAnotherDevicesEditToAnotherField() async throws {
    let pair = try await makeSyncedPair()
    try await delete(pair.snip, on: pair.device)
    _ = try await pair.device.store.pendingChanges()
    try await undoDelete(of: pair.snip, on: pair.device)
    _ = try await pair.peer.library.perform(
      .setDone(ids: [pair.snip.id], done: true), sortedBy: .manual)
    try await sync(pair.peer)
    try await edit(pair.snip, to: "typed after Undo", on: pair.device)

    try await assertKept(pair, text: "typed after Undo")
    for client in [pair.device, pair.peer] {
      let kept = await snips(client)
      XCTAssertEqual(kept.map(\.isDone), [true])
    }
  }

  func testDeletingAgainAfterUndoReachesEveryDevice() async throws {
    let pair = try await makeSyncedPair()
    try await delete(pair.snip, on: pair.device)
    _ = try await pair.device.store.pendingChanges()
    try await undoDelete(of: pair.snip, on: pair.device)
    _ = try await pair.device.store.pendingChanges()
    try await delete(pair.snip, on: pair.device)

    try await assertDeleted(pair)
  }

  func testDeleteThatIsNeverUndoneReachesEveryDevice() async throws {
    let pair = try await makeSyncedPair()
    try await delete(pair.snip, on: pair.device)
    _ = try await pair.device.store.pendingChanges()

    try await assertDeleted(pair)
  }

  func testAnotherDevicesLaterDeleteStillAppliesAfterUndo() async throws {
    let pair = try await makeSyncedPair()
    try await delete(pair.snip, on: pair.device)
    _ = try await pair.device.store.pendingChanges()
    try await undoDelete(of: pair.snip, on: pair.device)
    try await sync(pair.device)
    try await sync(pair.peer)
    try await delete(pair.snip, on: pair.peer)
    try await sync(pair.peer)

    try await assertDeleted(pair)
  }

  /// iCloud can't tell this device whose deletion it reports while its own is unanswered, so Undo
  /// keeps the snip.
  func testUndoKeepsASnipThatAnotherDeviceDeletedMeanwhile() async throws {
    let pair = try await makeSyncedPair()
    try await delete(pair.snip, on: pair.device)
    _ = try await pair.device.store.pendingChanges()
    try await undoDelete(of: pair.snip, on: pair.device)
    try await delete(pair.snip, on: pair.peer)
    try await sync(pair.peer)
    try await edit(pair.snip, to: "typed after Undo", on: pair.device)

    try await assertKept(pair, text: "typed after Undo")
  }

  /// Another device's edit of the same text needs a review. Any choice settles the queued deletion.
  func testAReviewAfterUndoSettlesWithoutADeletion() async throws {
    let choices: [(SnipRecoveryChoice, String)] = [
      (.keepCurrent, "typed on the peer"), (.useRecovered, "typed after Undo"),
    ]
    for fetchesFirst in [true, false] {
      for (choice, text) in choices {
        let pair = try await makeSyncedPair()
        try await delete(pair.snip, on: pair.device)
        _ = try await pair.device.store.pendingChanges()
        try await undoDelete(of: pair.snip, on: pair.device)
        try await edit(pair.snip, to: "typed after Undo", on: pair.device)
        try await edit(pair.snip, to: "typed on the peer", on: pair.peer)
        try await sync(pair.peer)

        if fetchesFirst { try await pair.device.coordinator.fetchRemote() }
        let waiting = try await pair.device.coordinator.sendPendingUntilSettled()
        XCTAssertTrue(waiting.settled, "A review waits for the user, not for sync")
        // Only the refused save shows that iCloud still has the snip.
        let queued = try await pendingDeletes(pair.device)
        XCTAssertEqual(queued, fetchesFirst ? [pair.snip.id] : [], "fetchesFirst=\(fetchesFirst)")
        try await resolveReview(choice, on: pair.device)

        try await assertKept(pair, text: text)
        let deletions = await pair.server.acceptedDeletionCount()
        XCTAssertEqual(deletions, 0)
      }
    }
  }

  /// iCloud deletes by ID, so a deletion on its way also removes another device's newer edit. A
  /// fetch can report that edit first, and its review must still work once the snip is gone there.
  func testAReviewFetchedBeforeTheDeleteResultCanStillBeResolved() async throws {
    let choices: [(SnipRecoveryChoice, String)] = [
      (.keepCurrent, "typed on the peer"), (.useRecovered, "typed after Undo"),
    ]
    for (choice, text) in choices {
      let pair = try await makeSyncedPair()
      let id = CloudRecordID.snip(pair.snip.id, in: zone)
      try await delete(pair.snip, on: pair.device)
      let submitted = try await pair.device.store.pendingChanges()
      XCTAssertEqual(submitted.operations.map(\.id), [id])
      try await undoDelete(of: pair.snip, on: pair.device)
      try await edit(pair.snip, to: "typed after Undo", on: pair.device)
      try await edit(pair.snip, to: "typed on the peer", on: pair.peer)
      try await sync(pair.peer)
      try await pair.device.coordinator.fetchRemote()
      let queued = try await pendingDeletes(pair.device)
      XCTAssertEqual(queued, [pair.snip.id], "The deletion can still arrive")

      let held = await pair.server.fullSnapshot(for: id)
      let removed = try await pair.server.send(
        CloudOutboundBatch(operations: [.delete(id, base: held?.shadow)]), failures: [:])
      XCTAssertEqual(removed.items, [.deleted(id)])
      let answer = CloudSentBatch(
        id: removed.id, items: removed.items, engineState: try await pair.device.store.loadEngineState())
      try await pair.device.store.stage(.sent(answer), outbound: submitted)
      try await pair.device.store.applyStaged(answer.id)

      let reopened = try makeDevice(pair.device.url, server: pair.server)
      try await resolveReview(choice, on: reopened)
      try await assertKept(pair, text: text, on: reopened)
    }
  }

  /// The snip comes back on the device that deleted it once the review is resolved.
  func testAReviewFetchedAfterUndoKeepsASnipThatAnotherDeviceDeletes() async throws {
    let choices: [(SnipRecoveryChoice, String)] = [
      (.keepCurrent, "typed on the peer"), (.useRecovered, "typed after Undo"),
    ]
    for (choice, text) in choices {
      let pair = try await makeSyncedPair()
      try await delete(pair.snip, on: pair.device)
      _ = try await pair.device.store.pendingChanges()
      try await undoDelete(of: pair.snip, on: pair.device)
      try await edit(pair.snip, to: "typed after Undo", on: pair.device)
      try await edit(pair.snip, to: "typed on the peer", on: pair.peer)
      try await sync(pair.peer)
      try await pair.device.coordinator.fetchRemote()

      try await delete(pair.snip, on: pair.peer)
      try await sync(pair.peer)
      let deleted = await snips(pair.peer)
      XCTAssertEqual(deleted, [])
      try await sync(pair.device)
      try await resolveReview(choice, on: pair.device)

      try await assertKept(pair, text: text)
    }
  }

  func testDeletingAgainDuringAReviewKeepsAnotherDevicesEdit() async throws {
    let pair = try await makeSyncedPair()
    try await delete(pair.snip, on: pair.device)
    _ = try await pair.device.store.pendingChanges()
    try await undoDelete(of: pair.snip, on: pair.device)
    try await edit(pair.snip, to: "typed after Undo", on: pair.device)
    try await edit(pair.snip, to: "typed on the peer", on: pair.peer)
    try await sync(pair.peer)
    try await pair.device.coordinator.fetchRemote()
    let merged = await snips(pair.device)
    let current = try XCTUnwrap(merged.first)

    try await delete(current, on: pair.device)
    try await sync(pair.device)
    let reopened = try makeDevice(pair.device.url, server: pair.server)
    try await sync(reopened)
    try await sync(pair.peer)
    let kept = await snips(pair.peer)
    XCTAssertEqual(kept.map(\.content), ["typed on the peer"])
    let serverTexts = await pair.server.storedTextValues()
    XCTAssertEqual(serverTexts, ["typed on the peer"])
    let deletions = await pair.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)

    // Undoing the second deletion brings the snip back for its review.
    try await undoDelete(of: current, on: reopened)
    try await resolveReview(.useRecovered, on: reopened)
    try await assertKept(pair, text: "typed after Undo", on: reopened)
  }

  private func resolveReview(_ choice: SnipRecoveryChoice, on device: Device) async throws {
    let scope = SnipRecoveryScope(rawValue: namespace.namespaceKey.rawValue)
    let reviews = try await device.library.recoverySnapshot(in: scope).pendingSnips
    XCTAssertEqual(reviews.map(\.recovered.content), ["typed after Undo"])
    _ = try await device.library.resolveRecovery(
      XCTUnwrap(reviews.first).id, in: scope, choice: choice)
  }

  /// A failed read holds the restored snip back. Its queued deletion must not cause more sends.
  func testARestoredSnipHeldByAFailedReadSendsNothingUntilItIsRead() async throws {
    let pair = try await makeSyncedPair()
    try await delete(pair.snip, on: pair.device)
    _ = try await pair.device.store.pendingChanges()
    try await undoDelete(of: pair.snip, on: pair.device)
    try await edit(pair.snip, to: "typed after Undo", on: pair.device)
    _ = try await pair.peer.library.perform(
      .setDone(ids: [pair.snip.id], done: true), sortedBy: .manual)
    try await sync(pair.peer)

    await pair.device.transport.failNextFetchedItem(
      .snip(pair.snip.id, in: zone), failure: .networkUnavailable)
    try await pair.device.coordinator.fetchRemote()
    for _ in 0..<2 {
      let plan = try await pair.device.store.pendingChanges()
      XCTAssertEqual(plan.operations.map(\.id), [])
    }
    try await assertKept(pair, text: "typed after Undo")
    let deletions = await pair.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)
  }

  /// An earlier version stored another device's edit as accepted without merging it here.
  func testAFetchStoredByAnEarlierVersionKeepsAnotherDevicesEdit() async throws {
    let pair = try await makeSyncedPair()
    try await delete(pair.snip, on: pair.device)
    _ = try await pair.device.store.pendingChanges()
    try await undoDelete(of: pair.snip, on: pair.device)
    _ = try await pair.peer.library.perform(
      .setDone(ids: [pair.snip.id], done: true), sortedBy: .manual)
    try await sync(pair.peer)

    try await pair.device.store.stage(.fetched(try await pair.device.transport.fetch(scope: .all)))
    let staged = try await pair.device.store.stagedBatches()
    let batch = try XCTUnwrap(staged.first)
    XCTAssertTrue(batch.items.contains { $0.accepted.reference.domainID == pair.snip.id })
    try await pair.device.library.replaceStagedCloudFullBatch(CloudFullBatchCommit(
      namespaceKey: batch.namespaceKey, batchID: batch.batchID,
      expectedEngineState: batch.expectedEngineState, nextEngineState: batch.nextEngineState,
      nextEnrollment: batch.nextEnrollment, expectedNamespaceRevision: batch.expectedNamespaceRevision,
      nextNamespaceState: batch.nextNamespaceState, rawBatchData: batch.rawBatchData,
      items: batch.items.map { item in
        guard item.accepted.reference.domainID == pair.snip.id else { return item }
        return CloudFullBatchItem(
          accepted: item.accepted, expectedLocalRevision: item.expectedLocalRevision,
          expectedSystemFields: item.expectedSystemFields,
          localPrecondition: .exactSnip(CloudLocalSnipMutation(pair.snip)), localMutation: .none,
          conflict: nil, quarantine: nil
        )
      }
    ))

    // Apply it before any edit, which would make the stored plan stale on its own.
    let reopened = try makeDevice(pair.device.url, server: pair.server)
    try await reopened.store.applyStaged(batch.batchID)
    let merged = await snips(reopened)
    XCTAssertEqual(merged.map(\.isDone), [true])
    try await edit(pair.snip, to: "typed after updating", on: reopened)
    try await assertKept(pair, text: "typed after updating", on: reopened)
    for client in [reopened, pair.peer] {
      let kept = await snips(client)
      XCTAssertEqual(kept.map(\.isDone), [true])
    }
  }

  private func assertDeleted(
    _ pair: Pair, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    try await sync(pair.device, file: file, line: line)
    try await sync(pair.peer, file: file, line: line)
    for client in [pair.device, pair.peer, try makeDevice(pair.device.url, server: pair.server)] {
      let remaining = await snips(client)
      XCTAssertEqual(remaining, [], file: file, line: line)
    }
    let serverTexts = await pair.server.storedTextValues()
    XCTAssertEqual(serverTexts, [], file: file, line: line)
    let pending = try await pendingDeletes(pair.device)
    XCTAssertEqual(pending, [], file: file, line: line)
  }
}

extension CloudAttachmentTransferTests {
  func testUndoAfterAPlannedDeleteKeepsItsFile() async throws {
    for onCreator in [true, false] {
      try await assertRestoredSnipSettles(onCreator: onCreator, stage: .planned)
    }
  }

  func testUndoAfterICloudDeletedTheFileKeepsIt() async throws {
    for onCreator in [true, false] {
      for stage in DeleteStage.answered + [.confirmed, .removalStored] {
        try await assertRestoredSnipSettles(onCreator: onCreator, stage: stage)
      }
    }
  }

  func testUndoWhenICloudDeletedOnlyTheSnipKeepsItsFile() async throws {
    for onCreator in [true, false] {
      for stage in DeleteStage.answered {
        try await assertRestoredSnipSettles(onCreator: onCreator, stage: stage, failing: .file)
      }
    }
  }

  func testUndoWhenICloudDeletedOnlyTheFileKeepsIt() async throws {
    for onCreator in [true, false] {
      for stage in DeleteStage.answered {
        try await assertRestoredSnipSettles(onCreator: onCreator, stage: stage, failing: .snip)
      }
    }
  }

  func testUndoAfterAnotherDeviceRemovedThePayloadKeepsTheFile() async throws {
    for onCreator in [true, false] {
      for stage in [DeleteStage.resultLost, .resultLostThenSent, .resultStored, .removalStored] {
        try await assertRestoredSnipSettles(
          onCreator: onCreator, stage: stage, otherSettlesBeforeUndo: true)
      }
    }
  }

  /// A file this device never downloaded has no bytes here, so it follows its own iCloud result.
  func testARestoredSnipSettlesWhenItsFileWasNeverDownloaded() async throws {
    for stage in DeleteStage.answered + [.confirmed, .removalStored] {
      try await assertRestoredSnipSettles(
        onCreator: false, stage: stage, downloadsFirst: false, keepsFile: false)
    }
    try await assertRestoredSnipSettles(onCreator: false, stage: .planned, downloadsFirst: false)
  }

  /// Nothing was planned, so the file keeps its identity and doesn't upload again.
  func testUndoBeforeSyncPlansTheDeleteSendsNothing() async throws {
    for onCreator in [true, false] {
      let (creator, peer) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      let device = onCreator ? creator : peer
      if !onCreator { try await assertFileOpens(on: device, "downloaded") }
      try await settle(device)
      let before = try await device.library.checkedSnapshot(sortedBy: .manual)
      let publications = try await snapshot(device.library, device.namespace).publications

      let undo = try await deleteSnip(on: device)
      try await undo()

      let plan = try await device.store.pendingChanges()
      XCTAssertEqual(plan.operations.map(\.id), [], "onCreator=\(onCreator)")
      let after = try await device.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(after.snips, before.snips, "onCreator=\(onCreator)")
      let kept = try await snapshot(device.library, device.namespace).publications
      XCTAssertEqual(kept, publications, "onCreator=\(onCreator)")
    }
  }

  func testUndoingASecondDeleteKeepsTheFile() async throws {
    for onCreator in [true, false] {
      for sendsFirst in [true, false] {
        for uploadsBetween in [true, false] {
          let label = "onCreator=\(onCreator), sendsFirst=\(sendsFirst), uploadsBetween=\(uploadsBetween)"
          let (creator, peer) = try await makeSyncedAttachmentClients()
          defer { try? FileManager.default.removeItem(at: creator.root) }
          var device = onCreator ? creator : peer
          if !onCreator { try await assertFileOpens(on: device, label) }
          let undoFirst = try await deleteSnip(on: device)
          let deletion = try await device.store.pendingChanges()
          if sendsFirst { _ = try await device.server.send(deletion, failures: [:]) }
          try await undoFirst()
          // Stops after the bytes, before the file's record.
          if uploadsBetween { _ = try await device.sync.fetchThenSendOneBatch() }

          let undoSecond = try await deleteSnip(on: device)
          _ = try await device.store.pendingChanges()
          try await undoSecond()
          device = try reopened(device)
          for client in [device, onCreator ? peer : creator, device] { try await settle(client, label) }

          try await assertOneFileEverywhere([creator, peer], label)
        }
      }
    }
  }

  func testDeletingAgainAfterUndoRemovesEveryFile() async throws {
    for onCreator in [true, false] {
      let (creator, peer) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      let device = onCreator ? creator : peer
      if !onCreator { try await assertFileOpens(on: device, "downloaded") }
      let undo = try await deleteSnip(on: device)
      _ = try await device.server.send(device.store.pendingChanges(), failures: [:])
      try await undo()
      _ = try await deleteSnip(on: device)
      for client in [creator, peer, creator, peer] { try await settle(client) }

      for client in [creator, peer] {
        let remaining = try await client.library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(remaining.snips, [], "onCreator=\(onCreator)")
        let storage = try await snapshot(client.library, client.namespace)
        XCTAssertEqual(storage.publications, [], "onCreator=\(onCreator)")
        XCTAssertEqual(storage.cleanups, [], "onCreator=\(onCreator)")
      }
      for zone in [Self.dataZone, Self.payloadZone] {
        let types = await device.server.storedRecordTypes(in: zone)
        XCTAssertFalse(types.contains(CloudAttachmentRecordCodec.metadataRecordType))
        XCTAssertFalse(types.contains(CloudAttachmentRecordCodec.payloadRecordType))
      }
    }
  }

  /// The other copy of the app can't see this one's Undo.
  func testUndoAfterICloudDeletedTheFileKeepsItWhenAnotherCopyCleansUp() async throws {
    for onCreator in [true, false] {
      let label = "onCreator=\(onCreator)"
      let (creator, peer) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      let device = onCreator ? creator : peer
      if !onCreator { try await assertFileOpens(on: device, label) }
      let otherCopy = SavedSnipsSession(library: try reopened(device).library)
      let undo = try await deleteSnip(on: device)
      try await settle(device, label)

      _ = try await otherCopy.perform(
        .createList(name: "Later", systemImage: "folder", color: nil), sortedBy: .manual)
      try await undo()

      let restored = try await device.library.checkedSnapshot(sortedBy: .manual)
      let files = restored.snips.flatMap(\.attachments).map { restored.attachmentURLs[$0.id] }
      XCTAssertEqual(
        files.map { $0.flatMap { try? Data(contentsOf: $0) } }, [Data("original payload".utf8)], label)
      for client in [device, onCreator ? peer : creator, device] { try await settle(client, label) }
      try await assertOneFileEverywhere([creator, peer], label)
    }
  }

  private enum WindowEnd: CaseIterable { case dismissed, anotherChange, undone, alreadyBack, relaunched, crashed }

  func testKeptFilesAreReleasedWhenUndoEnds() async throws {
    for onCreator in [true, false] {
      for end in WindowEnd.allCases {
        let label = "onCreator=\(onCreator), \(end)"
        let (creator, peer) = try await makeSyncedAttachmentClients()
        defer { try? FileManager.default.removeItem(at: creator.root) }
        let device = onCreator ? creator : peer
        if !onCreator { try await assertFileOpens(on: device, label) }
        let before = try await device.library.checkedSnapshot(sortedBy: .manual)
        let snip = try XCTUnwrap(before.snips.first)
        let folder = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: device.storeURL)
          .appendingPathComponent(try XCTUnwrap(snip.attachments.first).id.uuidString)
        let session = SavedSnipsSession(library: device.library)
        let token = UUID()
        _ = try await session.delete(ids: [snip.id], token: token, sortedBy: .manual)
        try await settle(device, label)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "\(label): kept for Undo")

        let addsList = SnipLibraryCommand.createList(name: "Later", systemImage: "folder", color: nil)
        switch end {
        case .dismissed: await session.discardDeletion(token: token, sortedBy: .manual)
        case .anotherChange: _ = try await session.perform(addsList, sortedBy: .manual)
        case .undone: _ = try await session.restoreDeletion(token: token, sortedBy: .manual)
        case .alreadyBack:
          // An added file would be in use again, not kept for Undo.
          if onCreator { continue }
          _ = try await device.library.perform(.restore(snips: [snip]), sortedBy: .manual)
          _ = try await session.restoreDeletion(token: token, sortedBy: .manual)
        case .relaunched, .crashed:
          if end == .relaunched { await session.forgetDeletion() }
          let relaunched = SavedSnipsSession(library: try reopened(device).library)
          _ = try await relaunched.perform(addsList, sortedBy: .manual)
        }
        // After a crash, the file waits in case another copy of the app can still undo the deletion.
        XCTAssertEqual(FileManager.default.fileExists(atPath: folder.path), end == .crashed, "\(label): released")
      }
    }
  }

  /// A full disk can stop either copy. The snip and its text still come back, and so does the
  /// file unless its only bytes here were a download that iCloud then deleted.
  func testUndoBringsTheSnipBackWhenItsFileCannotBeCopied() async throws {
    for onCreator in [true, false] {
      for failsDuringDelete in [true, false] {
        let label = "onCreator=\(onCreator), failsDuringDelete=\(failsDuringDelete)"
        let (creator, peer) = try await makeSyncedAttachmentClients()
        let device = onCreator ? creator : peer
        let other = onCreator ? peer : creator
        let root = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: device.storeURL)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let allowCopies = { (allowed: Bool) in
          try FileManager.default.setAttributes(
            [.posixPermissions: allowed ? 0o755 : 0o555], ofItemAtPath: root.path)
        }
        defer {
          try? allowCopies(true)
          try? FileManager.default.removeItem(at: creator.root)
        }
        if !onCreator { try await assertFileOpens(on: device, label) }
        let before = try await device.library.checkedSnapshot(sortedBy: .manual)

        if failsDuringDelete { try allowCopies(false) }
        let undo = try await deleteSnip(on: device)
        try allowCopies(true)
        try await settle(device, label)
        if !failsDuringDelete { try allowCopies(false) }
        try await undo()
        try allowCopies(true)
        for client in [device, other, device, other] { try await settle(client, label) }

        for client in [device, other] {
          let kept = try await client.library.checkedSnapshot(sortedBy: .manual)
          XCTAssertEqual(kept.snips.map(\.content), before.snips.map(\.content), label)
          let plan = try await client.store.pendingChanges()
          XCTAssertEqual(plan.operations.map(\.id), [], "\(label): nothing left to send")
        }
        if onCreator || !failsDuringDelete {
          try await assertOneFileEverywhere([device, other], label)
        }
      }
    }
  }

  /// The app can be killed while it copies a download, and the next delete finds what it left.
  func testUndoReplacesAPartialCopyLeftByAnEarlierDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await assertFileOpens(on: peer, "downloaded")
    let before = try await peer.library.checkedSnapshot(sortedBy: .manual)
    let file = try XCTUnwrap(before.snips.flatMap(\.attachments).first)
    let partial = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: peer.storeURL)
      .appendingPathComponent("\(file.id.uuidString)/\(file.fileName)")
    try FileManager.default.createDirectory(
      at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("orig".utf8).write(to: partial)

    let undo = try await deleteSnip(on: peer)
    try await settle(peer)
    try await undo()
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertOneFileEverywhere([peer, creator], "partial copy")
  }

  /// iCloud can delete the file while another device's edit keeps the snip.
  func testUndoReturnsTheFileToASnipThatAnotherDevicesEditBroughtBack() async throws {
    for onCreator in [true, false] {
      let label = "onCreator=\(onCreator)"
      let (creator, peer) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      let device = onCreator ? creator : peer
      let other = onCreator ? peer : creator
      if !onCreator { try await assertFileOpens(on: device, label) }
      let undo = try await deleteSnip(on: device)
      try await editText(ofSnip: other.snipID, to: "typed elsewhere", in: other.library)
      try await settle(other, label)
      let deletion = try await device.store.pendingChanges()
      let sent = try await device.server.send(deletion, failures: [
        .snip(device.snipID, in: Self.dataZone): .networkUnavailable,
      ])
      try await device.store.stage(.sent(sent), outbound: deletion)
      try await device.store.applyStaged(sent.id)
      try await device.sync.fetchRemote()
      let back = try await device.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(back.snips.map(\.content), ["typed elsewhere"], label)
      XCTAssertEqual(back.snips.flatMap(\.attachments), [], label)

      try await undo()
      for client in [device, other, device] { try await settle(client, label) }

      try await assertOneFileEverywhere([device, other], label)
      let kept = try await other.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(kept.snips.map(\.content), ["typed elsewhere"], label)
    }
  }

  /// A fetch can bring the snip back before this device plans the file's delete, or just after.
  func testUndoReturnsTheFileWhenAnotherDevicesEditArrivesBeforeTheDeleteIsSent() async throws {
    for onCreator in [true, false] {
      for plansBeforeUndo in [false, true] {
        let label = "onCreator=\(onCreator), plansBeforeUndo=\(plansBeforeUndo)"
        let (creator, peer) = try await makeSyncedAttachmentClients()
        defer { try? FileManager.default.removeItem(at: creator.root) }
        let device = onCreator ? creator : peer
        let other = onCreator ? peer : creator
        if !onCreator { try await assertFileOpens(on: device, label) }
        let undo = try await deleteSnip(on: device)
        try await editText(ofSnip: other.snipID, to: "typed elsewhere", in: other.library)
        try await settle(other, label)
        let before = try await snapshot(other.library, other.namespace).publications.map(\.metadata)
        try await device.sync.fetchRemote()
        if plansBeforeUndo { _ = try await device.store.pendingChanges() }

        try await undo()
        for client in [device, other, device, other] { try await settle(client, label) }

        try await assertOneFileEverywhere([device, other], label)
        let kept = try await other.library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(kept.snips.map(\.content), ["typed elsewhere"], label)
        if !plansBeforeUndo {
          let after = try await snapshot(other.library, other.namespace).publications.map(\.metadata)
          XCTAssertEqual(after, before, "\(label): nothing uploads again")
        }
      }
    }
  }

  /// Files moved within the snip have an unsent change, so a fetch that returns the snip skips them.
  func testUndoReturnsReorderedFilesThatWereNeverDownloaded() async throws {
    let creator = try await makeAttachmentClient(fileNames: ["first", "second"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await settle(creator)
    let peer = try attachmentClient(
      root: creator.root, storeURL: creator.root.appendingPathComponent("peer/store"),
      cacheRoot: creator.root.appendingPathComponent("peer-cache"),
      namespace: creator.namespace, server: creator.server, snipID: creator.snipID
    )
    try await peer.sync.fetchRemote()
    let before = try await peer.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(before.snips.first)
    _ = try await peer.library.perform(.editAttachments(
      snipID: snip.id, content: snip.content,
      edits: snip.attachments.reversed().map { .existing(attachmentID: $0.id) },
      expectedUpdatedAt: nil, now: Date()
    ), sortedBy: .manual)
    _ = try await peer.store.pendingChanges()
    let unsent = try await snapshot(peer.library, peer.namespace).publications
    XCTAssertEqual(unsent.map(\.metadataAccepted), [false, false])

    let undo = try await deleteSnip(on: peer)
    try await editText(ofSnip: creator.snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)
    try await peer.sync.fetchRemote()
    let back = try await peer.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(back.snips.map(\.id), [snip.id])
    XCTAssertEqual(back.snips.flatMap(\.attachments), [])
    try await undo()
    for client in [peer, creator, peer, creator] { try await settle(client) }

    for client in [peer, creator] {
      let contents = try await fileContents(on: client)
      XCTAssertEqual(contents.count, 2)
      XCTAssertEqual(Set(contents), [Data("first payload".utf8), Data("second payload".utf8)])
    }
  }

  func testUndoNeverUploadsADamagedDownload() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await assertFileOpens(on: peer, "downloaded")
    let before = try await peer.library.checkedSnapshot(sortedBy: .manual)
    let cached = try XCTUnwrap(before.attachmentURLs.values.first)
    try Data("damaged  payload".utf8).write(to: cached)

    let undo = try await deleteSnip(on: peer)
    _ = try await peer.store.pendingChanges()
    try await undo()
    for client in [peer, creator, peer] { try await settle(client) }

    try await assertOneFileEverywhere([peer, creator], "damaged download")
  }

  /// Two files can share a name and a size. The one that stayed must not stand in for the other.
  func testUndoReturnsAFileThatLooksLikeOneThatStayed() async throws {
    let files = [Data("first file bytes".utf8), Data("other file bytes".utf8)]
    let creator = try await makeAttachmentClient(
      files: files.enumerated().map { (name: "\($0.offset)/same.txt", bytes: $0.element) }, content: "Two files")
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await settle(creator)
    let peer = try attachmentClient(
      root: creator.root, storeURL: creator.root.appendingPathComponent("peer/store"),
      cacheRoot: creator.root.appendingPathComponent("peer-cache"),
      namespace: creator.namespace, server: creator.server, snipID: creator.snipID
    )
    try await peer.sync.fetchRemote()
    let downloaded = try await fileContents(on: peer)
    XCTAssertEqual(downloaded, files)
    let before = try await creator.library.checkedSnapshot(sortedBy: .manual)
    let first = try XCTUnwrap(before.snips.first?.attachments.first)

    let undo = try await deleteSnip(on: peer)
    _ = try await creator.library.perform(.editAttachments(
      snipID: creator.snipID, content: "typed elsewhere", edits: [.existing(attachmentID: first.id)],
      expectedUpdatedAt: nil, now: Date()
    ), sortedBy: .manual)
    try await settle(creator)
    try await peer.sync.fetchRemote()
    let back = try await peer.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(back.snips.map(\.content), ["typed elsewhere"])
    XCTAssertEqual(back.snips.flatMap(\.attachments).map(\.id), [first.id])
    try await undo()
    for client in [peer, creator, peer, creator] { try await settle(client) }

    for client in [peer, creator] {
      let contents = try await fileContents(on: client)
      XCTAssertEqual(contents, files)
    }
  }

  /// Opens every file, downloading it if needed.
  private func fileContents(on client: AttachmentClient) async throws -> [Data] {
    let kept = try await client.library.checkedSnapshot(sortedBy: .manual)
    let downloads = CloudAttachmentTransferCoordinator(
      library: client.library, namespace: client.namespace, payloadZone: Self.payloadZone,
      transport: client.transport, maximumCacheBytes: 1_024
    )
    var contents: [Data] = []
    for attachment in kept.snips.flatMap(\.attachments) {
      let url = try await downloads.prepare(attachmentID: attachment.id, for: .open)
      contents.append(try Data(contentsOf: url))
    }
    return contents
  }

  /// iCloud's answer doesn't say which device removed a file, so Undo keeps the visible extra copy
  /// (ADR 0014, ADR 0023). Removing it again is final.
  func testUndoReturnsAFileThatAnotherDeviceRemoved() async throws {
    for onCreator in [true, false] {
      for planned in [true, false] {
        let label = "onCreator=\(onCreator), planned=\(planned)"
        let (creator, peer) = try await makeSyncedAttachmentClients()
        defer { try? FileManager.default.removeItem(at: creator.root) }
        let device = onCreator ? creator : peer
        let other = onCreator ? peer : creator
        if !onCreator { try await assertFileOpens(on: device, label) }
        let undo = try await deleteSnip(on: device)
        if planned { _ = try await device.store.pendingChanges() }
        _ = try await other.library.perform(.editAttachments(
          snipID: other.snipID, content: "typed elsewhere", edits: [], expectedUpdatedAt: nil, now: Date()
        ), sortedBy: .manual)
        try await settle(other, label)
        try await device.sync.fetchRemote()
        let back = try await device.library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(back.snips.map(\.content), ["typed elsewhere"], label)
        XCTAssertEqual(back.snips.flatMap(\.attachments), [], label)

        try await undo()
        for client in [device, other, device, other] { try await settle(client, label) }

        try await assertOneFileEverywhere([device, other], label)
        let storage = try await snapshot(device.library, device.namespace)
        let returned = try XCTUnwrap(storage.publications.first, label)
        for identity in [returned.metadataIdentity, returned.metadata.payloadIdentity] {
          let uploads = await device.server.acceptedOperationCount(
            for: CloudAttachmentRecordCodec.recordID(identity))
          XCTAssertEqual(uploads, 1, "\(label): uploads once")
        }
        for client in [device, other] {
          let kept = try await client.library.checkedSnapshot(sortedBy: .manual)
          XCTAssertEqual(kept.snips.map(\.content), ["typed elsewhere"], label)
        }

        try await keepAttachments([], ofSnip: device.snipID, in: device.library)
        for client in [device, other, device, other] { try await settle(client, label) }
        for client in [device, other] {
          let removed = try await reopened(client).library.checkedSnapshot(sortedBy: .manual)
          XCTAssertEqual(removed.snips.map(\.content), ["typed elsewhere"], label)
          XCTAssertEqual(removed.snips.flatMap(\.attachments), [], label)
          let plan = try await client.store.pendingChanges()
          XCTAssertEqual(plan.operations.map(\.id), [], "\(label): nothing left to send")
        }
      }
    }
  }

  func testUndoGivesASnipItsOwnFileWhenAnotherSnipUsesTheOriginal() async throws {
    let (device, other) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: device.root) }
    let before = try await device.library.checkedSnapshot(sortedBy: .manual)
    let original = try XCTUnwrap(before.attachmentURLs.values.first)
    _ = try await device.library.perform(.add(
      content: "Shares the file", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
      attachmentURLs: [original], requestID: UUID(), now: Date()
    ), sortedBy: .manual)
    let shared = try await device.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(Set(shared.snips.flatMap(\.attachments).map(\.id)).count, 1)

    let undo = try await deleteSnip(on: device)
    try await settle(device)
    try await undo()
    for client in [device, other, device] { try await settle(client) }

    for client in [device, other] {
      let kept = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(kept.snips.map(\.attachments.count), [1, 1])
      XCTAssertEqual(Set(kept.snips.flatMap(\.attachments).map(\.id)).count, 2)
      let plan = try await client.store.pendingChanges()
      XCTAssertEqual(plan.operations.map(\.id), [], "Nothing left to send")
    }
  }

  /// A guarded command must bring the file back as a plain one does.
  func testAGuardedUndoBringsTheFileBack() async throws {
    let (device, other) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: device.root) }
    let before = try await device.library.checkedSnapshot(sortedBy: .manual)
    _ = try await device.library.perform(.delete(ids: [device.snipID]), sortedBy: .manual)
    try await settle(device)
    _ = try await device.library.perform(.guarded(
      expectation: SnipLibraryExpectation(expectedSnips: []), command: .undoDelete(snips: before.snips)
    ), sortedBy: .manual)
    let restored = try await device.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertNotEqual(restored.snips.flatMap(\.attachments).map(\.id), before.snips.flatMap(\.attachments).map(\.id))
    for client in [device, other, device] { try await settle(client) }
    try await assertOneFileEverywhere([device, other], "guarded")
  }

  /// A version choice shares its file with the snip. Deleting the snip and undoing that must leave
  /// every device with the files it has when nothing was deleted.
  func testAnOpenVersionChoiceKeepsItsFileAfterUndo() async throws {
    for onCreator in [true, false] {
      for choice in [SnipRecoveryChoice.keepBoth, .keepCurrent, .useRecovered] {
        let untouched = try await filesAfterAVersionChoice(choice, onCreator: onCreator, deletion: .none)
        for deletion in [VersionChoiceDeletion.unsent, .sent, .sentAndSyncedElsewhere] {
          let undone = try await filesAfterAVersionChoice(choice, onCreator: onCreator, deletion: deletion)
          XCTAssertEqual(undone, untouched, "onCreator=\(onCreator), \(choice), \(deletion)")
        }
      }
    }
  }

  private enum VersionChoiceDeletion { case none, unsent, sent, sentAndSyncedElsewhere }

  /// Resolves a version choice, with or without an undone deletion first, and syncs both devices.
  /// The other device syncs late unless told otherwise. The result is how many files each snip has, by device.
  private func filesAfterAVersionChoice(
    _ choice: SnipRecoveryChoice, onCreator: Bool, deletion: VersionChoiceDeletion
  ) async throws -> [[Int]] {
    let label = "onCreator=\(onCreator), \(choice), \(deletion)"
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = onCreator ? creator : peer
    let other = onCreator ? peer : creator
    if !onCreator { try await assertFileOpens(on: device, label) }
    for (client, text) in [(other, "typed elsewhere"), (device, "typed here")] {
      _ = try await client.library.perform(.update(
        id: client.snipID, content: text, attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()
      ), sortedBy: .manual)
      _ = try await client.sync.fetchThenSendOneBatch()
    }
    let scope = SnipRecoveryScope(rawValue: device.namespace.namespaceKey.rawValue)
    let reviews = try await device.library.recoverySnapshot(in: scope).pendingSnips
    let review = try XCTUnwrap(reviews.first, label)
    if deletion != .none {
      let undo = try await deleteSnip(on: device)
      if deletion != .unsent { _ = try await device.sync.sendPendingUntilSettled() }
      if deletion == .sentAndSyncedElsewhere { try await settle(other, label) }
      try await undo()
    }

    let relaunched = try reopened(device)
    let resolved = try await relaunched.library.resolveRecovery(review.id, in: scope, choice: choice)
    for file in resolved.snips.flatMap(\.attachments) {
      let url = try XCTUnwrap(resolved.attachmentURLs[file.id], "\(label): the file is here")
      XCTAssertEqual(try Data(contentsOf: url), Data("original payload".utf8), label)
    }
    XCTAssertTrue(resolved.snips.allSatisfy { $0.attachments.count == 1 }, "\(label): each version has the file")
    for client in [relaunched, other, relaunched, other] { try await settle(client, label) }
    var files: [[Int]] = []
    for client in [relaunched, other] {
      let kept = try await reopened(client).library.checkedSnapshot(sortedBy: .manual)
      files.append(kept.snips.map(\.attachments.count).sorted())
      let plan = try await client.store.pendingChanges()
      XCTAssertEqual(plan.operations.map(\.id), [], "\(label): nothing left to send")
    }
    return files
  }

  func testADeleteThatIsNeverUndoneRemovesItsFileEverywhere() async throws {
    let (device, other) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: device.root) }
    let before = try await snapshot(device.library, device.namespace)
    let file = try XCTUnwrap(before.publications.first)
    _ = try await deleteSnip(on: device)
    for client in [device, other] { try await settle(client) }

    for client in [device, other] {
      let remaining = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(remaining.snips, [])
      let storage = try await snapshot(client.library, client.namespace)
      XCTAssertEqual(storage.publications, [])
      XCTAssertEqual(storage.cleanups, [])
    }
    for identity in [file.metadataIdentity, file.metadata.payloadIdentity] {
      let record = await device.server.fullSnapshot(for: CloudAttachmentRecordCodec.recordID(identity))
      XCTAssertNil(record)
    }
  }

  private enum DeleteStage {
    case planned, inFlight, resultLost, resultLostThenSent, confirmed
    /// As above, but the next fetch starts over.
    case resultLostThenFullFetch
    /// The deletion's result is stored but not applied when Undo happens.
    case resultStored
    /// As above, but the stored plan removes the restored snip, as earlier versions planned.
    case removalStored

    /// iCloud answered the deletion, and Undo came before that answer applied.
    static let answered: [Self] = [
      .inFlight, .resultLost, .resultLostThenSent, .resultLostThenFullFetch, .resultStored,
    ]
  }

  private enum FailedDelete { case snip, file }

  private func storeRemoval(
    of snip: Snip, file: CloudAttachmentPublication, on device: AttachmentClient
  ) async throws {
    let staged = try await device.store.stagedBatches()
    let batch = try XCTUnwrap(staged.first)
    let reference = CloudEntityReference(kind: .snip, domainID: snip.id)
    XCTAssertTrue(batch.items.contains { $0.accepted.reference == reference && $0.acceptedAction == .remove })
    try await device.library.replaceStagedCloudFullBatch(stagedByAnOlderBuild(
      batch,
      attachmentTransitions: [.metadataDeleteAccepted(
        attachmentID: file.metadata.attachmentID, expectedRevision: file.revision)],
      items: batch.items.map { item in
        guard item.accepted.reference == reference else { return item }
        return CloudFullBatchItem(
          accepted: item.accepted, acceptedAction: .remove,
          expectedLocalRevision: item.expectedLocalRevision, expectedSystemFields: item.expectedSystemFields,
          localPrecondition: .exactSnip(CloudLocalSnipMutation(snip)), localMutation: .removeSnip(snip.id),
          conflict: nil, quarantine: nil
        )
      }
    ))
  }

  private func assertRestoredSnipSettles(
    onCreator: Bool, stage: DeleteStage, failing: FailedDelete? = nil,
    otherSettlesBeforeUndo: Bool = false, downloadsFirst: Bool = true, keepsFile: Bool = true,
    file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let label = "onCreator=\(onCreator), \(stage), failing=\(failing.map { "\($0)" } ?? "none")"
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    var device = onCreator ? creator : peer
    let other = onCreator ? peer : creator
    let before = try await device.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(before.snips.first)
    if !onCreator, downloadsFirst { try await assertFileOpens(on: device, label, file: file, line: line) }
    let published = try await snapshot(device.library, device.namespace)
    let fileRecord = try XCTUnwrap(published.publications.first)
    let snipRecordID = CloudRecordID.snip(snip.id, in: CloudZoneID(name: "data", ownerName: "owner"))
    let failures: [CloudRecordID: CloudOperationFailure] = switch failing {
    case .snip: [snipRecordID: .networkUnavailable]
    case .file: [CloudAttachmentRecordCodec.recordID(fileRecord.metadataIdentity): .networkUnavailable]
    case nil: [:]
    }
    let restore = try await deleteSnip(on: device)
    let undo = {
      if otherSettlesBeforeUndo { try await self.settle(other, label, file: file, line: line) }
      try await restore()
    }
    switch stage {
    case .inFlight:
      for (id, failure) in failures { await device.transport.failNextSentItem(id, failure: failure) }
      await device.transport.pauseNextSend()
      let sync = device.sync
      let sending = Task { try await sync.sendPendingUntilSettled() }
      await device.transport.waitUntilSendPauses()
      try await undo()
      // Scheduling replans while the deletion is still unanswered.
      _ = try await device.store.pendingChanges()
      await device.transport.resumeSend()
      _ = try await sending.value
      let deletions = await device.server.acceptedDeletionCount()
      XCTAssertGreaterThan(deletions, 0, "\(label): iCloud accepted a deletion", file: file, line: line)
    case .planned:
      _ = try await device.store.pendingChanges()
      try await undo()
      device = try reopened(device)
    case .resultLost, .resultLostThenSent, .resultLostThenFullFetch:
      _ = try await device.server.send(device.store.pendingChanges(), failures: failures)
      try await undo()
      device = try reopened(device)
      if stage == .resultLostThenFullFetch { try await device.store.clearEngineState() }
      if stage == .resultLostThenSent { _ = try await device.sync.sendPendingUntilSettled() }
    case .resultStored, .removalStored:
      let outbound = try await device.store.pendingChanges()
      let removed = try await snapshot(device.library, device.namespace)
      let sent = try await device.server.send(outbound, failures: failures)
      try await device.store.stage(.sent(sent), outbound: outbound)
      try await undo()
      if stage == .removalStored {
        try await storeRemoval(of: snip, file: XCTUnwrap(removed.publications.first), on: device)
      }
      device = try reopened(device)
    case .confirmed:
      try await settle(device, label, file: file, line: line)
      try await undo()
      device = try reopened(device)
    }

    for (name, client) in [("device", device), ("other", other), ("device again", device), ("other again", other)] {
      try await settle(client, "\(label), \(name)", file: file, line: line)
    }
    let saves = await device.server.acceptedOperationCount(for: snipRecordID)
    XCTAssertLessThanOrEqual(saves, 3, "\(label): created, deleted and saved once more", file: file, line: line)
    let stored = try await device.library.cloudFullStorageSnapshot(namespaceKey: device.namespace.namespaceKey)
    XCTAssertEqual(stored.pendingDeletes, [], "\(label): no deletion stays queued", file: file, line: line)
    for (name, client) in [("device", try reopened(device)), ("other", try reopened(other))] {
      let kept = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(kept.snips.map(\.id), [snip.id], "\(label), \(name)", file: file, line: line)
      let plan = try await client.store.pendingChanges()
      XCTAssertEqual(plan.operations.map(\.id), [], "\(label), \(name): nothing left to send", file: file, line: line)
      let staged = try await client.store.stagedBatches()
      XCTAssertEqual(staged, [], "\(label), \(name)", file: file, line: line)
      let storage = try await snapshot(client.library, client.namespace)
      for record in storage.publications where record.metadataAccepted {
        let payload = await client.server.asset(
          for: CloudAttachmentRecordCodec.recordID(record.metadata.payloadIdentity),
          field: CloudAttachmentRecordCodec.assetField)
        XCTAssertNotNil(payload, "\(label), \(name): iCloud holds a published file", file: file, line: line)
      }
    }
    guard keepsFile else { return }
    try await assertOneFileEverywhere([device, other], label, file: file, line: line)
  }

  /// Deletes the client's snip as the app does. The result is its Undo.
  private func deleteSnip(on client: AttachmentClient) async throws -> @Sendable () async throws -> Void {
    let session = SavedSnipsSession(library: client.library)
    let token = UUID()
    _ = try await session.delete(ids: [client.snipID], token: token, sortedBy: .manual)
    return { _ = try await session.restoreDeletion(token: token, sortedBy: .manual) }
  }

  /// iCloud and each client hold the snip's file once, and it opens.
  private func assertOneFileEverywhere(
    _ clients: [AttachmentClient], _ label: String, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    for (zone, type) in [
      (Self.dataZone, CloudAttachmentRecordCodec.metadataRecordType),
      (Self.payloadZone, CloudAttachmentRecordCodec.payloadRecordType),
    ] {
      let types = await clients[0].server.storedRecordTypes(in: zone)
      XCTAssertEqual(types.filter { $0 == type }.count, 1, "\(label): one \(type)", file: file, line: line)
    }
    for client in clients {
      let relaunched = try reopened(client)
      let kept = try await relaunched.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(kept.snips.map(\.id), [client.snipID], label, file: file, line: line)
      XCTAssertEqual(kept.snips.flatMap(\.attachments).map(\.fileName), ["original.txt"], label, file: file, line: line)
      let storage = try await snapshot(relaunched.library, relaunched.namespace)
      XCTAssertEqual(storage.publications.count, 1, label, file: file, line: line)
      XCTAssertEqual(storage.cleanups, [], label, file: file, line: line)
      try await assertFileOpens(on: relaunched, label, file: file, line: line)
    }
  }

  /// Opens the snip's file, downloading it if needed.
  private func assertFileOpens(
    on client: AttachmentClient, _ label: String, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    _ = try await client.sync.fetchRemote()
    let current = try await client.library.checkedSnapshot(sortedBy: .manual)
    let attachment = try XCTUnwrap(
      current.snips.flatMap(\.attachments).first, "\(label): the snip has its file", file: file, line: line)
    let downloads = CloudAttachmentTransferCoordinator(
      library: client.library, namespace: client.namespace, payloadZone: Self.payloadZone,
      transport: client.transport, maximumCacheBytes: 1_024
    )
    let opened = try await downloads.prepare(attachmentID: attachment.id, for: .open)
    XCTAssertEqual(try Data(contentsOf: opened), Data("original payload".utf8), label, file: file, line: line)
  }

  private func settle(
    _ client: AttachmentClient, _ label: String = "", file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    try await client.sync.fetchRemote()
    let outcome = try await client.sync.sendPendingUntilSettled()
    XCTAssertNil(outcome.issue, label, file: file, line: line)
    XCTAssertTrue(outcome.settled, label, file: file, line: line)
  }
}
