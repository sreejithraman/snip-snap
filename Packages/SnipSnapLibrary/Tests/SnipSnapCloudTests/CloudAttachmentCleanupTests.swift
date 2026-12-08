import CryptoKit
import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudAttachmentTransferTests {
  func testMetadataIdentityRemapUpdatesReplacementCleanupDependencyInSameBatch() async throws {
    let fixture = try await makePendingAttachmentFixture(names: ["replacement"])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let initial = try await snapshot(fixture.library, fixture.namespace)
    let replacement = try XCTUnwrap(initial.publications.first)
    let deletedAttachmentID = UUID()
    let deletedMetadataIdentity = CloudTextStorageIdentity(
      zoneName: "data",
      ownerName: "owner",
      recordName: "a-\(deletedAttachmentID.uuidString.lowercased())"
    )
    let deletedPayloadIdentity = CloudTextStorageIdentity(
      zoneName: "payload",
      ownerName: "owner",
      recordName: UUID().uuidString.lowercased()
    )
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [.remoteMetadataAccepted(
        metadata: CloudAttachmentMetadataValue(
          attachmentID: deletedAttachmentID,
          snipID: replacement.metadata.snipID,
          position: replacement.metadata.position,
          fileName: "deleted.txt",
          contentType: "text/plain",
          byteCount: 7,
          sha256: Data(repeating: 7, count: 32),
          payloadIdentity: deletedPayloadIdentity
        ),
        metadataIdentity: deletedMetadataIdentity,
        shadowData: Data(),
        systemFields: Data()
      )]
    )
    let local = try await fixture.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first(where: {
      $0.id == replacement.metadata.snipID
    }))
    _ = try await fixture.library.perform(
      .editAttachments(
        snipID: snip.id,
        content: snip.content,
        edits: [.existing(attachmentID: replacement.metadata.attachmentID)],
        expectedUpdatedAt: snip.updatedAt,
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )
    _ = try await fixture.store.pendingChanges()
    let reconciled = try await snapshot(fixture.library, fixture.namespace)
    let currentReplacement = try XCTUnwrap(reconciled.publications.first(where: {
      $0.metadata.attachmentID == replacement.metadata.attachmentID
    }))
    let deleted = try XCTUnwrap(reconciled.publications.first(where: {
      $0.metadata.attachmentID == deletedAttachmentID
    }))
    XCTAssertFalse(deleted.isLocallyPresent)
    let remappedAttachmentID = UUID()
    let remappedMetadataIdentity = CloudTextStorageIdentity(
      zoneName: "data",
      ownerName: "owner",
      recordName: "a-\(remappedAttachmentID.uuidString.lowercased())"
    )

    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [
        .metadataUnknown(
          attachmentID: currentReplacement.metadata.attachmentID,
          expectedRevision: currentReplacement.revision,
          replacementAttachmentID: remappedAttachmentID,
          replacementMetadataIdentity: remappedMetadataIdentity
        ),
        .metadataDeleteAccepted(
          attachmentID: deleted.metadata.attachmentID,
          expectedRevision: deleted.revision
        ),
      ]
    )

    let after = try await snapshot(fixture.library, fixture.namespace)
    XCTAssertNotNil(after.publications.first(where: {
      $0.metadata.attachmentID == remappedAttachmentID
    }))
    XCTAssertEqual(after.cleanups.first(where: {
      $0.identity == deletedPayloadIdentity
    })?.blockedByAttachmentID, remappedAttachmentID)
  }

  // DC3, across batches: the stored cleanup was blocked by the replacement in an earlier batch,
  // so the later remap must move that stored blocker too.
  func testMetadataIdentityRemapInALaterBatchMovesTheStoredCleanupBlocker() async throws {
    let setup = try await makeRemovedPublishedAttachmentFixture()
    let fixture = setup.fixture
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let removed = setup.removed
    let remaining = setup.remaining
    let cleanupRecordID = CloudAttachmentRecordCodec.recordID(removed.metadata.payloadIdentity)
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [
        .metadataDeleteAccepted(
          attachmentID: removed.metadata.attachmentID,
          expectedRevision: removed.revision
        ),
        .operationFailed(
          attachmentID: remaining.metadata.attachmentID,
          expectedRevision: remaining.revision,
          failure: .retryable
        ),
      ]
    )
    let blocked = try await snapshot(fixture.library, fixture.namespace)
    XCTAssertEqual(blocked.cleanups.first(where: {
      $0.identity == removed.metadata.payloadIdentity
    })?.blockedByAttachmentID, remaining.metadata.attachmentID)
    let retryBatch = try await fixture.store.pendingChanges()
    XCTAssertTrue(retryBatch.operations.contains(where: {
      $0.id == CloudAttachmentRecordCodec.recordID(remaining.metadataIdentity)
    }))
    XCTAssertFalse(retryBatch.operations.contains(where: { $0.id == cleanupRecordID }))
    let retrying = try await snapshot(fixture.library, fixture.namespace)
    let retryingReplacement = try XCTUnwrap(retrying.publications.first(where: {
      $0.metadata.attachmentID == remaining.metadata.attachmentID
    }))
    let remappedAttachmentID = UUID()
    let remappedMetadataIdentity = CloudTextStorageIdentity(
      zoneName: "data",
      ownerName: "owner",
      recordName: "a-\(remappedAttachmentID.uuidString.lowercased())"
    )

    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [.metadataUnknown(
        attachmentID: remaining.metadata.attachmentID,
        expectedRevision: retryingReplacement.revision,
        replacementAttachmentID: remappedAttachmentID,
        replacementMetadataIdentity: remappedMetadataIdentity
      )]
    )

    try await assertCleanupWaitsForRemappedReplacement(
      fixture,
      removedPayload: removed.metadata.payloadIdentity,
      previousPayload: remaining.metadata.payloadIdentity,
      replacedAttachmentID: remaining.metadata.attachmentID,
      remappedAttachmentID: remappedAttachmentID,
      remappedMetadataIdentity: remappedMetadataIdentity
    )
  }

  // DC3, one batch: results run in record-name order, so the delete can precede the remap and
  // insert a cleanup that still names the replacement's old ID.
  func testMetadataIdentityRemapAfterTheDeleteInOneBatchMovesTheNewCleanupBlocker() async throws {
    let setup = try await makeRemovedPublishedAttachmentFixture()
    let fixture = setup.fixture
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let removed = setup.removed
    let remaining = setup.remaining
    let remappedAttachmentID = UUID()
    let remappedMetadataIdentity = CloudTextStorageIdentity(
      zoneName: "data",
      ownerName: "owner",
      recordName: "a-\(remappedAttachmentID.uuidString.lowercased())"
    )

    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [
        .metadataDeleteAccepted(
          attachmentID: removed.metadata.attachmentID,
          expectedRevision: removed.revision
        ),
        .metadataUnknown(
          attachmentID: remaining.metadata.attachmentID,
          expectedRevision: remaining.revision,
          replacementAttachmentID: remappedAttachmentID,
          replacementMetadataIdentity: remappedMetadataIdentity
        ),
      ]
    )

    try await assertCleanupWaitsForRemappedReplacement(
      fixture,
      removedPayload: removed.metadata.payloadIdentity,
      previousPayload: remaining.metadata.payloadIdentity,
      replacedAttachmentID: remaining.metadata.attachmentID,
      remappedAttachmentID: remappedAttachmentID,
      remappedMetadataIdentity: remappedMetadataIdentity
    )
  }

  func testRemovingARemappedAttachmentStillCleansUpBothOldPayloads() async throws {
    let client = try await makeAttachmentClient(fileNames: ["original"])
    defer { try? FileManager.default.removeItem(at: client.root) }
    try await client.sync.fetchThenSendOneBatch()
    try await client.sync.fetchThenSendOneBatch()
    let published = try await snapshot(client.library, client.namespace)
    let original = try XCTUnwrap(published.publications.first)
    let durableFile = try XCTUnwrap(original.localSourceURL)
    try Data("changed bytes".utf8).write(to: durableFile)
    try await client.sync.sendOneBatch()
    let afterUpload = try await snapshot(client.library, client.namespace)
    let uploaded = try publication(of: original.metadata.attachmentID, in: afterUpload)
    XCTAssertTrue(uploaded.payloadAccepted)
    XCTAssertFalse(uploaded.metadataAccepted)
    XCTAssertEqual(uploaded.priorPayloadIdentity, original.metadata.payloadIdentity)
    XCTAssertNotEqual(uploaded.metadata.payloadIdentity, original.metadata.payloadIdentity)
    let oldPayloads = [original.metadata.payloadIdentity, uploaded.metadata.payloadIdentity]

    let metadataID = CloudAttachmentRecordCodec.recordID(original.metadataIdentity)
    let serverRecord = await client.server.fullSnapshot(for: metadataID)
    let serverMetadata = try XCTUnwrap(serverRecord)
    let peerTransport = FakeCloudRecordTransport(server: client.server, namespace: client.namespace)
    let deleted = try await peerTransport.send(CloudOutboundBatch(operations: [
      .delete(metadataID, base: serverMetadata.shadow)
    ]))
    try await peerTransport.confirmApplied(deleted.id)
    try await client.sync.sendOneBatch()

    let remapped = try await snapshot(client.library, client.namespace)
    let replacement = try XCTUnwrap(remapped.publications.first)
    XCTAssertNotEqual(replacement.metadata.attachmentID, original.metadata.attachmentID)
    XCTAssertFalse(replacement.payloadAccepted)
    XCTAssertNil(replacement.priorPayloadIdentity)
    XCTAssertEqual(Set(remapped.cleanups.map(\.identity)), Set(oldPayloads))
    for payload in oldPayloads {
      XCTAssertEqual(
        remapped.cleanups.first(where: { $0.identity == payload })?.blockedByAttachmentID,
        replacement.metadata.attachmentID
      )
      let record = await client.server.fullSnapshot(for: CloudAttachmentRecordCodec.recordID(payload))
      XCTAssertNotNil(record, "Both old payloads must still exist before the replacement is removed.")
    }

    try await keepAttachments([], ofSnip: client.snipID, in: client.library)
    let settled = try await client.sync.sendPendingUntilSettled()

    XCTAssertTrue(settled.settled)
    for payload in oldPayloads {
      let record = await client.server.fullSnapshot(for: CloudAttachmentRecordCodec.recordID(payload))
      XCTAssertNil(record, "Removing the replacement must release both old payload cleanups.")
    }
  }

  func testRemovingAndRestoringADownloadedAttachmentKeepsItsPublishedMetadata() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let added = try await library.perform(
      .add(
        content: "downloaded attachment",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    guard case .add(.added(let snipID)) = added.outcome else {
      return XCTFail("Expected a saved snip")
    }
    let namespace = namespaceValue()
    let store = CloudFullSyncPersistence(
      library: library,
      namespace: namespace,
      dataZone: CloudZoneID(name: "data", ownerName: "owner"),
      payloadZone: CloudZoneID(name: "payload", ownerName: "owner")
    )
    let attachmentID = UUID()
    let metadataIdentity = CloudTextStorageIdentity(
      zoneName: "data",
      ownerName: "owner",
      recordName: "a-\(attachmentID.uuidString.lowercased())"
    )
    let payloadIdentity = CloudTextStorageIdentity(
      zoneName: "payload",
      ownerName: "owner",
      recordName: UUID().uuidString.lowercased()
    )
    let bytes = Data("downloaded, removed, and restored".utf8)
    let shadow = try metadataShadow(metadataIdentity)
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [.remoteMetadataAccepted(
        metadata: CloudAttachmentMetadataValue(
          attachmentID: attachmentID,
          snipID: snipID,
          position: 0,
          fileName: "downloaded.txt",
          contentType: "text/plain",
          byteCount: Int64(bytes.count),
          sha256: Data(SHA256.hash(data: bytes)),
          payloadIdentity: payloadIdentity
        ),
        metadataIdentity: metadataIdentity,
        shadowData: shadow.data,
        systemFields: shadow.systemFields
      )]
    )
    let stagingRoot = try await library.cloudAttachmentStagingRoot(
      namespaceKey: namespace.namespaceKey
    )
    let staged = stagingRoot.appendingPathComponent("restore/payload")
    try FileManager.default.createDirectory(
      at: staged.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try bytes.write(to: staged)
    _ = try await library.installCloudAttachmentDownload(
      namespaceKey: namespace.namespaceKey,
      attachmentID: attachmentID,
      expectedPayloadIdentity: payloadIdentity,
      expectedField: CloudAttachmentRecordCodec.assetField,
      download: CloudAttachmentCacheDownload(
        payloadIdentity: payloadIdentity,
        field: CloudAttachmentRecordCodec.assetField,
        fileURL: staged,
        byteCount: Int64(bytes.count),
        sha256: Data(SHA256.hash(data: bytes))
      ),
      maximumBytes: 1_024,
      now: .distantPast
    )
    let metadataRecordID = CloudAttachmentRecordCodec.recordID(metadataIdentity)
    let publishedStorage = try await snapshot(library, namespace)
    let published = try XCTUnwrap(publishedStorage.publications.first)
    let local = try await library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first(where: { $0.id == snipID }))
    XCTAssertEqual(snip.attachments.map(\.id), [attachmentID])
    XCTAssertTrue(snip.attachments.first?.relativePath.hasPrefix("CloudDownloads/") == true)

    _ = try await library.perform(.delete(ids: [snipID]), sortedBy: .manual)
    let removalBatch = try await store.pendingChanges()

    let removedStorage = try await snapshot(library, namespace)
    let removed = try XCTUnwrap(removedStorage.publications.first)
    XCTAssertFalse(removed.isLocallyPresent)
    XCTAssertTrue(removed.metadataAccepted)
    XCTAssertNil(removed.lastFailure)
    XCTAssertEqual(removed.revision, published.revision + 1)
    let plansMetadataDelete = removalBatch.operations.contains(where: { operation in
      guard case .delete(let id, _) = operation else { return false }
      return id == metadataRecordID
    })
    XCTAssertTrue(plansMetadataDelete)

    _ = try await library.perform(.restore(snips: [snip]), sortedBy: .manual)
    let restoreBatch = try await store.pendingChanges()

    let restoredStorage = try await snapshot(library, namespace)
    let restored = try XCTUnwrap(restoredStorage.publications.first)
    XCTAssertTrue(restored.isLocallyPresent)
    XCTAssertTrue(restored.payloadAccepted)
    XCTAssertTrue(restored.metadataAccepted)
    XCTAssertNil(restored.lastFailure)
    XCTAssertFalse(restoreBatch.operations.contains(where: { $0.id == metadataRecordID }))
    let restoredLocal = try await library.checkedSnapshot(sortedBy: .manual)
    let restoredURL = try XCTUnwrap(restoredLocal.attachmentURLs[attachmentID])
    XCTAssertEqual(try Data(contentsOf: restoredURL), bytes)
  }

  func testPendingMetadataDoesNotDelayUnrelatedPayloadCleanup() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = root.appendingPathComponent("first.txt")
    let second = root.appendingPathComponent("second.txt")
    try Data("first".utf8).write(to: first)
    try Data("second".utf8).write(to: second)
    let namespace = namespaceValue()
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let added = try await library.perform(
      .add(
        content: "cleanup fairness",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [first, second],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    guard case .add(.added(let snipID)) = added.outcome else {
      return XCTFail("Expected a saved snip")
    }
    let server = FakeCloudServer()
    let transport = FakeCloudRecordTransport(
      server: server,
      namespace: namespace,
      automaticallyFetchedZones: [dataZone]
    )
    let store = CloudFullSyncPersistence(
      library: library,
      namespace: namespace,
      dataZone: dataZone,
      payloadZone: payloadZone
    )
    try await store.approveEnrollment(references: [
      CloudEntityReference(kind: .list, domainID: SnipList.inbox.id),
      CloudEntityReference(kind: .snip, domainID: snipID),
    ])
    let sync = CloudFullSyncCoordinator(
      store: store,
      transport: transport,
      fetchScope: .zones([dataZone])
    )
    try await sync.fetchThenSendOneBatch()
    try await sync.fetchThenSendOneBatch()
    let accepted = try await snapshot(library, namespace)
    let ordered = accepted.publications.sorted { $0.metadata.fileName < $1.metadata.fileName }
    let replacing = try XCTUnwrap(ordered.first)
    let removing = try XCTUnwrap(ordered.last)
    let local = try await library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first(where: { $0.id == snipID }))
    _ = try await library.perform(
      .editAttachments(
        snipID: snipID,
        content: snip.content,
        edits: [.existing(attachmentID: replacing.metadata.attachmentID)],
        expectedUpdatedAt: snip.updatedAt,
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )
    try await sync.sendOneBatch()
    let withCleanup = try await snapshot(library, namespace)
    let cleanup = try XCTUnwrap(withCleanup.cleanups.first(where: {
      $0.identity == removing.metadata.payloadIdentity
    }))
    let replacement = root.appendingPathComponent("replacement.txt")
    try Data("replacement".utf8).write(to: replacement)
    let updated = try await library.checkedSnapshot(sortedBy: .manual)
    let updatedSnip = try XCTUnwrap(updated.snips.first(where: { $0.id == snipID }))
    _ = try await library.perform(
      .editAttachments(
        snipID: snipID,
        content: updatedSnip.content,
        edits: [.replacement(
          attachmentID: replacing.metadata.attachmentID,
          sourceURL: replacement
        )],
        expectedUpdatedAt: updatedSnip.updatedAt,
        now: Date(timeIntervalSince1970: 3)
      ),
      sortedBy: .manual
    )
    _ = try await store.pendingChanges()
    let prepared = try await snapshot(library, namespace)
    let replacementPublication = try XCTUnwrap(prepared.publications.first(where: {
      $0.metadata.fileName == "replacement.txt"
    }))
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [.payloadAccepted(
        attachmentID: replacementPublication.metadata.attachmentID,
        expectedRevision: replacementPublication.revision,
        shadowData: Data("payload-shadow".utf8),
        systemFields: Data()
      )]
    )

    let pending = try await store.pendingChanges()
    let pendingIDs = Set(pending.operations.map(\.id))

    XCTAssertTrue(pendingIDs.contains(CloudAttachmentRecordCodec.recordID(
      replacementPublication.metadataIdentity
    )))
    XCTAssertTrue(pendingIDs.contains(CloudAttachmentRecordCodec.recordID(cleanup.identity)))
  }

  func testDeleteConflictsRetryFromServerShadowsThroughPayloadCleanup() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let namespace = namespaceValue()
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    let source = root.appendingPathComponent("delete.txt")
    try Data("delete me".utf8).write(to: source)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let added = try await library.perform(
      .add(
        content: "delete conflict",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    guard case .add(.added(let snipID)) = added.outcome else {
      return XCTFail("Expected a saved snip")
    }
    let server = FakeCloudServer()
    let store = CloudFullSyncPersistence(
      library: library,
      namespace: namespace,
      dataZone: dataZone,
      payloadZone: payloadZone
    )
    try await store.approveEnrollment(references: [
      CloudEntityReference(kind: .list, domainID: SnipList.inbox.id),
      CloudEntityReference(kind: .snip, domainID: snipID),
    ])
    let sync = CloudFullSyncCoordinator(
      store: store,
      transport: FakeCloudRecordTransport(
        server: server,
        namespace: namespace,
        automaticallyFetchedZones: [dataZone]
      ),
      fetchScope: .zones([dataZone])
    )
    try await sync.fetchThenSendOneBatch()
    try await sync.fetchThenSendOneBatch()
    let settled = try await snapshot(library, namespace)
    let publication = try XCTUnwrap(settled.publications.first)
    let metadataID = CloudAttachmentRecordCodec.recordID(publication.metadataIdentity)
    let payloadID = CloudAttachmentRecordCodec.recordID(publication.metadata.payloadIdentity)

    let fetchedServerMetadata = await server.fullSnapshot(for: metadataID)
    let serverMetadata = try XCTUnwrap(fetchedServerMetadata)
    var externalMetadataFields = serverMetadata.encryptedFields
    externalMetadataFields["futureDeleteField"] = .string("preserve")
    _ = try await server.send(
      CloudOutboundBatch(operations: [.save(CloudRecordDraft(
        id: metadataID,
        recordType: serverMetadata.recordType,
        schemaVersion: serverMetadata.schemaVersion,
        routingFields: serverMetadata.routingFields,
        encryptedFields: externalMetadataFields,
        base: serverMetadata.shadow
      ))]),
      failures: [:]
    )
    let currentSnapshot = try await library.checkedSnapshot(sortedBy: .manual)
    let current = try XCTUnwrap(currentSnapshot.snips.first)
    _ = try await library.perform(
      .editAttachments(
        snipID: snipID,
        content: current.content,
        edits: [],
        expectedUpdatedAt: current.updatedAt,
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )

    try await sync.sendOneBatch()
    let metadataAfterConflict = await server.fullSnapshot(for: metadataID)
    XCTAssertNotNil(metadataAfterConflict)
    try await sync.sendOneBatch()
    let metadataAfterRetry = await server.fullSnapshot(for: metadataID)
    XCTAssertNil(metadataAfterRetry)

    let fetchedServerPayload = await server.fullSnapshot(for: payloadID)
    let serverPayload = try XCTUnwrap(fetchedServerPayload)
    var externalPayloadFields = serverPayload.encryptedFields
    externalPayloadFields["futureDeleteField"] = .string("preserve")
    _ = try await server.send(
      CloudOutboundBatch(operations: [.save(CloudRecordDraft(
        id: payloadID,
        recordType: serverPayload.recordType,
        schemaVersion: serverPayload.schemaVersion,
        routingFields: serverPayload.routingFields,
        encryptedFields: externalPayloadFields,
        base: serverPayload.shadow
      ))]),
      failures: [:]
    )
    try await sync.sendOneBatch()
    let payloadAfterConflict = await server.fullSnapshot(for: payloadID)
    XCTAssertNotNil(payloadAfterConflict)
    try await sync.sendOneBatch()
    let payloadAfterRetry = await server.fullSnapshot(for: payloadID)
    XCTAssertNil(payloadAfterRetry)
    let final = try await snapshot(library, namespace)
    XCTAssertTrue(final.cleanups.isEmpty)
  }

  private func assertCleanupWaitsForRemappedReplacement(
    _ fixture: PendingAttachmentFixture,
    removedPayload: CloudTextStorageIdentity,
    previousPayload: CloudTextStorageIdentity,
    replacedAttachmentID: UUID,
    remappedAttachmentID: UUID,
    remappedMetadataIdentity: CloudTextStorageIdentity,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    let payloadsOwedCleanup = [removedPayload, previousPayload]
    let cleanupIDs = Set(payloadsOwedCleanup.map(CloudAttachmentRecordCodec.recordID))
    let remappedMetadataRecordID = CloudAttachmentRecordCodec.recordID(remappedMetadataIdentity)
    let remapped = try await snapshot(fixture.library, fixture.namespace)
    XCTAssertNil(remapped.publications.first(where: {
      $0.metadata.attachmentID == replacedAttachmentID
    }), "The remap must retire the replaced publication.", file: file, line: line)
    let replacement = try XCTUnwrap(remapped.publications.first(where: {
      $0.metadata.attachmentID == remappedAttachmentID
    }), "The remap must add the replacement publication.", file: file, line: line)
    let freshPayload = replacement.metadata.payloadIdentity
    XCTAssertNotEqual(freshPayload, previousPayload, file: file, line: line)
    XCTAssertFalse(replacement.payloadAccepted, file: file, line: line)
    XCTAssertFalse(
      replacement.metadataAccepted,
      "The replacement's metadata must start pending.",
      file: file,
      line: line
    )
    for payload in payloadsOwedCleanup {
      XCTAssertEqual(
        remapped.cleanups.first(where: { $0.identity == payload })?.blockedByAttachmentID,
        remappedAttachmentID,
        "Both cleanups must wait for the remapped replacement.",
        file: file,
        line: line
      )
    }

    let remappedBatch = try await fixture.store.pendingChanges()
    let beforePayload = remappedBatch.operations.map(\.id)
    let freshPayloadRecordID = CloudAttachmentRecordCodec.recordID(freshPayload)
    XCTAssertTrue(beforePayload.contains(freshPayloadRecordID), file: file, line: line)
    XCTAssertFalse(beforePayload.contains(remappedMetadataRecordID), file: file, line: line)
    XCTAssertTrue(
      cleanupIDs.isDisjoint(with: beforePayload),
      "The old payloads must stay while the fresh payload is pending.",
      file: file,
      line: line
    )
    let staged = try await snapshot(fixture.library, fixture.namespace)
    let stagedReplacement = try publication(of: remappedAttachmentID, in: staged)
    let acceptedPayload = try payloadShadow(freshPayload)
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [.payloadAccepted(
        attachmentID: remappedAttachmentID,
        expectedRevision: stagedReplacement.revision,
        shadowData: acceptedPayload.data,
        systemFields: acceptedPayload.systemFields
      )]
    )

    let afterPayload = try await fixture.store.pendingChanges()
    XCTAssertTrue(
      afterPayload.operations.contains(where: { $0.id == remappedMetadataRecordID }),
      "The replacement's metadata save must be planned.",
      file: file,
      line: line
    )
    XCTAssertTrue(
      cleanupIDs.isDisjoint(with: afterPayload.operations.map(\.id)),
      "The old payloads must stay until the replacement's metadata is accepted.",
      file: file,
      line: line
    )
    let ready = try await snapshot(fixture.library, fixture.namespace)
    let readyReplacement = try XCTUnwrap(ready.publications.first(where: {
      $0.metadata.attachmentID == remappedAttachmentID
    }), "The replacement must still be pending after planning.", file: file, line: line)
    let shadow = try metadataShadow(remappedMetadataIdentity)
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: [.metadataAccepted(
        attachmentID: remappedAttachmentID,
        expectedRevision: readyReplacement.revision,
        shadowData: shadow.data,
        systemFields: shadow.systemFields
      )]
    )

    let releasedBatch = try await fixture.store.pendingChanges()

    XCTAssertTrue(
      cleanupIDs.isSubset(of: releasedBatch.operations.map(\.id)),
      "Accepting the replacement's metadata must release both old payload cleanups.",
      file: file,
      line: line
    )
  }
}
