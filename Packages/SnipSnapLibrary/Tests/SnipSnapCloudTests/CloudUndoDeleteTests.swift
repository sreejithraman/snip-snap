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
  func testUndoAfterAPlannedDeleteKeepsAnAttachmentAddedHere() async throws {
    try await assertUndoKeepsAttachment(onCreator: true, stage: .planned)
  }

  func testUndoDuringADeleteKeepsAnAttachmentAddedHere() async throws {
    try await assertUndoKeepsAttachment(onCreator: true, stage: .inFlight)
  }

  func testUndoAfterAPlannedDeleteKeepsADownloadedAttachment() async throws {
    try await assertUndoKeepsAttachment(onCreator: false, stage: .planned)
  }

  func testUndoDuringADeleteKeepsADownloadedAttachment() async throws {
    try await assertUndoKeepsAttachment(onCreator: false, stage: .inFlight)
  }

  func testUndoThenReopenBeforeTheDeleteResultKeepsAnAttachmentAddedHere() async throws {
    try await assertUndoKeepsAttachment(onCreator: true, stage: .resultLost)
  }

  func testUndoThenReopenBeforeTheDeleteResultKeepsADownloadedAttachment() async throws {
    try await assertUndoKeepsAttachment(onCreator: false, stage: .resultLost)
  }

  func testUndoThenReopenAndSendBeforeFetchingKeepsAnAttachmentAddedHere() async throws {
    try await assertUndoKeepsAttachment(onCreator: true, stage: .resultLostThenSent)
  }

  func testUndoThenReopenAndSendBeforeFetchingKeepsADownloadedAttachment() async throws {
    try await assertUndoKeepsAttachment(onCreator: false, stage: .resultLostThenSent)
  }

  func testUndoAfterAConfirmedDeleteKeepsAnAttachmentAddedHere() async throws {
    try await assertUndoKeepsAttachment(onCreator: true, stage: .confirmed)
  }

  func testUndoThenReopenWithAStoredDeleteResultKeepsAnAttachmentAddedHere() async throws {
    try await assertUndoKeepsAttachment(onCreator: true, stage: .resultStored)
  }

  func testUndoThenReopenWithAStoredDeleteResultKeepsADownloadedAttachment() async throws {
    try await assertUndoKeepsAttachment(onCreator: false, stage: .resultStored)
  }

  func testARemovalStoredByAnEarlierVersionKeepsARestoredSnipAndAnAttachmentAddedHere() async throws {
    try await assertUndoKeepsAttachment(onCreator: true, stage: .removalStored)
  }

  func testARemovalStoredByAnEarlierVersionKeepsARestoredSnipAndADownloadedAttachment() async throws {
    try await assertUndoKeepsAttachment(onCreator: false, stage: .removalStored)
  }

  func testUndoThenAFullFetchKeepsAnAttachmentAddedHere() async throws {
    try await assertUndoKeepsAttachment(onCreator: true, stage: .resultLostThenFullFetch)
  }

  func testUndoThenAFullFetchKeepsADownloadedAttachment() async throws {
    try await assertUndoKeepsAttachment(onCreator: false, stage: .resultLostThenFullFetch)
  }

  private enum DeleteStage {
    case planned, inFlight, resultLost, resultLostThenSent, confirmed
    /// The next fetch starts over, so it omits the deleted records instead of reporting them.
    case resultLostThenFullFetch
    /// The deletion's result is stored but not applied when Undo happens.
    case resultStored
    /// As above, but the stored plan removes the restored snip, as earlier versions planned.
    case removalStored
  }

  private func storeRemoval(of snip: Snip, on device: AttachmentClient) async throws {
    let staged = try await device.store.stagedBatches()
    let batch = try XCTUnwrap(staged.first)
    let reference = CloudEntityReference(kind: .snip, domainID: snip.id)
    XCTAssertTrue(batch.items.contains { $0.accepted.reference == reference && $0.acceptedAction == .remove })
    try await device.library.replaceStagedCloudFullBatch(CloudFullBatchCommit(
      namespaceKey: batch.namespaceKey, batchID: batch.batchID,
      expectedEngineState: batch.expectedEngineState, nextEngineState: batch.nextEngineState,
      nextEnrollment: batch.nextEnrollment, expectedNamespaceRevision: batch.expectedNamespaceRevision,
      nextNamespaceState: batch.nextNamespaceState, rawBatchData: batch.rawBatchData,
      outboundBindings: batch.outboundBindings, recoveryInputs: batch.recoveryInputs,
      recoveryChanges: batch.recoveryChanges, recoveryReviews: batch.recoveryReviews,
      graphRepairs: batch.graphRepairs, settledDeleteIdentities: batch.settledDeleteIdentities,
      attachmentTransitions: batch.attachmentTransitions,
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

  private func assertUndoKeepsAttachment(
    onCreator: Bool, stage: DeleteStage, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    var device = onCreator ? creator : peer
    let other = onCreator ? peer : creator
    let before = try await device.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(before.snips.first)
    XCTAssertEqual(snip.attachments.count, 1, file: file, line: line)
    _ = try await device.library.perform(.delete(ids: [snip.id]), sortedBy: .manual)
    switch stage {
    case .inFlight:
      await device.transport.pauseNextSend()
      let sync = device.sync
      let sending = Task { try await sync.sendPendingUntilSettled() }
      await device.transport.waitUntilSendPauses()
      _ = try await device.library.perform(.restore(snips: [snip]), sortedBy: .manual)
      await device.transport.resumeSend()
      _ = try await sending.value
      let deletions = await device.server.acceptedDeletionCount()
      XCTAssertGreaterThan(deletions, 0, "iCloud accepted the deletion", file: file, line: line)
    case .planned:
      _ = try await device.store.pendingChanges()
      _ = try await device.library.perform(.restore(snips: [snip]), sortedBy: .manual)
    case .resultLost, .resultLostThenSent, .resultLostThenFullFetch:
      _ = try await device.server.send(device.store.pendingChanges(), failures: [:])
      _ = try await device.library.perform(.restore(snips: [snip]), sortedBy: .manual)
      device = try reopened(device)
      if stage == .resultLostThenFullFetch {
        try await device.store.clearEngineState()
        let state = try await device.store.loadEngineState()
        XCTAssertNil(state, file: file, line: line)
      }
      if stage == .resultLostThenSent { _ = try await device.sync.sendPendingUntilSettled() }
    case .resultStored, .removalStored:
      let outbound = try await device.store.pendingChanges()
      let sent = try await device.server.send(outbound, failures: [:])
      try await device.store.stage(.sent(sent), outbound: outbound)
      _ = try await device.library.perform(.restore(snips: [snip]), sortedBy: .manual)
      if stage == .removalStored { try await storeRemoval(of: snip, on: device) }
      device = try reopened(device)
    case .confirmed:
      let sent = try await device.sync.sendPendingUntilSettled()
      XCTAssertTrue(sent.settled, file: file, line: line)
      _ = try await device.library.perform(.restore(snips: [snip]), sortedBy: .manual)
    }

    for client in [device, other] {
      try await client.sync.fetchRemote()
      let outcome = try await client.sync.sendPendingUntilSettled()
      XCTAssertNil(outcome.issue, file: file, line: line)
      XCTAssertTrue(outcome.settled, file: file, line: line)
    }
    for (name, client) in [("device", device), ("other", other)] {
      let kept = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(kept.snips.map(\.id), [snip.id], name, file: file, line: line)
      XCTAssertEqual(kept.snips.flatMap(\.attachments).map(\.fileName),
        snip.attachments.map(\.fileName), name, file: file, line: line)
      let storage = try await snapshot(client.library, client.namespace)
      for attachment in kept.snips.flatMap(\.attachments) {
        guard let stored = storage.publications.first(where: { $0.metadata.attachmentID == attachment.id })
        else {
          XCTFail("\(name): the file has no sync record", file: file, line: line)
          continue
        }
        let payload = await client.server.asset(
          for: CloudAttachmentRecordCodec.recordID(stored.metadata.payloadIdentity),
          field: CloudAttachmentRecordCodec.assetField)
        XCTAssertNotNil(payload, "\(name): iCloud holds the file", file: file, line: line)
      }
    }
  }
}
