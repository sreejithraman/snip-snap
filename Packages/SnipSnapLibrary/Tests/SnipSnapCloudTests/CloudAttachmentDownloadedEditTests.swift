import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudAttachmentTransferTests {
  // 7a: a device that only downloaded its attachments publishes a reorder like any other
  // metadata edit. Their payloads stay accepted, so the bytes stay recoverable from CloudKit.
  func testReorderingDownloadedAttachmentsPublishesTheOrderAndKeepsThemOpenable() async throws {
    let pair = try await makeDownloadedAttachmentPair()
    defer { try? FileManager.default.removeItem(at: pair.root) }
    let first = pair.first
    let second = pair.second
    try await editDownloadedAttachments(pair, keeping: [second.id, first.id])

    let batch = try await pair.receiverStore.pendingChanges()

    let pending = try await snapshot(pair.receiverLibrary, pair.namespace)
    XCTAssertEqual(pending.publications.compactMap(\.lastFailure), [])
    XCTAssertFalse(pending.publications.contains(where: \.metadataAccepted))
    for attachment in [first, second] {
      XCTAssertTrue(
        plansMetadataSave(for: attachment, in: batch),
        "\(attachment.fileName) must publish its new position."
      )
    }
    let states = try await pair.downloads.transferStates()
    XCTAssertEqual(
      states,
      [first.id: .available, second.id: .available],
      "A pending reorder must not hide payloads CloudKit holds."
    )
    let fetchesBeforeOpen = await pair.assetFetches.count
    for attachment in [first, second] {
      let opened = try await pair.downloads.prepare(attachmentID: attachment.id, for: .open)
      XCTAssertEqual(opened, attachment.cachedURL)
      XCTAssertEqual(try Data(contentsOf: opened), attachment.bytes)
    }
    let fetchesAfterOpen = await pair.assetFetches.count
    XCTAssertEqual(fetchesAfterOpen, fetchesBeforeOpen, "Cached bytes must open without a fetch.")

    try await pair.receiver.fetchThenSend()

    let synced = try await snapshot(pair.receiverLibrary, pair.namespace)
    XCTAssertTrue(synced.publications.allSatisfy { $0.metadataAccepted && $0.lastFailure == nil })
    try await pair.sender.fetchRemote()
    let arrived = try await snapshot(pair.senderLibrary, pair.namespace)
    let arrivedSecond = try publication(of: second.id, in: arrived)
    let arrivedFirst = try publication(of: first.id, in: arrived)
    XCTAssertEqual(arrivedSecond.metadata.position, 0)
    XCTAssertEqual(arrivedFirst.metadata.position, 1)
    XCTAssertTrue(arrived.publications.allSatisfy { $0.metadataAccepted && $0.lastFailure == nil })
    let senderLocal = try await pair.senderLibrary.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(
      senderLocal.snips.first(where: { $0.id == pair.snipID })?.attachments.map(\.id),
      [second.id, first.id]
    )
  }

  // 7a through a removal: removing the first of two downloaded attachments moves the second to
  // position 0, a metadata edit of an attachment this device only downloaded.
  func testRemovingTheFirstDownloadedAttachmentSyncsTheMoveAndKeepsTheOtherOpenable() async throws {
    let pair = try await makeDownloadedAttachmentPair()
    defer { try? FileManager.default.removeItem(at: pair.root) }
    let removed = pair.first
    let moved = pair.second
    try await editDownloadedAttachments(pair, keeping: [moved.id])

    let batch = try await pair.receiverStore.pendingChanges()

    let pending = try await snapshot(pair.receiverLibrary, pair.namespace)
    let pendingMove = try publication(of: moved.id, in: pending)
    XCTAssertNil(pendingMove.lastFailure)
    XCTAssertEqual(pendingMove.metadata.position, 0)
    XCTAssertFalse(pendingMove.metadataAccepted)
    XCTAssertTrue(plansMetadataSave(for: moved, in: batch), "The move must publish.")
    XCTAssertTrue(batch.operations.contains(where: { operation in
      guard case .delete = operation else { return false }
      return operation.id == CloudAttachmentRecordCodec.recordID(removed.metadataIdentity)
    }))
    let states = try await pair.downloads.transferStates()
    XCTAssertEqual(states[moved.id], .available, "A pending move must not hide the payload.")
    let fetchesBeforeOpen = await pair.assetFetches.count
    let opened = try await pair.downloads.prepare(attachmentID: moved.id, for: .open)
    XCTAssertEqual(opened, moved.cachedURL)
    XCTAssertEqual(try Data(contentsOf: opened), moved.bytes)
    let fetchesAfterOpen = await pair.assetFetches.count
    XCTAssertEqual(fetchesAfterOpen, fetchesBeforeOpen, "Cached bytes must open without a fetch.")

    try await pair.downloads.clearDownloads()
    let downloaded = try await pair.downloads.download(attachmentID: moved.id)

    XCTAssertEqual(try Data(contentsOf: downloaded), moved.bytes)
    let fetchesAfterDownload = await pair.assetFetches.count
    XCTAssertEqual(fetchesAfterDownload, fetchesAfterOpen + 1)
    let stillPending = try await snapshot(pair.receiverLibrary, pair.namespace)
    let stillPendingMove = try publication(of: moved.id, in: stillPending)
    XCTAssertFalse(stillPendingMove.metadataAccepted, "The move must still be pending.")

    try await pair.receiver.fetchThenSend()

    let synced = try await snapshot(pair.receiverLibrary, pair.namespace)
    let syncedMove = try publication(of: moved.id, in: synced)
    XCTAssertTrue(syncedMove.metadataAccepted)
    XCTAssertNil(syncedMove.lastFailure)
    try await pair.sender.fetchRemote()
    let arrived = try await snapshot(pair.senderLibrary, pair.namespace)
    let arrivedMove = try publication(of: moved.id, in: arrived)
    XCTAssertEqual(arrivedMove.metadata.position, 0)
    XCTAssertNil(arrived.publications.first(where: { $0.metadata.attachmentID == removed.id }))
    let senderLocal = try await pair.senderLibrary.checkedSnapshot(sortedBy: .manual)
    let senderSnip = try XCTUnwrap(senderLocal.snips.first(where: { $0.id == pair.snipID }))
    XCTAssertEqual(senderSnip.attachments.map(\.id), [moved.id])
  }

  // 7a through Keep Local Copy: the durable copy recovers evicted bytes from the accepted
  // payload while a metadata edit is still pending.
  func testKeepingALocalCopyRecoversEvictedDownloadsWhileAMetadataEditIsPending() async throws {
    let pair = try await makeDownloadedAttachmentPair()
    defer { try? FileManager.default.removeItem(at: pair.root) }
    try await editDownloadedAttachments(pair, keeping: [pair.second.id, pair.first.id])
    _ = try await pair.receiverStore.pendingChanges()
    let pending = try await snapshot(pair.receiverLibrary, pair.namespace)
    XCTAssertFalse(pending.publications.contains(where: \.metadataAccepted))
    try await pair.downloads.clearDownloads()
    let fetchesBefore = await pair.assetFetches.count

    let recoveredMissingBytes = try await pair.downloads.preserveAllAttachmentsForLocalCopy()

    XCTAssertTrue(recoveredMissingBytes)
    let fetchesAfter = await pair.assetFetches.count
    XCTAssertEqual(fetchesAfter, fetchesBefore + 2)
    let local = try await pair.receiverLibrary.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first(where: { $0.id == pair.snipID }))
    XCTAssertEqual(snip.attachments.map(\.id), [pair.second.id, pair.first.id])
    for attachment in [pair.first, pair.second] {
      let kept = try XCTUnwrap(snip.attachments.first(where: { $0.id == attachment.id }))
      XCTAssertFalse(kept.relativePath.hasPrefix("CloudDownloads/"), attachment.fileName)
      let keptURL = try XCTUnwrap(local.attachmentURLs[attachment.id])
      XCTAssertEqual(try Data(contentsOf: keptURL), attachment.bytes)
    }
  }

  // 7a through Keep Local Copy with corrupt downloads: the durable copy rejects the cached
  // bytes and recovers the originals from the accepted payload while a metadata edit is pending.
  func testKeepingALocalCopyReplacesCorruptDownloadsWhileAMetadataEditIsPending() async throws {
    let pair = try await makeDownloadedAttachmentPair()
    defer { try? FileManager.default.removeItem(at: pair.root) }
    try await editDownloadedAttachments(pair, keeping: [pair.second.id, pair.first.id])
    _ = try await pair.receiverStore.pendingChanges()
    let pending = try await snapshot(pair.receiverLibrary, pair.namespace)
    XCTAssertFalse(
      pending.publications.contains(where: \.metadataAccepted),
      "The edit must still wait to sync."
    )
    for attachment in [pair.first, pair.second] {
      try Data(repeating: 0xA5, count: attachment.bytes.count).write(to: attachment.cachedURL)
    }
    let fetchesBefore = await pair.assetFetches.count

    let recoveredMissingBytes = try await pair.downloads.preserveAllAttachmentsForLocalCopy()

    XCTAssertTrue(recoveredMissingBytes, "Corrupt downloads must be recovered from CloudKit.")
    let fetchesAfter = await pair.assetFetches.count
    XCTAssertEqual(fetchesAfter, fetchesBefore + 2, "Each corrupt download must be fetched again.")
    let local = try await pair.receiverLibrary.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first(where: { $0.id == pair.snipID }))
    for attachment in [pair.first, pair.second] {
      let kept = try XCTUnwrap(
        snip.attachments.first(where: { $0.id == attachment.id }),
        attachment.fileName
      )
      XCTAssertFalse(
        kept.relativePath.hasPrefix("CloudDownloads/"),
        "\(attachment.fileName) must move to durable storage."
      )
      let keptURL = try XCTUnwrap(local.attachmentURLs[attachment.id], attachment.fileName)
      XCTAssertEqual(
        try Data(contentsOf: keptURL),
        attachment.bytes,
        "\(attachment.fileName) must keep the original server bytes."
      )
    }
  }

  // 7a through a restart: a fresh coordinator sweeps the cache on its first lookup. A pending
  // metadata edit must not make that sweep discard downloads whose payloads CloudKit holds.
  func testReopeningDuringAPendingEditKeepsTheDownloadsAndOpensThemWithoutFetching() async throws {
    let pair = try await makeDownloadedAttachmentPair()
    defer { try? FileManager.default.removeItem(at: pair.root) }
    try await editDownloadedAttachments(pair, keeping: [pair.second.id, pair.first.id])
    _ = try await pair.receiverStore.pendingChanges()
    let reopened = try SwiftDataSnipLibrary(
      storeURL: pair.root.appendingPathComponent("receiver.store")
    )
    let pending = try await snapshot(reopened, pair.namespace)
    XCTAssertFalse(
      pending.publications.contains(where: \.metadataAccepted),
      "The edit must still wait to sync after the reopen."
    )
    let fetches = AssetFetchCountingTransport(base: pair.assetFetches)
    let downloads = CloudAttachmentTransferCoordinator(
      library: reopened,
      namespace: pair.namespace,
      payloadZone: CloudZoneID(name: "payload", ownerName: "owner"),
      transport: fetches,
      maximumCacheBytes: 1_024
    )

    for attachment in [pair.first, pair.second] {
      let opened = try await downloads.prepare(attachmentID: attachment.id, for: .open)
      XCTAssertEqual(
        opened.standardizedFileURL,
        attachment.cachedURL.standardizedFileURL,
        "\(attachment.fileName) must open from the download made before the reopen."
      )
      XCTAssertEqual(
        try Data(contentsOf: opened),
        attachment.bytes,
        "\(attachment.fileName) must open with its original bytes."
      )
    }

    let fetchCount = await fetches.count
    XCTAssertEqual(fetchCount, 0, "Verified downloads must open without a fetch.")
    let afterOpen = try await snapshot(reopened, pair.namespace)
    XCTAssertEqual(
      Set(afterOpen.cacheEntries.map(\.attachmentID)),
      [pair.first.id, pair.second.id],
      "The startup sweep must keep both downloads."
    )
    XCTAssertFalse(
      afterOpen.publications.contains(where: \.metadataAccepted),
      "The downloads must open before the metadata syncs."
    )
  }

  // SM32-F1-D1: client 1 removes an attachment, and its metadata delete and payload cleanup
  // land. Client 2, which only downloaded it, reorders it before fetching that delete, so its
  // metadata save comes back unknown. Client 2 has no bytes to republish, so the delete wins.
  func testUnknownMetadataSaveOnADownloadOnlyDeviceAppliesTheRemoteDelete() async throws {
    let pair = try await makeDownloadedAttachmentPair()
    defer { try? FileManager.default.removeItem(at: pair.root) }
    let kept = pair.first
    let deleted = pair.second
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let received = try await snapshot(pair.receiverLibrary, pair.namespace)
    let deletedPayload = try publication(of: deleted.id, in: received).metadata.payloadIdentity
    let deletedPayloadID = CloudAttachmentRecordCodec.recordID(deletedPayload)
    let senderLocal = try await pair.senderLibrary.checkedSnapshot(sortedBy: .manual)
    let senderSnip = try XCTUnwrap(senderLocal.snips.first(where: { $0.id == pair.snipID }))
    _ = try await pair.senderLibrary.perform(
      .editAttachments(
        snipID: senderSnip.id,
        content: senderSnip.content,
        edits: [.existing(attachmentID: kept.id)],
        expectedUpdatedAt: senderSnip.updatedAt,
        now: Date(timeIntervalSince1970: 3)
      ),
      sortedBy: .manual
    )
    for _ in 0..<3 { try await pair.sender.fetchThenSend() }
    let deletedMetadataRecord = await pair.server.fullSnapshot(
      for: CloudAttachmentRecordCodec.recordID(deleted.metadataIdentity)
    )
    XCTAssertNil(deletedMetadataRecord, "Client 1's metadata delete must be accepted.")
    let deletedPayloadRecord = await pair.server.fullSnapshot(for: deletedPayloadID)
    XCTAssertNil(deletedPayloadRecord, "Client 1's payload cleanup must run.")

    try await editDownloadedAttachments(pair, keeping: [deleted.id, kept.id])
    try await pair.receiver.sendPendingUntilSettled()

    let local = try await pair.receiverLibrary.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first(where: { $0.id == pair.snipID }))
    XCTAssertEqual(
      snip.attachments.map(\.id),
      [kept.id],
      "Client 2 must apply the remote delete instead of keeping the reordered attachment."
    )
    let storage = try await snapshot(pair.receiverLibrary, pair.namespace)
    XCTAssertEqual(
      storage.publications.map(\.metadata.attachmentID),
      [kept.id],
      "Client 2 must not republish the deleted attachment under any ID."
    )
    XCTAssertFalse(
      storage.cleanups.contains(where: { $0.identity == deletedPayload }),
      "Client 1 owns the deleted payload's cleanup."
    )
    XCTAssertFalse(
      storage.cacheEntries.contains(where: { $0.attachmentID == deleted.id }),
      "Client 2 must drop the deleted attachment's download."
    )
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: deleted.cachedURL.path),
      "Client 2 must remove the deleted attachment's cached file."
    )

    try await pair.receiver.sendPendingUntilSettled()

    let metadataRecordCount = await pair.server.storedRecordTypes(in: dataZone)
      .filter { $0 == CloudAttachmentRecordCodec.metadataRecordType }
      .count
    XCTAssertEqual(metadataRecordCount, 1, "Client 2 must save no new metadata record.")
    let payloadRecordAfterSend = await pair.server.fullSnapshot(for: deletedPayloadID)
    XCTAssertNil(payloadRecordAfterSend, "Nothing may bring back the deleted payload.")

    try await pair.receiver.fetchRemote()
    try await pair.sender.fetchRemote()

    let clients = [("client 1", pair.senderLibrary), ("client 2", pair.receiverLibrary)]
    for (client, library) in clients {
      let fetched = try await library.checkedSnapshot(sortedBy: .manual)
      let fetchedSnip = try XCTUnwrap(fetched.snips.first(where: { $0.id == pair.snipID }), client)
      XCTAssertEqual(
        fetchedSnip.attachments.map(\.id),
        [kept.id],
        "The deleted attachment must not reappear on \(client)."
      )
      let fetchedStorage = try await snapshot(library, pair.namespace)
      XCTAssertFalse(
        fetchedStorage.publications.contains { $0.metadata.payloadIdentity == deletedPayload },
        "Nothing on \(client) may reference the deleted payload."
      )
    }
  }

  private func plansMetadataSave(
    for attachment: DownloadedPairAttachment,
    in batch: CloudOutboundBatch
  ) -> Bool {
    batch.operations.contains { operation in
      guard case .save = operation else { return false }
      return operation.id == CloudAttachmentRecordCodec.recordID(attachment.metadataIdentity)
    }
  }
}
