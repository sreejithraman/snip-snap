import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudAttachmentTransferTests {
  func testTerminalPayloadFailureDoesNotStarveAnotherAttachmentMetadata() async throws {
    let client = try await makeAttachmentClient(
      files: [
        (name: "first.txt", bytes: Data("first".utf8)),
        (name: "second.txt", bytes: Data("second".utf8)),
      ],
      content: "fair send"
    )
    defer { try? FileManager.default.removeItem(at: client.root) }
    let (library, namespace, store, transport, sync) =
      (client.library, client.namespace, client.store, client.transport, client.sync)
    _ = try await store.pendingChanges()
    let initial = try await snapshot(library, namespace)
    let ordered = initial.publications.sorted {
      $0.metadata.fileName < $1.metadata.fileName
    }
    let failed = try XCTUnwrap(ordered.first)
    let successful = try XCTUnwrap(ordered.last)
    await transport.failNextSentItem(
      CloudAttachmentRecordCodec.recordID(failed.metadata.payloadIdentity),
      failure: .rejected
    )

    try await sync.sendPendingUntilSettled()
    try await sync.sendPendingUntilSettled()

    let after = try await snapshot(library, namespace)
    XCTAssertEqual(
      after.publications.first(where: { $0.metadata.attachmentID == failed.metadata.attachmentID })?
        .transferState,
      .failed(.rejected)
    )
    XCTAssertTrue(try XCTUnwrap(after.publications.first(where: {
      $0.metadata.attachmentID == successful.metadata.attachmentID
    })).metadataAccepted)
    let automaticResult = try await sync.processAutomaticChanges().result
    XCTAssertEqual(automaticResult, .syncIssue(.appDataIssue))
    let unresolvedIssue = try await store.unresolvedSyncIssue()
    XCTAssertEqual(unresolvedIssue, .appDataIssue)
  }

  func testTerminalAttachmentIssueKeepsExactPriorityAfterReopen() async throws {
    let cases: [(CloudOperationFailure, SyncedContentSyncIssue)] = [
      (.quotaExceeded, .iCloudStorageFull),
      (.updateRequired, .updateRequired),
      (.accessDenied, .accessDenied),
      (.attachmentMissing, .attachmentMissing),
      (.rejected, .appDataIssue),
    ]
    for (failure, expectedIssue) in cases {
      let fixture = try await makePendingAttachmentFixture(names: ["terminal", "retryable"])
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let publications = try await snapshot(fixture.library, fixture.namespace).publications.sorted {
        $0.metadata.fileName < $1.metadata.fileName
      }
      let retryable = try XCTUnwrap(publications.first)
      let terminal = try XCTUnwrap(publications.last)
      let (transport, sync) = syncCoordinator(fixture.store, fixture.namespace, server: FakeCloudServer())
      await transport.failNextSentItem(
        CloudAttachmentRecordCodec.recordID(retryable.metadata.payloadIdentity),
        failure: .retryable
      )
      await transport.failNextSentItem(
        CloudAttachmentRecordCodec.recordID(terminal.metadata.payloadIdentity),
        failure: failure
      )

      try await sync.sendPendingUntilSettled()

      let mixedIssue = try await fixture.store.unresolvedSyncIssue()
      XCTAssertEqual(mixedIssue, expectedIssue, "Wrong mixed-failure priority for \(failure)")
      let reopenedStore = syncStore(
        try SwiftDataSnipLibrary(storeURL: fixture.root.appendingPathComponent("store")),
        fixture.namespace
      )
      _ = try await reopenedStore.clearRetryableRecoveryEvents(kind: .retryableSend)
      let reopenedIssue = try await reopenedStore.unresolvedSyncIssue()
      XCTAssertEqual(reopenedIssue, expectedIssue, "Lost issue after reopen for \(failure)")
      let retryableID = CloudAttachmentRecordCodec.recordID(
        retryable.metadata.payloadIdentity
      )
      let terminalID = CloudAttachmentRecordCodec.recordID(
        terminal.metadata.payloadIdentity
      )
      let pending = try await reopenedStore.pendingChanges()
      let plannedAttachmentIDs = Set(pending.operations.map(\.id))
        .intersection([retryableID, terminalID])
      XCTAssertEqual(
        plannedAttachmentIDs,
        [retryableID],
        "Retried a terminal attachment failure for \(failure)"
      )
      try await reopenedStore.prepareManualRetry()
      let manualPending = try await reopenedStore.pendingChanges()
      let manualAttachmentIDs = Set(manualPending.operations.map(\.id))
        .intersection([retryableID, terminalID])
      let expectedManualIDs: Set<CloudRecordID> = switch failure {
      case .updateRequired, .accessDenied: [retryableID]
      default: [retryableID, terminalID]
      }
      XCTAssertEqual(
        manualAttachmentIDs,
        expectedManualIDs,
        "Manual retry policy was wrong for \(failure)"
      )
    }
  }

  func testPendingPayloadDoesNotDelayAnotherAttachmentMetadata() async throws {
    let client = try await makeAttachmentClient(
      files: [
        (name: "first.txt", bytes: Data("first".utf8)),
        (name: "second.txt", bytes: Data("second".utf8)),
      ],
      content: "independent stages"
    )
    defer { try? FileManager.default.removeItem(at: client.root) }
    let (library, namespace, store) = (client.library, client.namespace, client.store)
    _ = try await store.pendingChanges()
    let initial = try await snapshot(library, namespace)
    let readyForMetadata = try XCTUnwrap(initial.publications.last)
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [.payloadAccepted(
        attachmentID: readyForMetadata.metadata.attachmentID,
        expectedRevision: readyForMetadata.revision,
        shadowData: Data("payload-shadow".utf8),
        systemFields: Data("payload-fields".utf8)
      )]
    )

    let pending = try await store.pendingChanges()
    let recordTypes = Set(pending.operations.compactMap { operation -> String? in
      guard case .save(let draft) = operation else { return nil }
      return draft.recordType
    })

    XCTAssertTrue(recordTypes.contains(CloudAttachmentRecordCodec.payloadRecordType))
    XCTAssertTrue(recordTypes.contains(CloudAttachmentRecordCodec.metadataRecordType))
  }

  func testTerminalMetadataSaveDoesNotRetryOrBlockLaterDeleteAndCleanup() async throws {
    let client = try await makeAttachmentClient(
      files: [
        (name: "first.txt", bytes: Data("first".utf8)),
        (name: "second.txt", bytes: Data("second".utf8)),
      ],
      content: "metadata fairness"
    )
    defer { try? FileManager.default.removeItem(at: client.root) }
    let (library, namespace, server, snipID, transport, sync) =
      (client.library, client.namespace, client.server, client.snipID, client.transport, client.sync)
    try await sync.fetchThenSendOneBatch()
    let payloadsAccepted = try await snapshot(library, namespace)
    let ordered = payloadsAccepted.publications.sorted {
      $0.metadata.fileName < $1.metadata.fileName
    }
    let failed = try XCTUnwrap(ordered.first)
    let removable = try XCTUnwrap(ordered.last)
    let failedMetadataID = CloudAttachmentRecordCodec.recordID(failed.metadataIdentity)
    let removablePayloadID = CloudAttachmentRecordCodec.recordID(
      removable.metadata.payloadIdentity
    )
    await transport.failNextSentItem(failedMetadataID, failure: .rejected)

    try await sync.sendOneBatch()

    let afterFailure = try await snapshot(library, namespace)
    XCTAssertEqual(
      afterFailure.publications.first(where: {
        $0.metadata.attachmentID == failed.metadata.attachmentID
      })?.lastFailure,
      .rejected
    )
    XCTAssertTrue(afterFailure.publications.first(where: {
      $0.metadata.attachmentID == removable.metadata.attachmentID
    })?.metadataAccepted == true)
    try await keepAttachments([failed.metadata.attachmentID], ofSnip: snipID, in: library)

    try await sync.sendOneBatch()
    try await sync.sendOneBatch()

    let removedPayload = await server.fullSnapshot(for: removablePayloadID)
    XCTAssertNil(removedPayload)
    let failedMetadataSends = await sentRecordIDs(transport).filter { $0 == failedMetadataID }
    XCTAssertEqual(failedMetadataSends.count, 1)
  }

  func testCorruptMetadataSaveShadowQuarantinesOnlyThatPublication() async throws {
    let fixture = try await makePendingAttachmentFixture(names: ["bad", "good"])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let initial = try await snapshot(fixture.library, fixture.namespace)
    let ordered = initial.publications.sorted { $0.metadata.fileName < $1.metadata.fileName }
    let bad = try XCTUnwrap(ordered.first)
    let good = try XCTUnwrap(ordered.last)
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: ordered.map {
        .payloadAccepted(
          attachmentID: $0.metadata.attachmentID,
          expectedRevision: $0.revision,
          shadowData: Data("payload-shadow".utf8),
          systemFields: Data()
        )
      }
    )
    let payloadAccepted = try await snapshot(fixture.library, fixture.namespace)
    let badReady = try XCTUnwrap(payloadAccepted.publications.first(where: {
      $0.metadata.attachmentID == bad.metadata.attachmentID
    }))
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [.metadataConflict(
        attachmentID: badReady.metadata.attachmentID,
        expectedRevision: badReady.revision,
        shadowData: Data("not-a-cloud-record-shadow".utf8),
        systemFields: Data()
      )]
    )

    let pending = try await fixture.store.pendingChanges()

    XCTAssertTrue(pending.operations.contains(where: {
      $0.id == CloudAttachmentRecordCodec.recordID(good.metadataIdentity)
    }))
    XCTAssertFalse(pending.operations.contains(where: {
      $0.id == CloudAttachmentRecordCodec.recordID(bad.metadataIdentity)
    }))
    let after = try await snapshot(fixture.library, fixture.namespace)
    XCTAssertEqual(after.publications.first(where: {
      $0.metadata.attachmentID == bad.metadata.attachmentID
    })?.lastFailure, .invalidRecord)
  }

  func testCorruptMetadataDeleteShadowQuarantinesOnlyThatPublication() async throws {
    let fixture = try await makePendingAttachmentFixture(names: ["bad", "good"])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let initial = try await snapshot(fixture.library, fixture.namespace)
    let ordered = initial.publications.sorted { $0.metadata.fileName < $1.metadata.fileName }
    let bad = try XCTUnwrap(ordered.first)
    let good = try XCTUnwrap(ordered.last)
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [.remoteMetadataAccepted(
        metadata: bad.metadata,
        metadataIdentity: bad.metadataIdentity,
        shadowData: Data("not-a-cloud-record-shadow".utf8),
        systemFields: Data()
      )]
    )
    let local = try await fixture.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first)
    _ = try await fixture.library.perform(
      .editAttachments(
        snipID: snip.id,
        content: snip.content,
        edits: [.existing(attachmentID: good.metadata.attachmentID)],
        expectedUpdatedAt: snip.updatedAt,
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )

    let pending = try await fixture.store.pendingChanges()

    XCTAssertTrue(pending.operations.contains(where: {
      $0.id == CloudAttachmentRecordCodec.recordID(good.metadata.payloadIdentity)
    }))
    XCTAssertFalse(pending.operations.contains(where: {
      $0.id == CloudAttachmentRecordCodec.recordID(bad.metadataIdentity)
    }))
    let after = try await snapshot(fixture.library, fixture.namespace)
    XCTAssertEqual(after.publications.first(where: {
      $0.metadata.attachmentID == bad.metadata.attachmentID
    })?.lastFailure, .invalidRecord)
  }

  func testCorruptCleanupShadowQuarantinesOnlyThatCleanup() async throws {
    let fixture = try await makePendingAttachmentFixture(names: ["removed"])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let initial = try await snapshot(fixture.library, fixture.namespace)
    let publication = try XCTUnwrap(initial.publications.first)
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [.payloadAccepted(
        attachmentID: publication.metadata.attachmentID,
        expectedRevision: publication.revision,
        shadowData: Data("not-a-cloud-record-shadow".utf8),
        systemFields: Data()
      )]
    )
    let payloadAccepted = try await snapshot(fixture.library, fixture.namespace)
    let readyForMetadata = try XCTUnwrap(payloadAccepted.publications.first)
    let server = FakeCloudServer()
    let transport = FakeCloudRecordTransport(server: server, namespace: fixture.namespace)
    let sent = try await transport.send(CloudOutboundBatch(operations: [
      .save(try CloudAttachmentRecordCodec.metadataDraft(readyForMetadata))
    ]))
    guard case .saved(let metadataSnapshot) = try XCTUnwrap(sent.items.first) else {
      return XCTFail("Expected metadata save")
    }
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [.metadataAccepted(
        attachmentID: readyForMetadata.metadata.attachmentID,
        expectedRevision: readyForMetadata.revision,
        shadowData: metadataSnapshot.shadow.data,
        systemFields: metadataSnapshot.shadow.systemFields
      )]
    )
    let local = try await fixture.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first)
    _ = try await fixture.library.perform(
      .editAttachments(
        snipID: snip.id,
        content: snip.content,
        edits: [],
        expectedUpdatedAt: snip.updatedAt,
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )
    _ = try await fixture.store.pendingChanges()
    let removed = try await snapshot(fixture.library, fixture.namespace)
    let deletion = try XCTUnwrap(removed.publications.first)
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [.metadataDeleteAccepted(
        attachmentID: deletion.metadata.attachmentID,
        expectedRevision: deletion.revision
      )]
    )
    let unrelatedURL = fixture.root.appendingPathComponent("unrelated.txt")
    try Data("unrelated payload".utf8).write(to: unrelatedURL)
    _ = try await fixture.library.perform(
      .add(
        content: "unrelated",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [unrelatedURL],
        requestID: UUID(),
        now: Date(timeIntervalSince1970: 3)
      ),
      sortedBy: .manual
    )

    let pending = try await fixture.store.pendingChanges()

    XCTAssertTrue(pending.operations.contains(where: { operation in
      guard case .save(let draft) = operation else { return false }
      return draft.recordType == CloudAttachmentRecordCodec.payloadRecordType
    }))
    XCTAssertFalse(pending.operations.contains(where: {
      $0.id == CloudAttachmentRecordCodec.recordID(publication.metadata.payloadIdentity)
    }))
    let after = try await snapshot(fixture.library, fixture.namespace)
    XCTAssertEqual(after.cleanups.first(where: {
      $0.identity == publication.metadata.payloadIdentity
    })?.lastFailure, .invalidRecord)
  }

  func testTerminalMetadataDeleteAndCleanupFailuresDoNotRetryOrStarveOtherCleanup() async throws {
    let client = try await makeAttachmentClient(
      files: ["first", "second", "third"].enumerated().map { index, name in
        (name: "\(name).txt", bytes: Data("payload-\(index)".utf8))
      },
      content: "delete fairness"
    )
    defer { try? FileManager.default.removeItem(at: client.root) }
    let (library, namespace, server, snipID, transport, sync) =
      (client.library, client.namespace, client.server, client.snipID, client.transport, client.sync)
    try await sync.fetchThenSend()
    try await sync.fetchThenSend()
    let accepted = try await snapshot(library, namespace)
    let ordered = accepted.publications.sorted { $0.metadata.fileName < $1.metadata.fileName }
    let failedDelete = try XCTUnwrap(ordered.first)
    let failedDeleteID = CloudAttachmentRecordCodec.recordID(failedDelete.metadataIdentity)
    await transport.failNextSentItem(failedDeleteID, failure: .rejected)
    try await keepAttachments([], ofSnip: snipID, in: library)

    try await sync.sendPendingUntilSettled()

    let afterDeletes = try await snapshot(library, namespace)
    XCTAssertEqual(afterDeletes.publications.first?.lastFailure, .rejected)
    XCTAssertEqual(afterDeletes.cleanups.count, 2)
    let failedCleanup = try XCTUnwrap(afterDeletes.cleanups.first)
    let successfulCleanup = try XCTUnwrap(afterDeletes.cleanups.last)
    let failedCleanupID = CloudAttachmentRecordCodec.recordID(failedCleanup.identity)
    let successfulCleanupID = CloudAttachmentRecordCodec.recordID(successfulCleanup.identity)
    await transport.failNextSentItem(failedCleanupID, failure: .rejected)

    try await sync.sendPendingUntilSettled()
    try await sync.sendPendingUntilSettled()

    let failedPayload = await server.fullSnapshot(for: failedCleanupID)
    let cleanedPayload = await server.fullSnapshot(for: successfulCleanupID)
    XCTAssertNotNil(failedPayload)
    XCTAssertNil(cleanedPayload)
    let sentIDs = await sentRecordIDs(transport)
    XCTAssertEqual(sentIDs.filter { $0 == failedDeleteID }.count, 2)
    XCTAssertEqual(sentIDs.filter { $0 == failedCleanupID }.count, 2)
  }
}
