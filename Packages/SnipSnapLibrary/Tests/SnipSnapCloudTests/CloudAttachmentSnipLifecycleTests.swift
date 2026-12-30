import Foundation
import SnipSnapCore
import SwiftData
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

extension CloudAttachmentTransferTests {
  func testCreatorDeletingSyncedSnipWithAttachmentDoesNotRecoverOnPeer() async throws {
    try await assertSyncedSnipDeletion(fromPeer: false)
  }

  func testPeerDeletingSyncedSnipWithAttachmentDoesNotRecoverOnCreator() async throws {
    try await assertSyncedSnipDeletion(fromPeer: true)
  }

  private func assertSyncedSnipDeletion(fromPeer: Bool) async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let (deleting, receiving) = fromPeer ? (peer, creator) : (creator, peer)
    _ = try await deleting.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    let deletion = try await deleting.sync.sendPendingUntilSettled()
    XCTAssertTrue(deletion.settled)
    try await receiving.sync.fetchRemote()
    let received = try await receiving.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertTrue(received.snips.isEmpty)
    let storage = try await snapshot(receiving.library, receiving.namespace)
    XCTAssertTrue(storage.publications.isEmpty)

    let newID = try await addTextSnip(to: receiving, content: "New edit after deletion")
    let outbound = try await receiving.sync.sendPendingUntilSettled()
    XCTAssertTrue(outbound.settled)
    try await deleting.sync.fetchRemote()
    let final = try await deleting.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(final.snips.map(\.id), [newID])
  }

  func testRemoteSnipAndAttachmentDeletionPreservesConcurrentTextEdit() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let peerStorage = try await snapshot(peer.library, peer.namespace)
    let attachment = try XCTUnwrap(peerStorage.publications.first)
    let downloads = CloudAttachmentTransferCoordinator(
      library: peer.library, namespace: peer.namespace,
      payloadZone: CloudAttachmentRecordCodec.recordID(attachment.metadata.payloadIdentity).zone,
      transport: peer.transport, maximumCacheBytes: 1_024
    )
    _ = try await downloads.prepare(attachmentID: attachment.metadata.attachmentID, for: .open)
    _ = try await peer.library.perform(.update(
      id: peer.snipID, content: "Concurrent edit", attachmentURLs: nil,
      expectedUpdatedAt: nil, now: Date()
    ), sortedBy: .manual)
    _ = try await creator.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    let deletion = try await creator.sync.sendPendingUntilSettled()
    XCTAssertTrue(deletion.settled)
    try await peer.sync.fetchRemote()
    let received = try await peer.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(received.snips.map(\.content), ["Concurrent edit"])
    XCTAssertNotEqual(received.snips.first?.id, creator.snipID)
    let outbound = try await peer.sync.sendPendingUntilSettled()
    XCTAssertTrue(outbound.settled)
    try await creator.sync.fetchRemote()
    let final = try await creator.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(final.snips.map(\.content), ["Concurrent edit"])
  }

  func testAttachmentAddedAfterStagingSnipDeletionSurvivesReplan() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    _ = try await creator.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    let deletion = try await creator.sync.sendPendingUntilSettled()
    XCTAssertTrue(deletion.settled)
    let fetched = try await peer.transport.fetch(scope: .zones([
      Self.dataZone
    ]))
    try await peer.store.stage(.fetched(fetched))

    let before = try await peer.library.checkedSnapshot(sortedBy: .manual)
    let original = try XCTUnwrap(before.snips.first)
    let source = creator.root.appendingPathComponent("new-local.txt")
    try Data("New local bytes".utf8).write(to: source)
    _ = try await peer.library.perform(.editAttachments(
      snipID: original.id, content: original.content,
      edits: original.attachments.map { .existing(attachmentID: $0.id) } + [.added(sourceURL: source)],
      expectedUpdatedAt: original.updatedAt, now: Date()
    ), sortedBy: .manual)

    try await peer.store.applyStaged(fetched.id)
    try await peer.transport.confirmApplied(fetched.id)
    let after = try await peer.library.checkedSnapshot(sortedBy: .manual)
    let recovered = try XCTUnwrap(after.snips.first)
    XCTAssertNotEqual(recovered.id, original.id)
    XCTAssertEqual(recovered.attachments.map(\.fileName), ["new-local.txt"])
    let outbound = try await peer.sync.sendPendingUntilSettled()
    XCTAssertTrue(outbound.settled)
  }

  func testSyncedMergeMovesAttachmentToOnlyTheMergedSnip() async throws {
    try await assertSyncedMerge(fromPeer: false)
  }

  func testPeerMergePreservesTheCreatorsLocalAttachment() async throws {
    try await assertSyncedMerge(fromPeer: true)
  }

  func testPeerMergePreservesDurableAttachmentWhenMetadataArrivesFirst() async throws {
    try await assertSyncedMerge(fromPeer: true, splitFetch: true)
  }

  func testPeerMergeDoesNotRestoreAnAttachmentRemovedOnTheCreator() async throws {
    try await assertSyncedMerge(fromPeer: true, removedOnReceiver: true)
  }

  private func assertSyncedMerge(
    fromPeer: Bool,
    splitFetch: Bool = false,
    removedOnReceiver: Bool = false
  ) async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let (merging, receiving) = fromPeer ? (peer, creator) : (creator, peer)
    let other = try await addTextSnip(to: merging, content: "Second snip")
    let uploaded = try await merging.sync.sendPendingUntilSettled()
    XCTAssertTrue(uploaded.settled)
    try await receiving.sync.fetchRemote()
    let merged = try await merging.library.perform(
      .merge(ids: [creator.snipID, other], now: Date()), sortedBy: .manual
    )
    guard case .merged(let snip) = merged.outcome else { return XCTFail("Expected merged snip") }
    if removedOnReceiver {
      try await keepAttachments([], ofSnip: creator.snipID, in: receiving.library)
    }
    if splitFetch {
      let published = try await snapshot(receiving.library, receiving.namespace)
      let pointer = try XCTUnwrap(published.publications.first)
      let pointerID = CloudAttachmentRecordCodec.recordID(pointer.metadataIdentity)
      let plan = try await merging.store.pendingChanges()
      let move = try XCTUnwrap(plan.operations.first { $0.id == pointerID })
      let sentMove = try await merging.transport.send(CloudOutboundBatch(operations: [move]))
      try await merging.transport.confirmApplied(sentMove.id)
      try await receiving.sync.fetchRemote()
      // Any change on this device prunes while the attachment waits for its merged snip.
      _ = try await receiving.library.perform(.pruneAttachments(retaining: []), sortedBy: .manual)
      let sentSnips = try await merging.transport.send(CloudOutboundBatch(
        operations: plan.operations.filter { $0.id != pointerID }
      ))
      try await merging.transport.confirmApplied(sentSnips.id)
    } else {
      let sent = try await merging.sync.sendPendingUntilSettled()
      XCTAssertTrue(sent.settled)
    }
    try await receiving.sync.fetchRemote()
    let received = try await receiving.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(received.snips.map(\.id), [snip.id])
    if removedOnReceiver {
      XCTAssertTrue(received.snips.flatMap(\.attachments).isEmpty)
      return
    }
    let outbound = try await receiving.sync.sendPendingUntilSettled()
    XCTAssertTrue(outbound.settled)
    let attachmentID = try XCTUnwrap(snip.attachments.first?.id)
    XCTAssertEqual(received.snips.flatMap(\.attachments).map(\.id), [attachmentID])
    let storage = try await snapshot(receiving.library, receiving.namespace)
    let attachment = try publication(of: attachmentID, in: storage)
    let downloads = CloudAttachmentTransferCoordinator(
      library: receiving.library, namespace: receiving.namespace,
      payloadZone: CloudAttachmentRecordCodec.recordID(attachment.metadata.payloadIdentity).zone,
      transport: receiving.transport, maximumCacheBytes: 1_024
    )
    let opened = try await downloads.prepare(attachmentID: attachmentID, for: .open)
    XCTAssertEqual(try Data(contentsOf: opened), Data("original payload".utf8))
  }

  func makeSyncedAttachmentClients(
    fileNames: [String] = ["original"]
  ) async throws -> (AttachmentClient, AttachmentClient) {
    let creator = try await makeAttachmentClient(fileNames: fileNames)
    let sent = try await creator.sync.sendPendingUntilSettled()
    XCTAssertTrue(sent.settled)
    let peer = try attachmentClient(
      root: creator.root, storeURL: creator.root.appendingPathComponent("peer/store"),
      cacheRoot: creator.root.appendingPathComponent("peer-cache"),
      namespace: creator.namespace, server: creator.server, snipID: creator.snipID
    )
    try await peer.sync.fetchRemote()
    let received = try await peer.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(received.snips.first?.attachments.count, fileNames.count)
    return (creator, peer)
  }

  func addTextSnip(to client: AttachmentClient, content: String) async throws -> UUID {
    let result = try await client.library.perform(.add(
      content: content, origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
      attachmentURLs: [], requestID: UUID(), now: Date()
    ), sortedBy: .manual)
    let id: UUID?
    if case .add(.added(let addedID)) = result.outcome { id = addedID } else { id = nil }
    return try XCTUnwrap(id)
  }

  /// D deletes a synced snip with an attachment while offline; E edits its text and sends first.
  /// The edit wins (ADR 0014): D restores the snip, and neither D's queued attachment deletes
  /// nor payload cleanup may remove the attachment records the restored snip still uses.
  func testRestoredSnipKeepsItsAttachmentAfterAnOfflineDeleteYieldsToARemoteEdit() async throws {
    for queued in [false, true] {
      let label = "queued=\(queued)"
      let (editor, deleter) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: editor.root) }
      let editorStorage = try await snapshot(editor.library, editor.namespace)
      let published = try XCTUnwrap(editorStorage.publications.first)
      let metadataID = CloudAttachmentRecordCodec.recordID(published.metadataIdentity)
      let payloadID = CloudAttachmentRecordCodec.recordID(published.metadata.payloadIdentity)

      _ = try await deleter.library.perform(.delete(ids: [deleter.snipID]), sortedBy: .manual)
      if queued { _ = try await deleter.store.pendingChanges() }
      _ = try await editor.library.perform(.update(
        id: editor.snipID, content: "edited on E", attachmentURLs: nil,
        expectedUpdatedAt: nil, now: Date()
      ), sortedBy: .manual)
      let edit = try await editor.sync.sendPendingUntilSettled()
      XCTAssertTrue(edit.settled, label)

      try await deleter.sync.fetchRemote()
      let sent = try await deleter.sync.sendPendingUntilSettled()
      XCTAssertTrue(sent.settled, label)
      XCTAssertNil(sent.issue, label)
      let restored = try await deleter.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(restored.snips.map(\.content), ["edited on E"], label)
      XCTAssertEqual(restored.snips.flatMap(\.attachments).map(\.id), [published.metadata.attachmentID], label)
      let metadata = await editor.server.fullSnapshot(for: metadataID)
      let payload = await editor.server.fullSnapshot(for: payloadID)
      XCTAssertNotNil(metadata, "\(label): the attachment metadata record survives")
      XCTAssertNotNil(payload, "\(label): the attachment payload survives")

      try await editor.sync.fetchRemote()
      let final = try await editor.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(final.snips.flatMap(\.attachments).map(\.id), [published.metadata.attachmentID], label)
      let storage = try await snapshot(deleter.library, deleter.namespace)
      let attachment = try publication(of: published.metadata.attachmentID, in: storage)
      let downloads = CloudAttachmentTransferCoordinator(
        library: deleter.library, namespace: deleter.namespace,
        payloadZone: payloadID.zone, transport: deleter.transport, maximumCacheBytes: 1_024
      )
      let opened = try await downloads.prepare(attachmentID: attachment.metadata.attachmentID, for: .open)
      XCTAssertEqual(try Data(contentsOf: opened), Data("original payload".utf8), label)
    }
  }

  /// As above, but D can no longer read its accepted copy of the snip, so the deletion and the
  /// file's deletion both wait for a fetch.
  func testUndecodableDeletedSnipComesBackWithItsAttachment() async throws {
    let (editor, deleter) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: editor.root) }
    let editorStorage = try await snapshot(editor.library, editor.namespace)
    let published = try XCTUnwrap(editorStorage.publications.first)
    let metadataID = CloudAttachmentRecordCodec.recordID(published.metadataIdentity)
    let payloadID = CloudAttachmentRecordCodec.recordID(published.metadata.payloadIdentity)
    _ = try await deleter.library.perform(.delete(ids: [deleter.snipID]), sortedBy: .manual)
    _ = try await deleter.store.pendingChanges()
    try await damageAcceptedSnip(of: deleter)

    let held = try await deleter.store.pendingChanges()
    XCTAssertEqual(held.operations.map(\.id), [])
    let admission = try await deleter.store.outboundAdmission()
    XCTAssertTrue(admission.blockedRecordIDs.contains(metadataID))

    try await deleter.sync.prepareManualRetry()
    try await deleter.sync.fetchRemote()
    let sent = try await deleter.sync.sendPendingUntilSettled()
    XCTAssertTrue(sent.settled)
    let restored = try await deleter.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(restored.snips.map(\.id), [deleter.snipID])
    XCTAssertEqual(restored.snips.flatMap(\.attachments).map(\.id), [published.metadata.attachmentID])
    let metadata = await editor.server.fullSnapshot(for: metadataID)
    let payload = await editor.server.fullSnapshot(for: payloadID)
    XCTAssertNotNil(metadata)
    XCTAssertNotNil(payload)
  }

  /// A file the peer deleted with its snip leaves the recovered copy only when iCloud reports that
  /// deletion. A full fetch omits it instead, and then the file stays. An unreadable snip record
  /// follows the same rule as an edited snip.
  func testRecoveredSnipKeepsTheSameFilesWhetherOrNotItsRecordCanBeDecoded() async throws {
    for reportsDeletions in [true, false] {
      for damaged in [false, true] {
        let label = "reportsDeletions=\(reportsDeletions) damaged=\(damaged)"
        let (creator, peer) = try await makeSyncedAttachmentClients()
        defer { try? FileManager.default.removeItem(at: creator.root) }
        let before = try await creator.library.checkedSnapshot(sortedBy: .manual)
        let files = before.snips.flatMap(\.attachments).map(\.id)
        XCTAssertEqual(files.count, 1, label)
        if damaged {
          try await damageAcceptedSnip(of: creator)
        } else {
          _ = try await creator.library.perform(.update(id: creator.snipID, content: "edited here",
            attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
        }
        _ = try await peer.library.perform(.delete(ids: [peer.snipID]), sortedBy: .manual)
        let deleted = try await peer.sync.sendPendingUntilSettled()
        XCTAssertTrue(deleted.settled, label)

        if reportsDeletions {
          try await creator.sync.prepareManualRetry()
          try await creator.sync.fetchRemote()
          let sent = try await creator.sync.sendPendingUntilSettled()
          XCTAssertTrue(sent.settled, label)
          XCTAssertNil(sent.issue, label)
        } else {
          _ = try await creator.store.loadEngineState()
          try await creator.store.clearEngineState()
          try await creator.store.prepareInitialFetch()
          let fetched = CloudFetchedBatch(id: UUID(), items: [],
            zoneEvents: creator.namespace.zones.map { .fetched($0) },
            engineState: CloudEngineStateEnvelope(namespace: creator.namespace,
              serialization: Data(), requiresInitialFetch: false), isInitialFetch: true)
          try await creator.store.stage(.fetched(fetched))
          try await creator.store.applyStaged(fetched.id)
        }
        let recovered = try await creator.library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(recovered.snips.count, 1, label)
        XCTAssertFalse(recovered.snips.contains { $0.id == creator.snipID }, label)
        XCTAssertEqual(recovered.snips.flatMap(\.attachments).map(\.id), reportsDeletions ? [] : files, label)
        if reportsDeletions {
          try await peer.sync.fetchRemote()
          let received = try await peer.library.checkedSnapshot(sortedBy: .manual)
          XCTAssertEqual(received.snips.map(\.id), recovered.snips.map(\.id), label)
          XCTAssertEqual(received.snips.map(\.content), recovered.snips.map(\.content), label)
        }
      }
    }
  }

  /// Damages the accepted snip record and lets a plan set it aside.
  func damageAcceptedSnip(of client: AttachmentClient) async throws {
    try damageAcceptedRecord(of: client.snipID, in: client)
    do {
      _ = try await client.store.pendingChanges()
      XCTFail("Expected the damaged record to be reported")
    } catch let error as CloudSyncIssueError { XCTAssertEqual(error.issue, .appDataIssue) }
  }

  func damageAcceptedRecord(of id: UUID, in client: AttachmentClient) throws {
    let schema = Schema(versionedSchema: SnipSnapSchemaV10.self)
    let context = ModelContext(try ModelContainer(for: schema, migrationPlan: SnipSnapSchemaMigrationPlan.self,
      configurations: [ModelConfiguration("SnipSnapLocal", schema: schema, url: client.storeURL,
        cloudKitDatabase: .none)]))
    let record = try XCTUnwrap(try context.fetch(FetchDescriptor<StoredCloudEntityRecord>(
      predicate: #Predicate { $0.domainID == id })).first)
    record.shadowData = Data("broken shadow".utf8)
    try context.save()
  }

  /// As above, but E also moved the snip into a new list and D fetches the snip before that
  /// list, so the restore waits for it. D sends in that window; the attachment must survive.
  func testRestoredSnipWaitingForItsListKeepsItsAttachment() async throws {
    for queued in [false, true] {
      let label = "queued=\(queued)"
      let (editor, deleter) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: editor.root) }
      let editorStorage = try await snapshot(editor.library, editor.namespace)
      let published = try XCTUnwrap(editorStorage.publications.first)
      let attachmentID = published.metadata.attachmentID
      let metadataID = CloudAttachmentRecordCodec.recordID(published.metadataIdentity)
      let payloadID = CloudAttachmentRecordCodec.recordID(published.metadata.payloadIdentity)

      _ = try await deleter.library.perform(.delete(ids: [deleter.snipID]), sortedBy: .manual)
      if queued { _ = try await deleter.store.pendingChanges() }
      let created = try await editor.library.perform(
        .createList(name: "Later", systemImage: "folder"), sortedBy: .manual)
      guard case .listCreated(let list) = created.outcome else { return XCTFail("Expected a list") }
      _ = try await editor.library.perform(
        .place(ids: [editor.snipID], in: list.id, before: nil, basedOn: .manual), sortedBy: .manual)
      // E's snip reaches iCloud before its new list does.
      let plan = try await editor.store.pendingChanges()
      let snipRecordID = CloudRecordID.snip(editor.snipID, in: Self.dataZone)
      let snipOnly = try await editor.transport.send(CloudOutboundBatch(
        operations: plan.operations.filter { $0.id == snipRecordID }))
      try await editor.transport.confirmApplied(snipOnly.id)

      try await deleter.sync.fetchRemote()
      let waiting = try await deleter.library.cloudFullStorageSnapshot(namespaceKey: deleter.namespace.namespaceKey)
      XCTAssertTrue(waiting.deferredEntities.contains { $0.reference.domainID == deleter.snipID },
        "\(label): the restore waits for its list")
      let window = try await deleter.store.pendingChanges()
      XCTAssertFalse(window.operations.contains { $0.id == metadataID || $0.id == payloadID },
        "\(label): no attachment delete while the restore waits")
      _ = try await deleter.sync.sendPendingUntilSettled()
      let metadataInWindow = await editor.server.fullSnapshot(for: metadataID)
      let payloadInWindow = await editor.server.fullSnapshot(for: payloadID)
      XCTAssertNotNil(metadataInWindow, "\(label): metadata survives the window")
      XCTAssertNotNil(payloadInWindow, "\(label): payload survives the window")

      let rest = try await editor.transport.send(CloudOutboundBatch(
        operations: plan.operations.filter { $0.id != snipRecordID }, zonesToSave: plan.zonesToSave))
      try await editor.transport.confirmApplied(rest.id)
      try await deleter.sync.fetchRemote()
      let deleterSent = try await deleter.sync.sendPendingUntilSettled()
      XCTAssertNil(deleterSent.issue, label)
      try await editor.sync.fetchRemote()
      _ = try await editor.sync.sendPendingUntilSettled()
      try await deleter.sync.fetchRemote()

      for client in [deleter, editor] {
        let local = try await client.library.checkedSnapshot(sortedBy: .manual)
        let snip = local.snips.first { $0.id == deleter.snipID }
        XCTAssertEqual(snip?.listID, list.id, label)
        XCTAssertEqual(snip?.attachments.map(\.id), [attachmentID], label)
      }
      let metadata = await editor.server.fullSnapshot(for: metadataID)
      let payload = await editor.server.fullSnapshot(for: payloadID)
      XCTAssertNotNil(metadata, label)
      XCTAssertNotNil(payload, label)
      let downloads = CloudAttachmentTransferCoordinator(
        library: deleter.library, namespace: deleter.namespace,
        payloadZone: payloadID.zone, transport: deleter.transport, maximumCacheBytes: 1_024
      )
      let opened = try await downloads.prepare(attachmentID: attachmentID, for: .open)
      XCTAssertEqual(try Data(contentsOf: opened), Data("original payload".utf8), label)
    }
  }
}
