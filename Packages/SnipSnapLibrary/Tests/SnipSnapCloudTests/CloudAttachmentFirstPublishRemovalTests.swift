import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudAttachmentTransferTests {
  // 5: the user removes an attachment while its first metadata save is in flight. The save lands.
  func testRemovingAnAttachmentDuringItsFirstMetadataSaveLeavesNoAttachmentAnywhere() async throws {
    try await assertRemovalDuringTheFirstMetadataSaveLeavesNoAttachment(relaunching: false)
  }

  func testRemovingAnAttachmentDuringItsFirstMetadataSaveKeepsItsPublicationAcrossARelaunch() async throws {
    try await assertRemovalDuringTheFirstMetadataSaveLeavesNoAttachment(relaunching: true)
  }

  func testRemovalAfterReplacingBytesDuringFirstMetadataSaveDeletesMetadataBeforePayload() async throws {
    let owner = try await makeAttachmentClient(fileNames: ["original"])
    defer { try? FileManager.default.removeItem(at: owner.root) }
    try await owner.sync.fetchThenSendOneBatch()
    let accepted = try await snapshot(owner.library, owner.namespace)
    let original = try XCTUnwrap(accepted.publications.first)
    let attachmentID = original.metadata.attachmentID
    let metadataID = CloudAttachmentRecordCodec.recordID(original.metadataIdentity)
    let oldPayloadID = CloudAttachmentRecordCodec.recordID(original.metadata.payloadIdentity)
    let durableFile = try XCTUnwrap(original.localSourceURL)
    let originalBytes = Data("original payload".utf8)
    XCTAssertTrue(original.payloadAccepted)
    XCTAssertFalse(original.metadataAccepted)

    let outbound = try await owner.store.pendingChanges()
    guard case .save(let draft)? = outbound.operations.first(where: { $0.id == metadataID }) else {
      return XCTFail("Expected the first metadata save.")
    }
    XCTAssertNil(draft.base)
    let sent = try await owner.transport.send(outbound)
    guard case .saved? = sent.items.first(where: { $0.id == metadataID }) else {
      return XCTFail("The server must accept the first metadata save before the local edits.")
    }

    let replacementBytes = Data("replacement payload".utf8)
    try replacementBytes.write(to: durableFile)
    _ = try await owner.store.pendingChanges()
    let queued = try await snapshot(owner.library, owner.namespace)
    let replacement = try publication(of: attachmentID, in: queued)
    let replacementPayloadID = CloudAttachmentRecordCodec.recordID(replacement.metadata.payloadIdentity)
    XCTAssertNotEqual(replacementPayloadID, oldPayloadID)
    XCTAssertFalse(replacement.payloadAccepted)
    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(replacement.sourceURL)), replacementBytes)

    try await keepAttachments([], ofSnip: owner.snipID, in: owner.library)
    _ = try await owner.store.pendingChanges()
    try await owner.store.stage(.sent(sent), outbound: outbound)
    try await owner.store.applyStaged(sent.id)
    try await owner.transport.confirmApplied(sent.id)

    let wireMetadata = try await serverAttachmentMetadata(metadataID, on: owner.server)
    XCTAssertEqual(wireMetadata.payloadIdentity, original.metadata.payloadIdentity)
    let originalPayload = await owner.server.fullSnapshot(for: oldPayloadID)
    XCTAssertNotNil(originalPayload)
    let originalAsset = await owner.server.asset(for: oldPayloadID, field: CloudAttachmentRecordCodec.assetField)
    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(originalAsset)), originalBytes)

    let peer = try attachmentClient(
      root: owner.root,
      storeURL: owner.root.appendingPathComponent("peer.store"),
      namespace: owner.namespace,
      server: owner.server,
      snipID: owner.snipID
    )
    try await peer.sync.fetchRemote()
    let visible = try await snapshot(peer.library, peer.namespace)
    XCTAssertEqual(visible.publications.map(\.metadata.attachmentID), [attachmentID])
    XCTAssertNil(visible.publications.first?.localSourceURL)
    XCTAssertTrue(visible.cacheEntries.isEmpty)

    try await owner.sync.sendOneBatch()

    let metadataAfterSend = await owner.server.fullSnapshot(for: metadataID)
    let oldPayloadAfterSend = await owner.server.fullSnapshot(for: oldPayloadID)
    let replacementAfterSend = await owner.server.fullSnapshot(for: replacementPayloadID)
    XCTAssertNil(metadataAfterSend, "The first send must delete the published metadata.")
    XCTAssertNotNil(oldPayloadAfterSend, "The original payload must survive the metadata delete batch.")
    XCTAssertNil(replacementAfterSend, "The abandoned replacement must never upload.")

    try await peer.sync.fetchRemote()
    let afterFirstSend = try await peer.library.checkedSnapshot(sortedBy: .manual)
    let peerSnip = try XCTUnwrap(afterFirstSend.snips.first { $0.id == peer.snipID })
    if peerSnip.attachments.contains(where: { $0.id == attachmentID }) {
      let transfers = CloudAttachmentTransferCoordinator(
        library: peer.library,
        namespace: peer.namespace,
        payloadZone: oldPayloadID.zone,
        transport: peer.transport,
        maximumCacheBytes: 1_024
      )
      do {
        let opened = try await transfers.prepare(attachmentID: attachmentID, for: .open)
        XCTAssertEqual(try Data(contentsOf: opened), originalBytes)
      } catch CloudAttachmentStorageError.missingPayload {
        XCTFail("The peer could still see the attachment, but opening it failed with missingPayload.")
      }
    }

    try await owner.sync.sendPendingUntilSettled()
    try await peer.sync.fetchRemote()

    for id in [metadataID, oldPayloadID, replacementPayloadID] {
      let record = await owner.server.fullSnapshot(for: id)
      XCTAssertNil(record, "The removed attachment's records must all be gone after cleanup.")
    }
    let replacementOperations = await owner.server.acceptedOperationCount(for: replacementPayloadID)
    XCTAssertEqual(replacementOperations, 0)
    let settledOwner = try await snapshot(owner.library, owner.namespace)
    let settledPeer = try await snapshot(peer.library, peer.namespace)
    XCTAssertTrue(settledOwner.publications.isEmpty)
    XCTAssertTrue(settledOwner.cleanups.isEmpty)
    XCTAssertTrue(settledPeer.publications.isEmpty)
    let peerLibrary = try await peer.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(peerLibrary.snips.first { $0.id == peer.snipID }?.attachments, [])
  }

  func testFetchingFirstMetadataAfterLostAcknowledgementReleasesTheReplacedPayload() async throws {
    enum Interruption: Error { case beforeStaging }

    let owner = try await makeAttachmentClient(fileNames: ["original"])
    defer { try? FileManager.default.removeItem(at: owner.root) }
    try await owner.sync.fetchThenSendOneBatch()
    let firstUpload = try await snapshot(owner.library, owner.namespace)
    let original = try XCTUnwrap(firstUpload.publications.first)
    let attachmentID = original.metadata.attachmentID
    let metadataID = CloudAttachmentRecordCodec.recordID(original.metadataIdentity)
    let oldPayload = original.metadata.payloadIdentity
    let oldPayloadID = CloudAttachmentRecordCodec.recordID(oldPayload)
    let oldShadow = try XCTUnwrap(original.payloadShadowData)
    let durableFile = try XCTUnwrap(original.localSourceURL)
    XCTAssertTrue(original.payloadAccepted)
    XCTAssertFalse(original.metadataAccepted)
    let metadataBeforeReplacement = await owner.server.fullSnapshot(for: metadataID)
    XCTAssertNil(metadataBeforeReplacement)

    let replacementBytes = Data("replacement payload".utf8)
    try replacementBytes.write(to: durableFile)
    try await owner.sync.sendOneBatch()
    let secondUpload = try await snapshot(owner.library, owner.namespace)
    let replacement = try publication(of: attachmentID, in: secondUpload)
    let replacementPayload = replacement.metadata.payloadIdentity
    XCTAssertNotEqual(replacementPayload, oldPayload)
    XCTAssertTrue(replacement.payloadAccepted)
    XCTAssertFalse(replacement.metadataAccepted)
    XCTAssertEqual(replacement.priorPayloadIdentity, oldPayload)
    XCTAssertEqual(replacement.priorPayloadShadowData, oldShadow)
    XCTAssertTrue(secondUpload.cleanups.isEmpty)

    do {
      try await owner.sync.sendOneBatch(beforeApply: { throw Interruption.beforeStaging })
      XCTFail("Expected to lose the first metadata acknowledgement before staging.")
    } catch Interruption.beforeStaging {}
    let staged = try await owner.store.stagedBatches()
    XCTAssertTrue(staged.isEmpty)
    let saved = try await serverAttachmentMetadata(metadataID, on: owner.server)
    XCTAssertEqual(saved.payloadIdentity, replacementPayload)

    let relaunched = try reopened(owner)
    try await relaunched.sync.fetchRemote()

    let fetched = try await snapshot(relaunched.library, relaunched.namespace)
    let adopted = fetched.publications.first { $0.metadata.attachmentID == attachmentID }
    XCTAssertTrue(adopted?.metadataAccepted == true)
    XCTAssertEqual(adopted?.metadata.payloadIdentity, replacementPayload)
    XCTAssertEqual(adopted?.localSourceURL, durableFile)
    XCTAssertNil(adopted?.priorPayloadIdentity, "Fetched metadata naming the replacement must release the prior payload.")
    XCTAssertEqual(fetched.cleanups.map(\.identity), [oldPayload])
    XCTAssertEqual(fetched.cleanups.first { $0.identity == oldPayload }?.shadowData, oldShadow)

    let oldAssetBeforeCleanup = await owner.server.asset(for: oldPayloadID, field: CloudAttachmentRecordCodec.assetField)
    XCTAssertNotNil(oldAssetBeforeCleanup)
    try await relaunched.sync.sendOneBatch()

    let oldRecord = await owner.server.fullSnapshot(for: oldPayloadID)
    let oldAsset = await owner.server.asset(for: oldPayloadID, field: CloudAttachmentRecordCodec.assetField)
    XCTAssertNil(oldRecord, "The normal cleanup send must delete the replaced payload record.")
    XCTAssertNil(oldAsset, "The normal cleanup send must delete the replaced payload asset.")
    let wireRecord = await owner.server.fullSnapshot(for: metadataID)
    let wireMetadata = wireRecord.flatMap { try? CloudAttachmentRecordCodec.metadata(from: $0) }
    XCTAssertEqual(wireMetadata?.payloadIdentity, replacementPayload)

    let peer = try attachmentClient(
      root: owner.root,
      storeURL: owner.root.appendingPathComponent("peer.store"),
      namespace: owner.namespace,
      server: owner.server,
      snipID: owner.snipID
    )
    try await peer.sync.fetchRemote()
    let peerStorage = try await snapshot(peer.library, peer.namespace)
    XCTAssertTrue(peerStorage.cacheEntries.isEmpty)
    XCTAssertNil(peerStorage.publications.first?.localSourceURL)
    let transfers = CloudAttachmentTransferCoordinator(
      library: peer.library,
      namespace: peer.namespace,
      payloadZone: oldPayloadID.zone,
      transport: peer.transport,
      maximumCacheBytes: 1_024
    )
    let opened = try await transfers.prepare(attachmentID: attachmentID, for: .open)
    XCTAssertEqual(try Data(contentsOf: opened), replacementBytes)
    XCTAssertEqual(try Data(contentsOf: durableFile), replacementBytes)
  }

  func testUnknownMetadataSaveAfterQueuingReplacementBytesDoesNotReportASyncIssue() async throws {
    for includeUnrelatedFailure in [false, true] {
      let client = try await makeAttachmentClient(fileNames: ["first", "second"])
      defer { try? FileManager.default.removeItem(at: client.root) }
      try await client.sync.fetchThenSend()
      try await client.sync.fetchThenSend()
      let published = try await snapshot(client.library, client.namespace)
      let attachments = published.publications.sorted { $0.metadata.position < $1.metadata.position }
      let first = try XCTUnwrap(attachments.first)
      let second = try XCTUnwrap(attachments.last)
      let attachmentID = second.metadata.attachmentID
      let metadataID = CloudAttachmentRecordCodec.recordID(second.metadataIdentity)
      let snipID = CloudRecordID.snip(client.snipID, in: metadataID.zone)
      try await keepAttachments([attachmentID, first.metadata.attachmentID], ofSnip: client.snipID, in: client.library)
      if includeUnrelatedFailure {
        try await editText(ofSnip: client.snipID, to: "an unrelated edit", in: client.library)
        await client.transport.failNextSentItem(snipID, failure: .accessDenied)
      }
      let outbound = try await client.store.pendingChanges()
      guard case .save(let oldMetadata)? = outbound.operations.first(where: { $0.id == metadataID }) else {
        return XCTFail("Reordering must submit a save for the published metadata.")
      }
      let base = try XCTUnwrap(oldMetadata.base)
      let peerDelete = CloudOutboundBatch(operations: [.delete(metadataID, base: base)])
      let deleted = try await client.server.send(peerDelete, failures: [:])
      XCTAssertEqual(deleted.items, [.deleted(metadataID)])
      let sent = try await client.transport.send(outbound)
      XCTAssertTrue(sent.items.contains(.unknownItem(metadataID)))
      if includeUnrelatedFailure {
        XCTAssertTrue(sent.items.contains(.failed(snipID, .accessDenied)))
      }

      let replacementBytes = Data("replacement bytes before the metadata reply".utf8)
      try replacementBytes.write(to: XCTUnwrap(second.localSourceURL))
      let replacementPlan = try await client.store.pendingChanges()
      let replaced = try await snapshot(client.library, client.namespace)
      let replacement = try publication(of: attachmentID, in: replaced)
      XCTAssertNotEqual(replacement.metadata.payloadIdentity, second.metadata.payloadIdentity)
      XCTAssertFalse(replacementPlan.operations.contains { $0.id == metadataID })

      try await client.store.stage(.sent(sent), outbound: outbound)
      try await client.store.applyStaged(sent.id)
      try await client.transport.confirmApplied(sent.id)

      let issue = try await client.store.unresolvedSyncIssue()
      XCTAssertEqual(issue, includeUnrelatedFailure ? .accessDenied : nil)
      if includeUnrelatedFailure { continue }

      try await client.sync.sendPendingUntilSettled()
      let settled = try await snapshot(client.library, client.namespace)
      let republished = try XCTUnwrap(settled.publications.first {
        $0.metadata.fileName == second.metadata.fileName
      })
      XCTAssertNotEqual(republished.metadata.attachmentID, attachmentID)
      let wireMetadata = try await serverAttachmentMetadata(
        CloudAttachmentRecordCodec.recordID(republished.metadataIdentity), on: client.server
      )
      XCTAssertEqual(wireMetadata, republished.metadata)
      let payloadID = CloudAttachmentRecordCodec.recordID(wireMetadata.payloadIdentity)
      let asset = await client.server.asset(for: payloadID, field: CloudAttachmentRecordCodec.assetField)
      XCTAssertEqual(try Data(contentsOf: XCTUnwrap(asset)), replacementBytes)
    }
  }

  // 5, unknown item: the removed attachment's first save finds no record, so CloudKit holds no
  // metadata for it.
  func testRemovingAnAttachmentWhoseFirstMetadataSaveCameBackUnknownSettlesItsCleanup() async throws {
    let client = try await makeAttachmentClient(fileNames: ["unknown-first-save"])
    defer { try? FileManager.default.removeItem(at: client.root) }
    try await client.sync.fetchThenSendOneBatch()
    let accepted = try await snapshot(client.library, client.namespace)
    let publication = try XCTUnwrap(accepted.publications.first, "The first sync must keep the publication.")
    XCTAssertTrue(publication.payloadAccepted, "The first sync must accept the payload.")
    let metadataID = CloudAttachmentRecordCodec.recordID(publication.metadataIdentity)
    let payloadID = CloudAttachmentRecordCodec.recordID(publication.metadata.payloadIdentity)
    let outbound = try await client.store.pendingChanges()
    let metadataSave = try XCTUnwrap(
      outbound.operations.first(where: { $0.id == metadataID }),
      "The second plan must save the metadata."
    )
    try await keepAttachments([], ofSnip: client.snipID, in: client.library)
    _ = try await client.store.pendingChanges()
    let submitted = CloudOutboundBatch(operations: [metadataSave])
    let sent = CloudSentBatch(
      id: UUID(),
      items: [.unknownItem(metadataID)],
      engineState: try await client.store.loadEngineState()
    )

    try await client.store.stage(.sent(sent), outbound: submitted)
    try await client.store.applyStaged(sent.id)

    let settled = try await snapshot(client.library, client.namespace)
    XCTAssertEqual(settled.publications, [], "CloudKit holds no metadata for it, so the removal must settle.")
    XCTAssertEqual(
      settled.cleanups.map(\.identity),
      [publication.metadata.payloadIdentity],
      "The accepted payload must be owed its cleanup."
    )
    XCTAssertEqual(
      settled.cleanups.first?.shadowData,
      publication.payloadShadowData,
      "The cleanup must delete from the accepted payload shadow."
    )

    try await client.sync.fetchThenSendOneBatch()

    let payloadRecord = await client.server.fullSnapshot(for: payloadID)
    XCTAssertNil(payloadRecord, "The cleanup must delete the payload.")
    let cleaned = try await snapshot(client.library, client.namespace)
    XCTAssertEqual(cleaned.cleanups, [], "The cleanup must settle.")
  }

  // 7b: the user removes an attachment while its first upload is in flight. The upload lands.
  func testRemovingAnAttachmentDuringItsFirstUploadDeletesTheUploadedPayload() async throws {
    try await assertRemovalDuringTheFirstUploadDeletesThePayload(relaunching: false)
  }

  func testRemovingAnAttachmentDuringItsFirstUploadDeletesTheUploadedPayloadAfterARelaunch() async throws {
    try await assertRemovalDuringTheFirstUploadDeletesThePayload(relaunching: true)
  }

  // 7b guard: an attachment removed before its upload starts is owed the same cleanup. It finds
  // nothing in CloudKit and settles in one sync.
  func testRemovingAnAttachmentBeforeItsUploadStartsSettlesItsCleanup() async throws {
    let client = try await makeAttachmentClient(fileNames: ["never-uploaded"])
    defer { try? FileManager.default.removeItem(at: client.root) }
    _ = try await client.store.pendingChanges()
    try await keepAttachments([], ofSnip: client.snipID, in: client.library)

    try await client.sync.fetchThenSend()

    let settled = try await snapshot(client.library, client.namespace)
    XCTAssertEqual(settled.publications, [], "The removed attachment must keep no publication.")
    XCTAssertEqual(settled.cleanups, [], "A cleanup for a payload CloudKit never got must settle in one sync.")
    let issue = try await client.store.unresolvedSyncIssue()
    XCTAssertNil(issue, "The removal must leave no sync issue.")
  }

  func testAnAbandonedUploadFailureDoesNotFailItsCleanup() async throws {
    for failure in [CloudOperationFailure.quotaExceeded, .zoneMissing] {
      let client = try await makeAttachmentClient(fileNames: [])
      defer { try? FileManager.default.removeItem(at: client.root) }
      try await client.sync.fetchThenSend()
      let source = client.root.appendingPathComponent("abandoned.txt")
      try Data("abandoned bytes".utf8).write(to: source)
      let local = try await client.library.checkedSnapshot(sortedBy: .manual)
      let snip = try XCTUnwrap(local.snips.first, "The fixture must publish its snip.")
      _ = try await client.library.perform(.editAttachments(
        snipID: snip.id,
        content: snip.content,
        edits: [.added(sourceURL: source)],
        expectedUpdatedAt: snip.updatedAt,
        now: Date(timeIntervalSince1970: 1)
      ), sortedBy: .manual)
      let outbound = try await client.store.pendingChanges()
      let pending = try await snapshot(client.library, client.namespace)
      let publication = try XCTUnwrap(pending.publications.first, "The fixture must queue its upload.")
      let payloadID = CloudAttachmentRecordCodec.recordID(publication.metadata.payloadIdentity)
      let save = try XCTUnwrap(outbound.operations.first(where: { $0.id == payloadID }), "The first plan must save the payload.")
      try await keepAttachments([], ofSnip: client.snipID, in: client.library)
      _ = try await client.store.pendingChanges()
      let removed = try await snapshot(client.library, client.namespace)
      let namespaceBefore = try await client.library.cloudFullStorageSnapshot(namespaceKey: client.namespace.namespaceKey)
      let sent = CloudSentBatch(
        id: UUID(),
        items: [.failed(payloadID, failure)],
        engineState: try await client.store.loadEngineState()
      )

      try await client.store.stage(.sent(sent), outbound: CloudOutboundBatch(operations: [save]))
      try await client.store.applyStaged(sent.id)

      let acknowledged = try await snapshot(client.library, client.namespace)
      XCTAssertEqual(acknowledged, removed, "An abandoned save failure must not change its cleanup: \(failure).")
      let fullStorage = try await client.library.cloudFullStorageSnapshot(namespaceKey: client.namespace.namespaceKey)
      XCTAssertEqual(fullStorage.namespaceState.phase, namespaceBefore.namespaceState.phase, "A discarded row's abandoned save must not trigger zone recovery.")
    }
  }

  // 9: the user replaces a published attachment's bytes, then removes it before the new bytes
  // upload. CloudKit still holds metadata that names the old payload.
  func testRemovingAnAttachmentAfterItsFileWasReplacedDeletesItsMetadataAndBothPayloads() async throws {
    let client = try await makeAttachmentClient(fileNames: ["replaced"])
    defer { try? FileManager.default.removeItem(at: client.root) }
    try await client.sync.fetchThenSend()
    try await client.sync.fetchThenSend()
    // Consume our published metadata so a later fetch cannot mask the removal's pending phase.
    try await client.sync.fetchRemote()
    let publishedStorage = try await snapshot(client.library, client.namespace)
    let published = try XCTUnwrap(publishedStorage.publications.first, "The attachment must publish.")
    XCTAssertTrue(published.metadataAccepted, "The attachment's metadata must publish.")
    let durableFile = try XCTUnwrap(published.localSourceURL, "The attachment must keep its local file.")
    try Data("replacement bytes that never upload".utf8).write(to: durableFile)
    _ = try await client.store.pendingChanges()
    let replacedStorage = try await snapshot(client.library, client.namespace)
    let replaced = try XCTUnwrap(replacedStorage.publications.first, "The attachment must keep its publication.")
    XCTAssertEqual(
      replaced.priorPayloadIdentity,
      published.metadata.payloadIdentity,
      "The published payload must wait as the replaced payload."
    )
    let payloadIDs = [published.metadata.payloadIdentity, replaced.metadata.payloadIdentity]
      .map(CloudAttachmentRecordCodec.recordID)
    try await keepAttachments([], ofSnip: client.snipID, in: client.library)

    for _ in 0..<3 { try await client.sync.fetchThenSend() }

    let metadataRecord = await client.server.fullSnapshot(
      for: CloudAttachmentRecordCodec.recordID(published.metadataIdentity)
    )
    XCTAssertNil(metadataRecord, "The removal must delete the published metadata.")
    for payloadID in payloadIDs {
      let payloadRecord = await client.server.fullSnapshot(for: payloadID)
      XCTAssertNil(payloadRecord, "No payload of the removed attachment may stay in CloudKit.")
    }
    let settled = try await snapshot(client.library, client.namespace)
    XCTAssertEqual(settled.publications, [], "The removal must settle its publication.")
    XCTAssertEqual(settled.cleanups, [], "The removal must settle every cleanup.")
  }

  func testFetchingAnUnacknowledgedMetadataDeleteAfterReplacementRemovesBothPayloads() async throws {
    let client = try await makeAttachmentClient(fileNames: ["replaced"])
    defer { try? FileManager.default.removeItem(at: client.root) }
    try await client.sync.fetchThenSend()
    try await client.sync.fetchThenSend()
    // Consume our published metadata so a later fetch cannot mask the removal's pending phase.
    try await client.sync.fetchRemote()
    let publishedStorage = try await snapshot(client.library, client.namespace)
    let published = try XCTUnwrap(publishedStorage.publications.first, "The attachment must publish.")
    XCTAssertTrue(published.metadataAccepted, "The attachment's metadata must publish.")
    let durableFile = try XCTUnwrap(published.localSourceURL, "The attachment must keep its local file.")
    try Data("replacement bytes that never upload".utf8).write(to: durableFile)
    _ = try await client.store.pendingChanges()
    let replacedStorage = try await snapshot(client.library, client.namespace)
    let replaced = try XCTUnwrap(replacedStorage.publications.first, "The attachment must keep its publication.")
    XCTAssertFalse(replaced.payloadAccepted, "The replacement payload must still be pending.")
    XCTAssertEqual(
      replaced.priorPayloadIdentity,
      published.metadata.payloadIdentity,
      "The published payload must wait as the replaced payload."
    )
    let payloadIDs = [published.metadata.payloadIdentity, replaced.metadata.payloadIdentity]
      .map(CloudAttachmentRecordCodec.recordID)
    try await keepAttachments([], ofSnip: client.snipID, in: client.library)

    let outbound = try await client.store.pendingChanges()
    let metadataID = CloudAttachmentRecordCodec.recordID(published.metadataIdentity)
    XCTAssertTrue(outbound.operations.contains(where: { operation in
      if case .delete(let id, _) = operation { id == metadataID } else { false }
    }), "The removal must plan the metadata delete.")
    // CloudKit applies the delete, but the app dies before staging its returned batch.
    _ = try await client.transport.send(outbound)
    let deletedMetadata = await client.server.fullSnapshot(for: metadataID)
    XCTAssertNil(deletedMetadata, "The server must apply the metadata delete before the relaunch.")
    let staged = try await client.store.stagedBatches()
    XCTAssertEqual(staged, [], "The sent result must not be staged before the relaunch.")
    let relaunched = try reopened(client)

    // Start the fresh transport directly so no outbound plan precedes the fetched tombstone.
    let persistedState = try await relaunched.store.loadEngineState()
    XCTAssertNotNil(persistedState, "The relaunch must restore the persisted fetch cursors.")
    try await relaunched.transport.start(state: persistedState)
    let fetched = try await relaunched.transport.fetch(scope: .zones([
      CloudZoneID(name: "data", ownerName: "owner")
    ]))
    XCTAssertTrue(fetched.items.contains(where: { item in
      if case .deleted(let id) = item { id == metadataID } else { false }
    }), "The restored cursor must fetch the unstaged metadata deletion.")
    try await relaunched.store.stage(.fetched(fetched))
    try await relaunched.store.applyStaged(fetched.id)
    try await relaunched.transport.confirmApplied(fetched.id)
    for _ in 0..<3 { try await relaunched.sync.fetchThenSend() }

    let metadataRecord = await client.server.fullSnapshot(
      for: CloudAttachmentRecordCodec.recordID(published.metadataIdentity)
    )
    XCTAssertNil(metadataRecord, "The removal must delete the published metadata.")
    for payloadID in payloadIDs {
      let payloadRecord = await client.server.fullSnapshot(for: payloadID)
      XCTAssertNil(payloadRecord, "No payload of the removed attachment may stay in CloudKit.")
    }
    let settled = try await snapshot(relaunched.library, relaunched.namespace)
    XCTAssertEqual(settled.publications, [], "The removal must settle its publication.")
    XCTAssertEqual(settled.cleanups, [], "The removal must settle every cleanup.")
  }

  private func assertRemovalDuringTheFirstMetadataSaveLeavesNoAttachment(
    relaunching: Bool,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    let client = try await makeAttachmentClient(fileNames: ["removed-while-publishing"])
    defer { try? FileManager.default.removeItem(at: client.root) }
    try await client.sync.fetchThenSendOneBatch()
    let accepted = try await snapshot(client.library, client.namespace)
    let publication = try XCTUnwrap(
      accepted.publications.first,
      "The first sync must keep the publication.",
      file: file,
      line: line
    )
    XCTAssertTrue(
      publication.payloadAccepted && !publication.metadataAccepted,
      "The first sync must accept only the payload.",
      file: file,
      line: line
    )
    let metadataID = CloudAttachmentRecordCodec.recordID(publication.metadataIdentity)
    let payloadID = CloudAttachmentRecordCodec.recordID(publication.metadata.payloadIdentity)
    let outbound = try await client.store.pendingChanges()
    XCTAssertTrue(
      outbound.operations.contains(where: { $0.id == metadataID }),
      "The second plan must save the metadata.",
      file: file,
      line: line
    )
    let sent = try await client.transport.send(outbound)
    let landed = await client.server.fullSnapshot(for: metadataID)
    XCTAssertNotNil(
      landed,
      "CloudKit must accept the metadata before its result comes back.",
      file: file,
      line: line
    )
    try await keepAttachments([], ofSnip: client.snipID, in: client.library)
    _ = try await client.store.pendingChanges()
    let session: AttachmentClient
    if relaunching {
      session = try reopened(client)
      let relaunchedStorage = try await snapshot(session.library, session.namespace)
      let kept = try XCTUnwrap(
        relaunchedStorage.publications.first,
        "CloudKit may be receiving its metadata, so the removed attachment must keep its publication.",
        file: file,
        line: line
      )
      XCTAssertFalse(kept.isLocallyPresent, "The kept publication must record the removal.", file: file, line: line)
    } else {
      session = client
    }

    try await session.store.stage(.sent(sent), outbound: outbound)
    try await session.store.applyStaged(sent.id)
    if !relaunching { try await client.transport.confirmApplied(sent.id) }
    for _ in 0..<3 { try await session.sync.fetchThenSend() }

    let metadataRecord = await session.server.fullSnapshot(for: metadataID)
    XCTAssertNil(metadataRecord, "The metadata that landed after the removal must be deleted.", file: file, line: line)
    let payloadRecord = await session.server.fullSnapshot(for: payloadID)
    XCTAssertNil(payloadRecord, "The payload must be cleaned up after its metadata.", file: file, line: line)
    let other = try attachmentClient(
      root: session.root,
      storeURL: session.root.appendingPathComponent("other.store"),
      namespace: session.namespace,
      server: session.server,
      snipID: session.snipID
    )
    try await other.sync.fetchRemote()
    try await session.sync.fetchRemote()
    for (name, library) in [("client 1", session.library), ("client 2", other.library)] {
      let local = try await library.checkedSnapshot(sortedBy: .manual)
      let snip = try XCTUnwrap(
        local.snips.first(where: { $0.id == session.snipID }),
        "\(name) must hold the snip.",
        file: file,
        line: line
      )
      XCTAssertEqual(snip.attachments, [], "\(name) must show no attachment.", file: file, line: line)
      let storage = try await snapshot(library, session.namespace)
      XCTAssertEqual(storage.publications, [], "\(name) must keep no publication.", file: file, line: line)
    }
  }

  private func assertRemovalDuringTheFirstUploadDeletesThePayload(
    relaunching: Bool,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    let client = try await makeAttachmentClient(fileNames: ["wrong-video"])
    defer { try? FileManager.default.removeItem(at: client.root) }
    let outbound = try await client.store.pendingChanges()
    let storage = try await snapshot(client.library, client.namespace)
    let pending = try XCTUnwrap(storage.publications.first, "The first plan must queue the upload.", file: file, line: line)
    let queuedUpload = try XCTUnwrap(pending.sourceURL, "The upload must have a queued copy.", file: file, line: line)
    let payloadID = CloudAttachmentRecordCodec.recordID(pending.metadata.payloadIdentity)
    XCTAssertTrue(
      outbound.operations.contains(where: { $0.id == payloadID }),
      "The first plan must upload the payload.",
      file: file,
      line: line
    )
    let sent = try await client.transport.send(outbound)
    let uploaded = await client.server.fullSnapshot(for: payloadID)
    XCTAssertNotNil(uploaded, "CloudKit must accept the upload before its result comes back.", file: file, line: line)
    try await keepAttachments([], ofSnip: client.snipID, in: client.library)
    _ = try await client.store.pendingChanges()
    let session = relaunching ? try reopened(client) : client

    try await session.store.stage(.sent(sent), outbound: outbound)
    try await session.store.applyStaged(sent.id)
    if !relaunching { try await client.transport.confirmApplied(sent.id) }
    try await session.sync.fetchThenSend()
    try await session.sync.fetchThenSend()

    let payloadRecord = await session.server.fullSnapshot(for: payloadID)
    XCTAssertNil(payloadRecord, "The upload that landed after the removal must be deleted.", file: file, line: line)
    let settled = try await snapshot(session.library, session.namespace)
    XCTAssertEqual(settled.publications, [], "The removed attachment must keep no publication.", file: file, line: line)
    XCTAssertEqual(settled.cleanups, [], "The abandoned upload's cleanup must settle.", file: file, line: line)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: queuedUpload.deletingLastPathComponent().path),
      "No queued upload copy may outlive the removal.",
      file: file,
      line: line
    )
  }
}
