import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudAttachmentTransferTests {
  func testCompletedPeerReorderReplacesTheCachedOrder() async throws {
    let owner = try await makeAttachmentClient(fileNames: ["a", "b", "c"])
    defer { try? FileManager.default.removeItem(at: owner.root) }
    try await owner.sync.fetchThenSend()
    try await owner.sync.fetchThenSend()
    let original = try await owner.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(original.snips.first(where: { $0.id == owner.snipID }))
    let idsByName = Dictionary(uniqueKeysWithValues: snip.attachments.map { ($0.fileName, $0.id) })
    let first = try XCTUnwrap(idsByName["a.txt"])
    let second = try XCTUnwrap(idsByName["b.txt"])
    let third = try XCTUnwrap(idsByName["c.txt"])
    XCTAssertEqual(snip.attachments.map(\.id), [first, second, third])
    let peer = try attachmentClient(
      root: owner.root,
      storeURL: owner.root.appendingPathComponent("peer.store"),
      namespace: owner.namespace,
      server: owner.server,
      snipID: owner.snipID
    )
    try await peer.sync.fetchRemote()
    try await keepAttachments([second, first, third], ofSnip: owner.snipID, in: peer.library)
    try await keepAttachments([first, third, second], ofSnip: owner.snipID, in: owner.library)
    try await owner.sync.sendPendingUntilSettled()

    let expectedOrder = [first, third, second]
    let published = try await snapshot(owner.library, owner.namespace)
    for (position, id) in expectedOrder.enumerated() {
      let attachment = try publication(of: id, in: published)
      let recordID = CloudAttachmentRecordCodec.recordID(attachment.metadataIdentity)
      let server = try await serverAttachmentMetadata(recordID, on: owner.server)
      XCTAssertEqual(server.position, position, "The peer must fetch a complete remote order.")
    }
    try await peer.sync.fetchRemote()

    let fetched = try await peer.library.checkedSnapshot(sortedBy: .manual)
    let fetchedSnip = try XCTUnwrap(fetched.snips.first(where: { $0.id == owner.snipID }))
    XCTAssertEqual(fetchedSnip.attachments.map(\.id), expectedOrder)
    XCTAssertEqual(fetchedSnip.attachments.map(\.fileName), ["a.txt", "c.txt", "b.txt"])
    let fetchedStorage = try await snapshot(peer.library, owner.namespace)
    for (position, id) in expectedOrder.enumerated() {
      XCTAssertEqual(try publication(of: id, in: fetchedStorage).metadata.position, position)
    }
    try await peer.sync.sendPendingUntilSettled()
    for (position, id) in expectedOrder.enumerated() {
      let attachment = try publication(of: id, in: published)
      let recordID = CloudAttachmentRecordCodec.recordID(attachment.metadataIdentity)
      let server = try await serverAttachmentMetadata(recordID, on: owner.server)
      XCTAssertEqual(server.position, position)
    }
  }

  func testAttachmentOrderUndoSurvivesLostAcknowledgement() async throws {
    enum Interruption: Error { case beforeCommit }

    let pair = try await makeDownloadedAttachmentPair()
    defer { try? FileManager.default.removeItem(at: pair.root) }
    try await pair.sender.fetchRemote()
    let initial = try await pair.senderLibrary.checkedSnapshot(sortedBy: .manual)
    let restored = try XCTUnwrap(initial.snips.first(where: { $0.id == pair.snipID }))
    let order = restored.attachments.map(\.id)
    try await keepAttachments(Array(order.reversed()), ofSnip: pair.snipID, in: pair.senderLibrary)
    do {
      try await pair.sender.sendPendingUntilSettled(beforeApply: { throw Interruption.beforeCommit })
      XCTFail("Expected the reorder result to be lost before staging.")
    } catch Interruption.beforeCommit {}
    let firstID = CloudAttachmentRecordCodec.recordID(pair.first.metadataIdentity)
    let secondID = CloudAttachmentRecordCodec.recordID(pair.second.metadataIdentity)
    let reversedFirst = try await serverAttachmentMetadata(firstID, on: pair.server)
    let reversedSecond = try await serverAttachmentMetadata(secondID, on: pair.server)
    XCTAssertEqual([reversedFirst.position, reversedSecond.position], [1, 0])

    try await restoreSnip(restored, in: pair.senderLibrary)
    let reopened = try attachmentClient(
      root: pair.root,
      storeURL: pair.root.appendingPathComponent("sender.store"),
      namespace: pair.namespace,
      server: pair.server,
      snipID: pair.snipID
    )
    try await reopened.sync.fetchThenSend()
    try await pair.receiver.fetchRemote()

    for library in [reopened.library, pair.receiverLibrary] {
      let local = try await library.checkedSnapshot(sortedBy: .manual)
      let snip = try XCTUnwrap(local.snips.first(where: { $0.id == pair.snipID }))
      XCTAssertEqual(snip.attachments.map(\.id), order)
      XCTAssertEqual(snip.attachments.map(\.fileName), restored.attachments.map(\.fileName))
    }
    let first = try await serverAttachmentMetadata(firstID, on: pair.server)
    let second = try await serverAttachmentMetadata(secondID, on: pair.server)
    XCTAssertEqual([first.position, second.position], [0, 1])
    XCTAssertEqual([first.fileName, second.fileName], restored.attachments.map(\.fileName))
  }

  /// Each device removes a different attachment. The survivor's shifted position is no edit to keep.
  func testRemovingADifferentAttachmentOnEachDeviceRemovesBoth() async throws {
    for (fetchesFirst, editsText) in [(true, false), (false, false), (false, true)] {
      let label = "fetchesFirst=\(fetchesFirst) editsText=\(editsText)"
      let (owner, peer, first, second) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      try await keepAttachments([second.metadata.attachmentID], ofSnip: owner.snipID, in: owner.library)
      if editsText { try await editText(ofSnip: owner.snipID, to: "edited", in: owner.library) }
      try await keepAttachments([first.metadata.attachmentID], ofSnip: owner.snipID, in: peer.library)
      try await peer.sync.sendPendingUntilSettled()
      if fetchesFirst { try await owner.sync.fetchRemote() }
      try await owner.sync.sendPendingUntilSettled()
      for client in [peer, owner] { try await client.sync.fetchThenSend() }

      try await assertAttachments([], on: [owner, peer], label)
      for publication in [first, second] {
        for identity in [publication.metadataIdentity, publication.metadata.payloadIdentity] {
          let record = await owner.server.fullSnapshot(for: CloudAttachmentRecordCodec.recordID(identity))
          XCTAssertNil(record, label)
        }
      }
    }
  }

  /// Both devices remove the first attachment, and the peer removes the second before the owner
  /// retries the shifted position iCloud already holds.
  func testRemovalBetweenAPositionConflictAndItsRetryWins() async throws {
    let (owner, peer, _, second) = try await makeSyncedPairWithTwoAttachments()
    defer { try? FileManager.default.removeItem(at: owner.root) }
    for client in [owner, peer] {
      try await keepAttachments([second.metadata.attachmentID], ofSnip: owner.snipID, in: client.library)
    }
    try await peer.sync.sendPendingUntilSettled()
    try await owner.sync.sendOneBatch()
    try await keepAttachments([], ofSnip: owner.snipID, in: peer.library)
    try await peer.sync.sendPendingUntilSettled()
    try await owner.sync.sendPendingUntilSettled()
    for client in [peer, owner] { try await client.sync.fetchThenSend() }

    try await assertAttachments([], on: [owner, peer])
  }

  /// The peer deletes the whole snip, so the edited snip comes back with the attachment it kept,
  /// even when the snip's own save has to be retried.
  func testEditedSnipDeletedByAPeerKeepsTheAttachmentThatOnlyShifted() async throws {
    for snipSaveFails in [false, true] {
      let label = "snipSaveFails=\(snipSaveFails)"
      let (owner, peer, _, second) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      try await keepAttachments([second.metadata.attachmentID], ofSnip: owner.snipID, in: owner.library)
      try await editText(ofSnip: owner.snipID, to: "edited", in: owner.library)
      _ = try await peer.library.perform(.delete(ids: [owner.snipID]), sortedBy: .manual)
      try await peer.sync.sendPendingUntilSettled()
      if snipSaveFails {
        await owner.transport.failNextSentItem(.snip(owner.snipID, in: Self.dataZone), failure: .retryable)
        try await owner.sync.sendOneBatch()
      }
      try await owner.sync.sendPendingUntilSettled()
      for client in [peer, owner] { try await client.sync.fetchThenSend() }

      try await assertAttachments(["b.txt"], on: [owner, peer], label)
      let local = try await owner.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(local.snips.map(\.content), ["edited"], label)
    }
  }

  /// The new file brings the snip back, so the attachment that only shifted comes back too.
  func testSnipWithANewFileDeletedByAPeerKeepsTheAttachmentThatOnlyShifted() async throws {
    for addsWhileSending in [false, true] {
      let label = "addsWhileSending=\(addsWhileSending)"
      let (owner, peer, _, second) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      let added = owner.root.appendingPathComponent("c.txt")
      try Data("c".utf8).write(to: added)
      let addFile = {
        let local = try await owner.library.checkedSnapshot(sortedBy: .manual)
        let snip = try XCTUnwrap(local.snips.first)
        _ = try await owner.library.perform(
          .editAttachments(
            snipID: snip.id,
            content: snip.content,
            edits: [.existing(attachmentID: second.metadata.attachmentID), .added(sourceURL: added)],
            expectedUpdatedAt: snip.updatedAt,
            now: Date(timeIntervalSince1970: 3)
          ),
          sortedBy: .manual
        )
      }
      try await keepAttachments([second.metadata.attachmentID], ofSnip: owner.snipID, in: owner.library)
      if !addsWhileSending { try await addFile() }
      _ = try await peer.library.perform(.delete(ids: [owner.snipID]), sortedBy: .manual)
      try await peer.sync.sendPendingUntilSettled()
      let outbound = try await owner.store.pendingChanges()
      let sent = try await owner.transport.send(outbound)
      if addsWhileSending { try await addFile() }
      try await owner.store.stage(.sent(sent), outbound: outbound)
      try await owner.store.applyStaged(sent.id)
      try await owner.transport.confirmApplied(sent.id)
      for client in [owner, peer, owner] { try await client.sync.fetchThenSend() }
      try await owner.sync.sendPendingUntilSettled()
      try await peer.sync.fetchRemote()

      try await assertAttachments(["b.txt", "c.txt"], on: [owner, peer], label)
    }
  }

  /// The file changes on disk after its position save leaves, before sync next reads the file.
  func testFileEditedWhileItsPositionSaveIsInFlightOutlivesAPeersRemoval() async throws {
    for editsAfterStaging in [false, true] {
      let label = "editsAfterStaging=\(editsAfterStaging)"
      let (owner, peer, first, second) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      try await keepAttachments([second.metadata.attachmentID], ofSnip: owner.snipID, in: owner.library)
      try await keepAttachments([first.metadata.attachmentID], ofSnip: owner.snipID, in: peer.library)
      try await peer.sync.sendPendingUntilSettled()
      let outbound = try await owner.store.pendingChanges()
      let sent = try await owner.transport.send(outbound)
      XCTAssertTrue(sent.items.contains(.unknownItem(CloudAttachmentRecordCodec.recordID(second.metadataIdentity))))
      let bytes = Data("edited while sending".utf8)
      let file = try XCTUnwrap(second.localSourceURL)
      if !editsAfterStaging { try bytes.write(to: file) }
      try await owner.store.stage(.sent(sent), outbound: outbound)
      if editsAfterStaging { try bytes.write(to: file) }
      try await owner.store.applyStaged(sent.id)
      try await owner.transport.confirmApplied(sent.id)
      try await owner.sync.sendPendingUntilSettled()
      for client in [peer, owner] { try await client.sync.fetchThenSend() }

      try await assertAttachments(["b.txt"], on: [owner, peer], label)
      let settled = try await snapshot(owner.library, owner.namespace)
      let republished = try XCTUnwrap(settled.publications.first, label)
      let payloadID = CloudAttachmentRecordCodec.recordID(republished.metadata.payloadIdentity)
      let asset = await owner.server.asset(for: payloadID, field: CloudAttachmentRecordCodec.assetField)
      XCTAssertEqual(try Data(contentsOf: XCTUnwrap(asset)), bytes, label)
    }
  }

  /// `owner` holds the original files of a snip with "a.txt" and "b.txt", and `peer` has fetched it.
  private func makeSyncedPairWithTwoAttachments() async throws -> (
    owner: AttachmentClient, peer: AttachmentClient,
    first: CloudAttachmentPublication, second: CloudAttachmentPublication
  ) {
    let owner = try await makeAttachmentClient(fileNames: ["a", "b"])
    try await owner.sync.sendPendingUntilSettled()
    let peer = try attachmentClient(
      root: owner.root,
      storeURL: owner.root.appendingPathComponent("peer.store"),
      namespace: owner.namespace,
      server: owner.server,
      snipID: owner.snipID
    )
    try await peer.sync.fetchRemote()
    let published = try await snapshot(owner.library, owner.namespace)
    let order = published.publications.sorted { $0.metadata.position < $1.metadata.position }
    return (owner, peer, try XCTUnwrap(order.first), try XCTUnwrap(order.last))
  }

  private func assertAttachments(
    _ fileNames: [String], on clients: [AttachmentClient], _ label: String = "", line: UInt = #line
  ) async throws {
    for client in clients {
      let local = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(local.snips.map { $0.attachments.map(\.fileName) }, [fileNames], label, line: line)
    }
  }
}
