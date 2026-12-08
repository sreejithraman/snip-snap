import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudAttachmentTransferTests {
  // 5b: removing the first of two attachments moves the second. The second is removed before
  // that move syncs, so CloudKit still holds its published metadata.
  func testRemovingAnAttachmentWhosePositionSaveIsPendingDeletesItsMetadataBeforeItsPayload() async throws {
    let setup = try await makeRemovedPublishedAttachmentFixture()
    let fixture = setup.fixture
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let moved = setup.remaining
    let metadataBase = try CloudRecordShadow(data: XCTUnwrap(
      moved.metadataShadowData,
      "The moved attachment must keep its published metadata shadow."
    ))
    let payloadBase = try CloudRecordShadow(data: XCTUnwrap(
      moved.payloadShadowData,
      "The moved attachment must keep its accepted payload shadow."
    ))
    let payloadID = CloudAttachmentRecordCodec.recordID(moved.metadata.payloadIdentity)
    try await keepAttachments([], ofSnip: moved.metadata.snipID, in: fixture.library)

    let plan = try await fixture.store.pendingChanges()

    XCTAssertTrue(
      plan.operations.contains(.delete(
        CloudAttachmentRecordCodec.recordID(moved.metadataIdentity),
        base: metadataBase
      )),
      "CloudKit still holds the moved attachment's metadata, so removing it must delete that metadata."
    )
    XCTAssertFalse(
      plan.operations.contains(where: { $0.id == payloadID }),
      "The payload must wait until CloudKit accepts the metadata delete."
    )
    let removed = try await snapshot(fixture.library, fixture.namespace)
    let removedMoved = try XCTUnwrap(
      removed.publications.first(where: {
        $0.metadata.attachmentID == moved.metadata.attachmentID
      }),
      "The removed attachment must keep its publication until its metadata delete is accepted."
    )
    XCTAssertFalse(removedMoved.isLocallyPresent, "The publication must record the removal.")
    XCTAssertFalse(
      removed.cleanups.contains(where: { $0.identity == moved.metadata.payloadIdentity }),
      "Nothing may owe the payload a cleanup while published metadata names it."
    )

    let reopenedLibrary = try SwiftDataSnipLibrary(
      storeURL: fixture.root.appendingPathComponent("store")
    )
    let reopened = try await snapshot(reopenedLibrary, fixture.namespace)
    XCTAssertEqual(reopened, removed, "The removed publication must survive a reopen unchanged.")

    try await reopenedLibrary.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [.metadataDeleteAccepted(
        attachmentID: moved.metadata.attachmentID,
        expectedRevision: removedMoved.revision
      )]
    )

    let deleted = try await snapshot(reopenedLibrary, fixture.namespace)
    XCTAssertFalse(
      deleted.publications.contains(where: {
        $0.metadata.attachmentID == moved.metadata.attachmentID
      }),
      "An accepted metadata delete must retire the publication."
    )
    XCTAssertEqual(
      deleted.cleanups.filter { $0.identity == moved.metadata.payloadIdentity }.count,
      1,
      "The accepted delete must owe exactly one cleanup for this payload."
    )
    let cleanup = try XCTUnwrap(
      deleted.cleanups.first(where: { $0.identity == moved.metadata.payloadIdentity }),
      "An accepted metadata delete must owe the payload its cleanup."
    )
    XCTAssertEqual(
      cleanup.shadowData,
      moved.payloadShadowData,
      "The cleanup must delete from the accepted payload shadow."
    )
    XCTAssertNil(cleanup.blockedByAttachmentID, "No replacement waits at the removed location.")
    let reopenedStore = CloudFullSyncPersistence(
      library: reopenedLibrary,
      namespace: fixture.namespace,
      dataZone: CloudZoneID(name: "data", ownerName: "owner"),
      payloadZone: CloudZoneID(name: "payload", ownerName: "owner")
    )
    let next = try await reopenedStore.pendingChanges()
    XCTAssertTrue(
      next.operations.contains(.delete(payloadID, base: payloadBase)),
      "Once the metadata is gone, the next plan must delete the payload."
    )
  }

  // 5b across devices: client 1 removes A, plans the move of B offline, then removes B.
  func testRemovingBothAttachmentsBeforeTheMoveSyncsLeavesNoAttachmentOnTheOtherDevice() async throws {
    let client = try await makeAttachmentClient(fileNames: ["first", "second"])
    defer { try? FileManager.default.removeItem(at: client.root) }
    // The first sync accepts the payloads; the second publishes the metadata that names them.
    try await client.sync.fetchThenSend()
    try await client.sync.fetchThenSend()
    // Consume our published metadata so a later fetch cannot mask the removal's pending phase.
    try await client.sync.fetchRemote()
    let published = try await snapshot(client.library, client.namespace)
    XCTAssertEqual(published.publications.count, 2, "Client 1 must publish both attachments.")
    XCTAssertTrue(
      published.publications.allSatisfy(\.metadataAccepted),
      "Client 1 must publish both attachments' metadata."
    )
    let ordered = published.publications.sorted { $0.metadata.position < $1.metadata.position }
    let first = try XCTUnwrap(ordered.first, "Client 1 must publish the first attachment.")
    let second = try XCTUnwrap(ordered.last, "Client 1 must publish the second attachment.")
    let other = try attachmentClient(
      root: client.root,
      storeURL: client.root.appendingPathComponent("other.store"),
      namespace: client.namespace,
      server: client.server,
      snipID: client.snipID
    )
    try await other.sync.fetchRemote()
    let received = try await other.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(
      received.snips.first(where: { $0.id == client.snipID })?.attachments.count,
      2,
      "Client 2 must receive both attachments."
    )

    try await keepAttachments([second.metadata.attachmentID], ofSnip: client.snipID, in: client.library)
    _ = try await client.store.pendingChanges()
    try await keepAttachments([], ofSnip: client.snipID, in: client.library)
    for _ in 0..<3 { try await client.sync.fetchThenSend() }
    try await other.sync.fetchRemote()

    for publication in [first, second] {
      let metadataRecord = await client.server.fullSnapshot(
        for: CloudAttachmentRecordCodec.recordID(publication.metadataIdentity)
      )
      XCTAssertNil(metadataRecord, "\(publication.metadata.fileName)'s metadata must leave CloudKit.")
      let payloadRecord = await client.server.fullSnapshot(
        for: CloudAttachmentRecordCodec.recordID(publication.metadata.payloadIdentity)
      )
      XCTAssertNil(payloadRecord, "\(publication.metadata.fileName)'s payload must leave CloudKit.")
    }
    let otherLocal = try await other.library.checkedSnapshot(sortedBy: .manual)
    let otherSnip = try XCTUnwrap(
      otherLocal.snips.first(where: { $0.id == client.snipID }),
      "Client 2 must keep the snip."
    )
    XCTAssertEqual(otherSnip.attachments, [], "Client 2 must drop both attachments.")
    let otherStorage = try await snapshot(other.library, other.namespace)
    XCTAssertEqual(otherStorage.publications, [], "Client 2 must keep no publication.")
  }

  // 4a: the user restores an attachment with a local file while its metadata delete is in
  // flight. The delete lands, then its result comes back.
  func testRestoringAnAttachmentWhileItsDeleteIsInFlightKeepsSyncing() async throws {
    let held = try await makeHeldMetadataDelete()
    let client = held.client
    defer { try? FileManager.default.removeItem(at: client.root) }
    try await restoreSnip(held.snip, in: client.library)
    _ = try await client.store.pendingChanges()

    try await client.store.stage(.sent(held.sent), outbound: held.outbound)
    do {
      try await client.store.applyStaged(held.sent.id)
    } catch {
      return XCTFail("The delete's result must apply to the restored attachment, not throw \(error).")
    }
    try await client.transport.confirmApplied(held.sent.id)

    let text = "edited after the restore"
    try await editText(ofSnip: client.snipID, to: text, in: client.library)
    try await client.sync.fetchThenSend()
    try await client.sync.fetchThenSend()
    try await assertRestoreRepublished(held, in: client, text: text)
  }

  // 4b: the same restore on a device that only downloaded the attachment. It cannot republish
  // without the bytes, so the delete wins as soon as its result comes back.
  func testRestoringADownloadedAttachmentWhileItsDeleteIsInFlightCleansUpItsPayload() async throws {
    let pair = try await makeDownloadedAttachmentPair()
    defer { try? FileManager.default.removeItem(at: pair.root) }
    let kept = pair.first
    let restored = pair.second
    let beforeRemoval = try await pair.receiverLibrary.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(
      beforeRemoval.snips.first(where: { $0.id == pair.snipID }),
      "Client 2 must hold the snip."
    )
    try await editDownloadedAttachments(pair, keeping: [kept.id])
    let outbound = try await pair.receiverStore.pendingChanges()
    let metadataID = CloudAttachmentRecordCodec.recordID(restored.metadataIdentity)
    XCTAssertTrue(
      outbound.operations.contains(where: { operation in
        if case .delete(let id, _) = operation { id == metadataID } else { false }
      }),
      "Removing the attachment must plan its metadata delete."
    )
    let sent = try await pair.assetFetches.send(outbound)
    XCTAssertTrue(sent.items.contains(.deleted(metadataID)))
    let deletedRecord = await pair.server.fullSnapshot(for: metadataID)
    XCTAssertNil(deletedRecord, "CloudKit must apply the delete before its result comes back.")
    try await restoreSnip(snip, in: pair.receiverLibrary)
    _ = try await pair.receiverStore.pendingChanges()
    let restoredStorage = try await snapshot(pair.receiverLibrary, pair.namespace)
    let restoredPublication = try publication(of: restored.id, in: restoredStorage)
    let payloadID = CloudAttachmentRecordCodec.recordID(restoredPublication.metadata.payloadIdentity)
    XCTAssertTrue(
      restoredPublication.isLocallyPresent && restoredPublication.metadataAccepted,
      "The restore must bring back the published attachment with nothing to send."
    )

    try await pair.receiverStore.stage(.sent(sent), outbound: outbound)
    try await pair.receiverStore.applyStaged(sent.id)
    try await pair.assetFetches.confirmApplied(sent.id)

    let settled = try await snapshot(pair.receiverLibrary, pair.namespace)
    XCTAssertFalse(
      settled.publications.contains(where: { $0.metadata.attachmentID == restored.id }),
      "CloudKit applied the delete and this device holds no bytes to republish, so the delete must win now."
    )
    let local = try await pair.receiverLibrary.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(
      local.snips.first(where: { $0.id == pair.snipID })?.attachments.map(\.id),
      [kept.id],
      "The snip must drop the attachment CloudKit no longer has."
    )

    try await pair.receiver.fetchRemote()

    let fetched = try await snapshot(pair.receiverLibrary, pair.namespace)
    XCTAssertEqual(
      fetched.publications,
      settled.publications,
      "Fetching this device's own delete must change nothing."
    )
    let fetchedLocal = try await pair.receiverLibrary.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(
      fetchedLocal.snips.first(where: { $0.id == pair.snipID })?.attachments.map(\.id),
      [kept.id],
      "Fetching this device's own delete must not change the snip."
    )

    let assetBeforeCleanup = await pair.server.asset(for: payloadID, field: CloudAttachmentRecordCodec.assetField)
    XCTAssertNotNil(assetBeforeCleanup, "The metadata delete must leave the payload for a separate send.")
    try await pair.receiver.sendPendingUntilSettled()
    let payloadAfterCleanup = await pair.server.fullSnapshot(for: payloadID)
    let assetAfterCleanup = await pair.server.asset(for: payloadID, field: CloudAttachmentRecordCodec.assetField)
    XCTAssertNil(payloadAfterCleanup, "The deleting client must clean up the old payload with the uploader idle.")
    XCTAssertNil(assetAfterCleanup, "The payload's server asset must be gone.")
  }

  // 4c: the delete's result is staged, the user restores the attachment, and the app relaunches
  // before the staged batch applies.
  func testAStagedDeleteAcknowledgementAppliedAfterARestoreReplans() async throws {
    let held = try await makeHeldMetadataDelete()
    let client = held.client
    defer { try? FileManager.default.removeItem(at: client.root) }
    try await client.store.stage(.sent(held.sent), outbound: held.outbound)
    try await restoreSnip(held.snip, in: client.library)
    try await client.library.reconcileCloudAttachments(
      namespaceKey: client.namespace.namespaceKey,
      metadataZoneName: "data",
      metadataOwnerName: "owner",
      payloadZoneName: "payload",
      payloadOwnerName: "owner"
    )
    let relaunched = try reopened(client)

    do {
      try await relaunched.store.applyStaged(held.sent.id)
    } catch {
      return XCTFail("A delete's result staged before the restore must replan, not throw \(error).")
    }

    let text = "edited after the relaunch"
    try await editText(ofSnip: client.snipID, to: text, in: relaunched.library)
    try await relaunched.sync.fetchThenSend()
    try await relaunched.sync.fetchThenSend()
    try await assertRestoreRepublished(held, in: relaunched, text: text)
  }

  // 4a and 4c already left staged batches on devices. An older build stored the delete's result
  // as accepted, which the restored attachment refuses on every replay.
  func testADeleteAcknowledgementStuckByAnOlderBuildReplansOnTheFirstSyncAfterUpgrade() async throws {
    let held = try await makeHeldMetadataDelete()
    let client = held.client
    defer { try? FileManager.default.removeItem(at: client.root) }
    try await restoreSnip(held.snip, in: client.library)
    _ = try await client.store.pendingChanges()
    let restoredStorage = try await snapshot(client.library, client.namespace)
    let restored = try XCTUnwrap(
      restoredStorage.publications.first,
      "The restored attachment must keep its publication."
    )
    XCTAssertTrue(restored.isLocallyPresent, "The restore must bring the attachment back.")
    try await client.store.stage(.sent(held.sent), outbound: held.outbound)
    let staged = try await client.store.stagedBatches()
    let batch = try XCTUnwrap(
      staged.first(where: { $0.batchID == held.sent.id }),
      "The delete's result must be staged."
    )
    let legacyBatch = stagedByAnOlderBuild(
      batch,
      attachmentTransitions: [.metadataDeleteAccepted(
        attachmentID: restored.metadata.attachmentID,
        expectedRevision: restored.revision
      )]
    )
    try await client.library.replaceStagedCloudFullBatch(legacyBatch)
    do {
      _ = try await client.library.commitCloudFullBatch(legacyBatch)
      XCTFail("The legacy transition must reproduce the old build's stuck batch.")
    } catch let error as CloudAttachmentStorageError {
      XCTAssertEqual(error, .staleTransition, "A present row must reject the legacy delete acceptance.")
    }
    let upgraded = try reopened(client)
    let persisted = try await upgraded.store.stagedBatches()
    XCTAssertEqual(persisted, [legacyBatch], "The upgrade must start with the exact stuck batch on disk.")

    do {
      try await upgraded.sync.fetchThenSendOneBatch()
    } catch {
      return XCTFail("The first sync after upgrading must replan the stuck batch, not throw \(error).")
    }

    let remaining = try await upgraded.store.stagedBatches()
    XCTAssertEqual(remaining, [], "The first sync must commit the replanned batch.")
    let firstSyncStorage = try await snapshot(upgraded.library, upgraded.namespace)
    let firstSyncPublication = try XCTUnwrap(
      firstSyncStorage.publications.first,
      "The first sync must retain the restored attachment."
    )
    XCTAssertNotEqual(
      firstSyncPublication.metadata.attachmentID,
      restored.metadata.attachmentID,
      "The first sync must remap the restored attachment and make progress."
    )
    let freshPayload = firstSyncPublication.metadata.payloadIdentity
    XCTAssertNotEqual(freshPayload, restored.metadata.payloadIdentity)
    XCTAssertTrue(firstSyncPublication.payloadAccepted)
    XCTAssertFalse(firstSyncPublication.metadataAccepted)
    let freshPayloadRecord = await upgraded.server.fullSnapshot(
      for: CloudAttachmentRecordCodec.recordID(freshPayload)
    )
    XCTAssertNotNil(freshPayloadRecord, "The first sync must upload the restored attachment's fresh payload.")
    let metadataID = CloudAttachmentRecordCodec.recordID(firstSyncPublication.metadataIdentity)
    let firstSyncMetadata = await upgraded.server.fullSnapshot(for: metadataID)
    XCTAssertNil(firstSyncMetadata, "The first sync must leave the restored metadata pending.")

    let text = "edited after the upgrade"
    try await editText(ofSnip: client.snipID, to: text, in: upgraded.library)
    try await upgraded.sync.fetchThenSendOneBatch()
    let metadata = try await serverAttachmentMetadata(metadataID, on: upgraded.server)
    XCTAssertEqual(metadata.payloadIdentity, freshPayload)
    try await assertRestoreRepublished(held, in: upgraded, text: text)
  }

  /// Client 1 publishes one attachment from a local file, removes it, and sends the metadata
  /// delete. CloudKit applies the delete, and its result has not come back yet.
  private func makeHeldMetadataDelete() async throws -> HeldMetadataDelete {
    let client = try await makeAttachmentClient(fileNames: ["restored"])
    // The first sync accepts the payload; the second publishes the metadata that names it.
    try await client.sync.fetchThenSend()
    try await client.sync.fetchThenSend()
    let publishedStorage = try await snapshot(client.library, client.namespace)
    let published = try XCTUnwrap(publishedStorage.publications.first, "The fixture must publish its attachment.")
    XCTAssertTrue(published.metadataAccepted, "The fixture must publish its attachment's metadata.")
    let local = try await client.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(
      local.snips.first(where: { $0.id == client.snipID }),
      "The fixture must keep its snip."
    )
    try await keepAttachments([], ofSnip: client.snipID, in: client.library)
    let outbound = try await client.store.pendingChanges()
    let metadataID = CloudAttachmentRecordCodec.recordID(published.metadataIdentity)
    XCTAssertTrue(
      outbound.operations.contains(where: { operation in
        if case .delete(let id, _) = operation { id == metadataID } else { false }
      }),
      "Removing the attachment must plan its metadata delete."
    )
    let sent = try await client.transport.send(outbound)
    let deletedRecord = await client.server.fullSnapshot(for: metadataID)
    XCTAssertNil(deletedRecord, "CloudKit must apply the delete before its result comes back.")
    return HeldMetadataDelete(
      client: client,
      published: published,
      snip: snip,
      outbound: outbound,
      sent: sent
    )
  }

  /// The restore republished the attachment under a new identity, and text kept syncing.
  private func assertRestoreRepublished(
    _ held: HeldMetadataDelete,
    in client: AttachmentClient,
    text: String,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    let staged = try await client.store.stagedBatches()
    XCTAssertEqual(staged, [], "No staged batch may stay stuck.", file: file, line: line)
    let storedText = await client.server.storedTextValues()
    XCTAssertTrue(storedText.contains(text), "Text edits after the restore must sync.", file: file, line: line)
    let storage = try await snapshot(client.library, client.namespace)
    let republished = try XCTUnwrap(
      storage.publications.first,
      "The restored attachment must keep a publication.",
      file: file,
      line: line
    )
    XCTAssertNotEqual(
      republished.metadata.attachmentID,
      held.published.metadata.attachmentID,
      "CloudKit applied the delete, so the restore must republish under a new identity.",
      file: file,
      line: line
    )
    XCTAssertTrue(republished.metadataAccepted, "The republished metadata must be accepted.", file: file, line: line)
    let record = await client.server.fullSnapshot(
      for: CloudAttachmentRecordCodec.recordID(republished.metadataIdentity)
    )
    XCTAssertNotNil(record, "CloudKit must hold the republished metadata.", file: file, line: line)
    let local = try await client.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(
      local.snips.first(where: { $0.id == client.snipID })?.attachments.map(\.id),
      [republished.metadata.attachmentID],
      "The snip must list the restored attachment.",
      file: file,
      line: line
    )
  }

  /// The staged batch as an older build stored it, with these attachment transitions.
  private func stagedByAnOlderBuild(
    _ batch: CloudFullBatchCommit,
    attachmentTransitions: [CloudAttachmentTransition]
  ) -> CloudFullBatchCommit {
    CloudFullBatchCommit(
      namespaceKey: batch.namespaceKey,
      batchID: batch.batchID,
      expectedEngineState: batch.expectedEngineState,
      nextEngineState: batch.nextEngineState,
      nextEnrollment: batch.nextEnrollment,
      expectedNamespaceRevision: batch.expectedNamespaceRevision,
      nextNamespaceState: batch.nextNamespaceState,
      rawBatchData: batch.rawBatchData,
      outboundBindings: batch.outboundBindings,
      recoveryInputs: batch.recoveryInputs,
      recoveryChanges: batch.recoveryChanges,
      recoveryReviews: batch.recoveryReviews,
      graphRepairs: batch.graphRepairs,
      settledDeleteIdentities: batch.settledDeleteIdentities,
      attachmentTransitions: attachmentTransitions,
      items: batch.items
    )
  }
}

private struct HeldMetadataDelete {
  let client: AttachmentClient
  let published: CloudAttachmentPublication
  let snip: Snip
  let outbound: CloudOutboundBatch
  let sent: CloudSentBatch
}
