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
    _ = try await device.library.perform(.restore(snips: [snip]), sortedBy: .manual)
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

/// Undo doesn't keep every file yet. A file follows its own iCloud result, as it does without Undo,
/// and that must not hold back the restored snip or send anything twice.
extension CloudAttachmentTransferTests {
  func testUndoBeforeTheDeleteIsSentKeepsItsFile() async throws {
    for onCreator in [true, false] {
      try await assertRestoredSnipSettles(onCreator: onCreator, stage: .planned, keepsFile: true)
    }
  }

  func testUndoAfterAConfirmedDeleteKeepsAFileAddedHere() async throws {
    try await assertRestoredSnipSettles(onCreator: true, stage: .confirmed, keepsFile: true)
  }

  func testUndoWhenICloudKeptTheFileKeepsIt() async throws {
    for onCreator in [true, false] {
      for stage in DeleteStage.answered {
        try await assertRestoredSnipSettles(
          onCreator: onCreator, stage: stage, failing: .file, keepsFile: true)
      }
    }
  }

  func testARestoredSnipSettlesAfterICloudDeletedItsFile() async throws {
    for onCreator in [true, false] {
      for stage in DeleteStage.answered + [.confirmed, .removalStored] {
        try await assertRestoredSnipSettles(onCreator: onCreator, stage: stage)
      }
    }
  }

  func testARestoredSnipSettlesWhenICloudDeletedOnlyItsFile() async throws {
    for onCreator in [true, false] {
      for stage in DeleteStage.answered {
        try await assertRestoredSnipSettles(onCreator: onCreator, stage: stage, failing: .snip)
      }
    }
  }

  func testADeleteThatIsNeverUndoneRemovesItsFileEverywhere() async throws {
    let (device, other) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: device.root) }
    let before = try await snapshot(device.library, device.namespace)
    let file = try XCTUnwrap(before.publications.first)
    _ = try await device.library.perform(.delete(ids: [device.snipID]), sortedBy: .manual)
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
    onCreator: Bool, stage: DeleteStage, failing: FailedDelete? = nil, keepsFile: Bool = false,
    file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let label = "onCreator=\(onCreator), \(stage), failing=\(failing.map { "\($0)" } ?? "none")"
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    var device = onCreator ? creator : peer
    let other = onCreator ? peer : creator
    let before = try await device.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(before.snips.first)
    let published = try await snapshot(device.library, device.namespace)
    let fileRecord = try XCTUnwrap(published.publications.first)
    let snipRecordID = CloudRecordID.snip(snip.id, in: CloudZoneID(name: "data", ownerName: "owner"))
    let failures: [CloudRecordID: CloudOperationFailure] = switch failing {
    case .snip: [snipRecordID: .networkUnavailable]
    case .file: [CloudAttachmentRecordCodec.recordID(fileRecord.metadataIdentity): .networkUnavailable]
    case nil: [:]
    }
    let undo = { (client: AttachmentClient) in
      _ = try await client.library.perform(.restore(snips: [snip]), sortedBy: .manual)
    }
    _ = try await device.library.perform(.delete(ids: [snip.id]), sortedBy: .manual)
    switch stage {
    case .inFlight:
      for (id, failure) in failures { await device.transport.failNextSentItem(id, failure: failure) }
      await device.transport.pauseNextSend()
      let sync = device.sync
      let sending = Task { try await sync.sendPendingUntilSettled() }
      await device.transport.waitUntilSendPauses()
      try await undo(device)
      // Scheduling replans while the deletion is still unanswered.
      _ = try await device.store.pendingChanges()
      await device.transport.resumeSend()
      _ = try await sending.value
      let deletions = await device.server.acceptedDeletionCount()
      XCTAssertGreaterThan(deletions, 0, "\(label): iCloud accepted a deletion", file: file, line: line)
    case .planned:
      _ = try await device.store.pendingChanges()
      try await undo(device)
    case .resultLost, .resultLostThenSent, .resultLostThenFullFetch:
      _ = try await device.server.send(device.store.pendingChanges(), failures: failures)
      try await undo(device)
      device = try reopened(device)
      if stage == .resultLostThenFullFetch { try await device.store.clearEngineState() }
      if stage == .resultLostThenSent { _ = try await device.sync.sendPendingUntilSettled() }
    case .resultStored, .removalStored:
      let outbound = try await device.store.pendingChanges()
      let removed = try await snapshot(device.library, device.namespace)
      let sent = try await device.server.send(outbound, failures: failures)
      try await device.store.stage(.sent(sent), outbound: outbound)
      try await undo(device)
      if stage == .removalStored {
        try await storeRemoval(of: snip, file: XCTUnwrap(removed.publications.first), on: device)
      }
      device = try reopened(device)
    case .confirmed:
      try await settle(device, label, file: file, line: line)
      try await undo(device)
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
      guard keepsFile else { continue }
      let files = kept.snips.flatMap(\.attachments)
      XCTAssertEqual(files.map(\.fileName), snip.attachments.map(\.fileName),
        "\(label), \(name)", file: file, line: line)
      _ = try await client.sync.fetchRemote()
      for attachment in files {
        let downloads = CloudAttachmentTransferCoordinator(
          library: client.library, namespace: client.namespace,
          payloadZone: CloudAttachmentRecordCodec.recordID(fileRecord.metadata.payloadIdentity).zone,
          transport: client.transport, maximumCacheBytes: 1_024
        )
        let opened = try await downloads.prepare(attachmentID: attachment.id, for: .open)
        XCTAssertEqual(try Data(contentsOf: opened), Data("original payload".utf8),
          "\(label), \(name)", file: file, line: line)
      }
    }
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
