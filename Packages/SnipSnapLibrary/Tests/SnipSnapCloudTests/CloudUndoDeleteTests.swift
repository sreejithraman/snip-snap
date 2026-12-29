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

  func testAReviewAfterUndoLeavesNoDeletionQueued() async throws {
    for fetchesFirst in [true, false] {
      let pair = try await makeSyncedPair()
      try await delete(pair.snip, on: pair.device)
      _ = try await pair.device.store.pendingChanges()
      try await undoDelete(of: pair.snip, on: pair.device)
      try await edit(pair.snip, to: "typed after Undo", on: pair.device)
      try await edit(pair.snip, to: "typed on the peer", on: pair.peer)
      try await sync(pair.peer)

      if fetchesFirst { try await pair.device.coordinator.fetchRemote() }
      _ = try await pair.device.coordinator.sendPendingUntilSettled()

      let stored = try await pair.device.library.cloudFullStorageSnapshot(namespaceKey: namespace.namespaceKey)
      XCTAssertEqual(stored.conflicts.map(\.reference.domainID), [pair.snip.id])
      XCTAssertEqual(stored.pendingDeletes, [], "fetchesFirst=\(fetchesFirst)")
      let deletions = await pair.server.acceptedDeletionCount()
      XCTAssertEqual(deletions, 0)
    }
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

  func testUndoAfterAnotherDeviceRemovedThePayloadUploadsAnAttachmentAddedHere() async throws {
    for stage in [DeleteStage.resultLost, .resultLostThenSent, .resultStored, .removalStored] {
      try await assertUndoKeepsAttachment(onCreator: true, stage: stage, otherSyncsDeletionFirst: true)
    }
  }

  func testUndoWhenOnlyTheFileWasDeletedKeepsAnAttachmentAddedHere() async throws {
    for stage in DeleteStage.partial {
      try await assertUndoKeepsAttachment(onCreator: true, stage: stage, failing: .snip)
    }
  }

  func testUndoWhenOnlyTheFileWasDeletedKeepsADownloadedAttachment() async throws {
    for stage in DeleteStage.partial {
      try await assertUndoKeepsAttachment(onCreator: false, stage: stage, failing: .snip)
    }
  }

  func testUndoWhenOnlyTheSnipWasDeletedKeepsAnAttachmentAddedHere() async throws {
    for stage in DeleteStage.partial {
      try await assertUndoKeepsAttachment(onCreator: true, stage: stage, failing: .file)
    }
  }

  func testUndoWhenOnlyTheSnipWasDeletedKeepsADownloadedAttachment() async throws {
    for stage in DeleteStage.partial {
      try await assertUndoKeepsAttachment(onCreator: false, stage: stage, failing: .file)
    }
  }

  /// The snip and the file's bytes upload before the file's record. A fetch in between can still
  /// report the old deletion, so the mark on the file outlives a relaunch.
  func testAFetchBeforeARestoredFilesRecordUploadsKeepsTheFile() async throws {
    for onCreator in [true, false] {
      let (creator, peer) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      var device = onCreator ? creator : peer
      let snip = try await undoAfterALostDelete(on: device)
      device = try reopened(device)
      try await assertUploadsAgain(true, on: device, "onCreator=\(onCreator), relaunched")
      if onCreator { try await sendOnce(device) } else { try await sendOnce(device, omittingFiles: true) }
      device = try reopened(device)
      try await device.sync.fetchRemote()
      try await assertUploadsAgain(true, on: device, "onCreator=\(onCreator), fetched the old deletion")

      try await assertAttachmentKept(
        snip, device: device, other: onCreator ? peer : creator, label: "onCreator=\(onCreator)")
      try await assertUploadsAgain(false, on: device, "onCreator=\(onCreator), accepted")
    }
  }

  func testDeletingAgainBeforeARestoredFileUploadsClearsItsMark() async throws {
    for onCreator in [true, false] {
      let (creator, peer) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      let device = onCreator ? creator : peer
      _ = try await undoAfterALostDelete(on: device)
      try await assertUploadsAgain(true, on: device, "onCreator=\(onCreator)")

      _ = try await device.library.perform(.delete(ids: [device.snipID]), sortedBy: .manual)
      _ = try await device.store.pendingChanges()
      try await assertUploadsAgain(false, on: device, "onCreator=\(onCreator), deleted again")
      for client in [creator, peer, creator] { try await settle(client) }
      for client in [creator, peer] {
        let remaining = try await client.library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(remaining.snips, [])
        let storage = try await snapshot(client.library, client.namespace)
        XCTAssertEqual(storage.publications, [])
      }
    }
  }

  /// Only files Undo restored ignore a deletion. Another device removed this one on purpose.
  func testAFileRemovedElsewhereBeforeItsUploadWasConfirmedStaysRemoved() async throws {
    let creator = try await makeAttachmentClient(fileNames: ["original"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await creator.sync.fetchThenSendOneBatch()
    let plan = try await creator.store.pendingChanges()
    let storage = try await snapshot(creator.library, creator.namespace)
    let file = try XCTUnwrap(storage.publications.first)
    let metadataID = CloudAttachmentRecordCodec.recordID(file.metadataIdentity)
    XCTAssertTrue(plan.operations.contains { $0.id == metadataID })
    _ = try await creator.server.send(plan, failures: [:])

    let peer = try attachmentClient(
      root: creator.root, storeURL: creator.root.appendingPathComponent("peer.store"),
      namespace: creator.namespace, server: creator.server, snipID: creator.snipID
    )
    try await peer.sync.fetchRemote()
    try await keepAttachments([], ofSnip: creator.snipID, in: peer.library)
    try await settle(peer)
    let relaunched = try reopened(creator)
    for client in [relaunched, peer] { try await settle(client) }

    for client in [relaunched, peer] {
      let settled = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(settled.snips.map(\.id), [creator.snipID])
      XCTAssertEqual(settled.snips.flatMap(\.attachments), [])
    }
    let record = await creator.server.fullSnapshot(for: metadataID)
    XCTAssertNil(record)
  }

  /// iCloud deletes the snip and its file, the answer is lost, and Undo finds that out by sending.
  private func undoAfterALostDelete(on device: AttachmentClient) async throws -> Snip {
    let before = try await device.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(before.snips.first)
    _ = try await device.library.perform(.delete(ids: [snip.id]), sortedBy: .manual)
    _ = try await device.server.send(device.store.pendingChanges(), failures: [:])
    _ = try await device.library.perform(.restore(snips: [snip]), sortedBy: .manual)
    try await sendOnce(device)
    return snip
  }

  /// Sends one batch and applies its result.
  private func sendOnce(_ device: AttachmentClient, omittingFiles: Bool = false) async throws {
    let plan = try await device.store.pendingChanges()
    let batch = CloudOutboundBatch(
      operations: plan.operations.filter { !omittingFiles || !$0.id.name.hasPrefix("a-") },
      zonesToSave: plan.zonesToSave
    )
    let result = try await device.server.send(batch, failures: [:])
    // Keep the fetch position, so the next fetch reports only what it hasn't yet.
    let sent = CloudSentBatch(
      id: result.id, items: result.items, databaseEvents: result.databaseEvents,
      engineState: try await device.store.loadEngineState()
    )
    try await device.store.stage(.sent(sent), outbound: batch)
    try await device.store.applyStaged(sent.id)
  }

  private func assertUploadsAgain(
    _ expected: Bool, on device: AttachmentClient, _ label: String,
    file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let storage = try await snapshot(device.library, device.namespace)
    XCTAssertEqual(storage.publications.contains(where: \.uploadsAgain), expected, label, file: file, line: line)
  }

  /// A complete inventory leaves deleted records out instead of reporting them.
  func testUndoThenACompleteInventoryKeepsTheAttachment() async throws {
    for onCreator in [true, false] {
      let (creator, peer) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      let deleter = onCreator ? creator : peer
      let before = try await deleter.library.checkedSnapshot(sortedBy: .manual)
      let snip = try XCTUnwrap(before.snips.first)
      _ = try await deleter.library.perform(.delete(ids: [snip.id]), sortedBy: .manual)
      _ = try await deleter.server.send(deleter.store.pendingChanges(), failures: [:])
      _ = try await deleter.library.perform(.restore(snips: [snip]), sortedBy: .manual)
      let device = try reopened(deleter)
      try await device.store.prepareInitialFetch()
      try await device.transport.start(state: nil)
      let fetched = try await device.transport.fetch(scope: .all)
      let complete = CloudFetchedBatch(
        id: fetched.id,
        items: fetched.items.filter { if case .deleted = $0 { false } else { true } },
        databaseEvents: fetched.databaseEvents, zoneEvents: fetched.zoneEvents,
        engineState: fetched.engineState, isInitialFetch: true
      )
      XCTAssertLessThan(complete.items.count, fetched.items.count)
      try await device.store.stage(.fetched(complete), outbound: nil)
      try await device.store.applyStaged(complete.id)
      try await device.transport.confirmApplied(complete.id)

      try await assertAttachmentKept(
        snip, device: device, other: onCreator ? peer : creator, label: "onCreator=\(onCreator)")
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

    static let partial: [Self] = [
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

  private func assertUndoKeepsAttachment(
    onCreator: Bool, stage: DeleteStage, failing: FailedDelete? = nil,
    otherSyncsDeletionFirst: Bool = false,
    file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let label = "\(stage), failing=\(failing.map { "\($0)" } ?? "none")"
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    var device = onCreator ? creator : peer
    let other = onCreator ? peer : creator
    let before = try await device.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(before.snips.first)
    XCTAssertEqual(snip.attachments.count, 1, label, file: file, line: line)
    let published = try await snapshot(device.library, device.namespace)
    let fileRecord = try XCTUnwrap(published.publications.first)
    let failures: [CloudRecordID: CloudOperationFailure] = switch failing {
    case .snip: [.snip(snip.id, in: CloudZoneID(name: "data", ownerName: "owner")): .networkUnavailable]
    case .file: [CloudAttachmentRecordCodec.recordID(fileRecord.metadataIdentity): .networkUnavailable]
    case nil: [:]
    }
    let undo = { (client: AttachmentClient) in
      if otherSyncsDeletionFirst { try await self.settle(other) }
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
      if stage == .resultLostThenFullFetch {
        try await device.store.clearEngineState()
        let state = try await device.store.loadEngineState()
        XCTAssertNil(state, label, file: file, line: line)
      }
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
      let sent = try await device.sync.sendPendingUntilSettled()
      XCTAssertTrue(sent.settled, label, file: file, line: line)
      try await undo(device)
    }

    try await assertAttachmentKept(snip, device: device, other: other, label: label, file: file, line: line)
  }

  private func settle(
    _ client: AttachmentClient, _ label: String = "", file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    try await client.sync.fetchRemote()
    let outcome = try await client.sync.sendPendingUntilSettled()
    XCTAssertNil(outcome.issue, label, file: file, line: line)
    XCTAssertTrue(outcome.settled, label, file: file, line: line)
  }

  /// Settles both devices and opens the file on each.
  private func assertAttachmentKept(
    _ snip: Snip, device: AttachmentClient, other: AttachmentClient, label: String,
    file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    for client in [device, other, device] { try await settle(client, label, file: file, line: line) }
    let stored = try await device.library.cloudFullStorageSnapshot(namespaceKey: device.namespace.namespaceKey)
    XCTAssertEqual(stored.pendingDeletes, [], "\(label): no deletion stays queued", file: file, line: line)
    let types = await device.server.storedRecordTypes(in: CloudZoneID(name: "data", ownerName: "owner"))
    XCTAssertEqual(types.filter { $0 == CloudAttachmentRecordCodec.metadataRecordType }.count, 1,
      "\(label): iCloud holds one record for the file", file: file, line: line)
    for (name, client) in [("device", device), ("other", other)] {
      let kept = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(kept.snips.map(\.id), [snip.id], "\(label), \(name)", file: file, line: line)
      let files = kept.snips.flatMap(\.attachments)
      XCTAssertEqual(files.map(\.fileName), snip.attachments.map(\.fileName),
        "\(label), \(name)", file: file, line: line)
      let storage = try await snapshot(client.library, client.namespace)
      for attachment in files {
        guard let record = storage.publications.first(where: { $0.metadata.attachmentID == attachment.id })
        else {
          XCTFail("\(label), \(name): the file has no sync record", file: file, line: line)
          continue
        }
        let payloadID = CloudAttachmentRecordCodec.recordID(record.metadata.payloadIdentity)
        let payload = await client.server.asset(for: payloadID, field: CloudAttachmentRecordCodec.assetField)
        XCTAssertNotNil(payload, "\(label), \(name): iCloud holds the file", file: file, line: line)
        let downloads = CloudAttachmentTransferCoordinator(
          library: client.library, namespace: client.namespace, payloadZone: payloadID.zone,
          transport: client.transport, maximumCacheBytes: 1_024
        )
        let opened = try await downloads.prepare(attachmentID: attachment.id, for: .open)
        XCTAssertEqual(try Data(contentsOf: opened), Data("original payload".utf8),
          "\(label), \(name)", file: file, line: line)
      }
    }
  }
}
