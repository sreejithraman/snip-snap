import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudAttachmentTransferTests {
  func testNormalSyncPublishesPayloadBeforeMetadataAndRemoteClientSeesAttachment() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let namespace = namespaceValue()
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    let server = FakeCloudServer()
    let source = root.appendingPathComponent("local-first.txt")
    let bytes = Data("saved before the network".utf8)
    try bytes.write(to: source)
    let senderLibrary = try SwiftDataSnipLibrary(
      storeURL: root.appendingPathComponent("sender.store")
    )
    let update = try await senderLibrary.perform(
      .add(
        content: "with an attachment",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    guard case .add(.added(let snipID)) = update.outcome else {
      return XCTFail("Expected a saved snip")
    }
    let senderStore = CloudFullSyncPersistence(
      library: senderLibrary,
      namespace: namespace,
      dataZone: dataZone,
      payloadZone: payloadZone
    )
    try await senderStore.approveEnrollment(references: [
      CloudEntityReference(kind: .list, domainID: SnipList.inbox.id),
      CloudEntityReference(kind: .snip, domainID: snipID),
    ])
    let sender = CloudFullSyncCoordinator(
      store: senderStore,
      transport: FakeCloudRecordTransport(
        server: server,
        namespace: namespace,
        automaticallyFetchedZones: [dataZone]
      ),
      fetchScope: .zones([dataZone])
    )

    try await sender.fetchThenSendOneBatch()

    let afterPayload = try await snapshot(senderLibrary, namespace)
    let publication = try XCTUnwrap(afterPayload.publications.first)
    XCTAssertTrue(publication.payloadAccepted)
    XCTAssertFalse(publication.metadataAccepted)
    let payloadCount = await server.acceptedOperationCount(
      for: CloudAttachmentRecordCodec.recordID(publication.metadata.payloadIdentity)
    )
    let metadataCount = await server.acceptedOperationCount(
      for: CloudAttachmentRecordCodec.recordID(publication.metadataIdentity)
    )
    XCTAssertEqual(payloadCount, 1)
    XCTAssertEqual(metadataCount, 0)

    try await sender.fetchThenSendOneBatch()

    let afterMetadata = try await snapshot(senderLibrary, namespace)
    XCTAssertTrue(try XCTUnwrap(afterMetadata.publications.first).metadataAccepted)
    let receiverLibrary = try SwiftDataSnipLibrary(
      storeURL: root.appendingPathComponent("receiver.store")
    )
    let receiverStore = CloudFullSyncPersistence(
      library: receiverLibrary,
      namespace: namespace,
      dataZone: dataZone,
      payloadZone: payloadZone
    )
    let receiverTransport = FakeCloudRecordTransport(
      server: server,
      namespace: namespace,
      automaticallyFetchedZones: [dataZone]
    )
    let receiver = CloudFullSyncCoordinator(
      store: receiverStore,
      transport: receiverTransport,
      fetchScope: .zones([dataZone])
    )
    try await receiver.fetchRemote()

    let received = try await receiverLibrary.checkedSnapshot(sortedBy: .manual)
    let receivedSnip = try XCTUnwrap(received.snips.first(where: { $0.id == snipID }))
    XCTAssertEqual(receivedSnip.attachments.map(\.fileName), ["local-first.txt"])
    let receivedAttachmentID = try XCTUnwrap(receivedSnip.attachments.first).id
    XCTAssertNil(received.attachmentURLs[receivedAttachmentID])
    let downloads = CloudAttachmentTransferCoordinator(
      library: receiverLibrary,
      namespace: namespace,
      payloadZone: payloadZone,
      transport: receiverTransport,
      maximumCacheBytes: 1024
    )
    let downloaded = try await downloads.download(attachmentID: receivedAttachmentID)
    XCTAssertEqual(try Data(contentsOf: downloaded), bytes)

    try await receiver.fetchRemote()

    let afterLaterSync = try await receiverLibrary.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(afterLaterSync.attachmentURLs[receivedAttachmentID], downloaded)
  }

  func testQuotaUploadFailureDoesNotFalseAcceptBeforeRetry() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let namespace = namespaceValue()
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    let source = root.appendingPathComponent("offline.txt")
    let bytes = Data("local save survives".utf8)
    try bytes.write(to: source)
    let storeURL = root.appendingPathComponent("store")
    var library: SwiftDataSnipLibrary? = try SwiftDataSnipLibrary(storeURL: storeURL)
    let update = try await library?.perform(
      .add(
        content: "offline",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    guard case .add(.added(let snipID)) = update?.outcome else {
      return XCTFail("Expected a saved snip")
    }
    let server = FakeCloudServer()
    let offline = FakeCloudRecordTransport(
      server: server,
      namespace: namespace,
      automaticallyFetchedZones: [dataZone]
    )
    let firstStore = CloudFullSyncPersistence(
      library: try XCTUnwrap(library),
      namespace: namespace,
      dataZone: dataZone,
      payloadZone: payloadZone
    )
    try await firstStore.approveEnrollment(references: [
      CloudEntityReference(kind: .list, domainID: SnipList.inbox.id),
      CloudEntityReference(kind: .snip, domainID: snipID),
    ])
    _ = try await firstStore.pendingChanges()
    let beforeFailure = try await snapshot(try XCTUnwrap(library), namespace)
    let queuedPublication = try XCTUnwrap(beforeFailure.publications.first)
    await offline.failNextSentItem(
      CloudAttachmentRecordCodec.recordID(queuedPublication.metadata.payloadIdentity),
      failure: .quotaExceeded
    )
    let first = CloudFullSyncCoordinator(
      store: firstStore,
      transport: offline,
      fetchScope: .zones([dataZone])
    )
    try await first.sendPendingUntilSettled()

    let savedLocally = try await library?.checkedSnapshot(sortedBy: .manual)
    let attachmentID = try XCTUnwrap(savedLocally?.snips.first?.attachments.first?.id)
    let localURL = try XCTUnwrap(savedLocally?.attachmentURLs[attachmentID])
    XCTAssertEqual(try Data(contentsOf: localURL), bytes)
    let queued = try await snapshot(try XCTUnwrap(library), namespace)
    XCTAssertEqual(queued.publications.first?.transferState, .failed(.quotaExceeded))
    XCTAssertFalse(try XCTUnwrap(queued.publications.first).metadataAccepted)
    let failedPayloadCount = await server.acceptedOperationCount(
      for: CloudAttachmentRecordCodec.recordID(queuedPublication.metadata.payloadIdentity)
    )
    XCTAssertEqual(failedPayloadCount, 0)
    let durableUpload = try XCTUnwrap(queued.publications.first?.sourceURL)
    XCTAssertNotEqual(durableUpload.standardizedFileURL, localURL.standardizedFileURL)
    XCTAssertEqual(try Data(contentsOf: durableUpload), bytes)

    library = nil
    let reopened = try SwiftDataSnipLibrary(storeURL: storeURL)
    let resumedStore = CloudFullSyncPersistence(
      library: reopened,
      namespace: namespace,
      dataZone: dataZone,
      payloadZone: payloadZone
    )
    let resumed = CloudFullSyncCoordinator(
      store: resumedStore,
      transport: FakeCloudRecordTransport(
        server: server,
        namespace: namespace,
        automaticallyFetchedZones: [dataZone]
      ),
      fetchScope: .zones([dataZone])
    )
    try await resumed.fetchThenSend()
    let automaticRetryCount = await server.acceptedOperationCount(
      for: CloudAttachmentRecordCodec.recordID(queuedPublication.metadata.payloadIdentity)
    )
    let automaticallyRetried = try await snapshot(reopened, namespace)
    XCTAssertEqual(automaticRetryCount, 0)
    XCTAssertEqual(
      automaticallyRetried.publications.first?.transferState,
      .failed(.quotaExceeded)
    )

    try await resumedStore.prepareManualRetry()
    try await resumed.fetchThenSend()
    try await resumed.fetchThenSend()

    let settled = try await snapshot(reopened, namespace)
    XCTAssertTrue(try XCTUnwrap(settled.publications.first).metadataAccepted)
    let retriedPayloadCount = await server.acceptedOperationCount(
      for: CloudAttachmentRecordCodec.recordID(queuedPublication.metadata.payloadIdentity)
    )
    XCTAssertEqual(retriedPayloadCount, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: durableUpload.path))
  }

  func testInterruptedUploadRetriesWithoutDuplicateAcceptance() async throws {
    let fixture = try await makePendingAttachmentFixture(names: ["interrupted"])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try await fixture.store.approveEnrollment(references: [])
    let initial = try await snapshot(fixture.library, fixture.namespace)
    let publication = try XCTUnwrap(initial.publications.first)
    let payloadID = CloudAttachmentRecordCodec.recordID(publication.metadata.payloadIdentity)
    let server = FakeCloudServer()
    let transport = FakeCloudRecordTransport(
      server: server,
      namespace: fixture.namespace,
      automaticallyFetchedZones: [CloudZoneID(name: "data", ownerName: "owner")]
    )
    await transport.failNextSentItem(payloadID, failure: .retryable)
    let coordinator = CloudFullSyncCoordinator(
      store: fixture.store,
      transport: transport,
      fetchScope: .zones([CloudZoneID(name: "data", ownerName: "owner")])
    )

    try await coordinator.sendPendingUntilSettled()

    let interrupted = try await snapshot(fixture.library, fixture.namespace)
    XCTAssertFalse(try XCTUnwrap(interrupted.publications.first).metadataAccepted)
    let interruptedCount = await server.acceptedOperationCount(for: payloadID)
    XCTAssertEqual(interruptedCount, 0)

    let retry = try await coordinator.sendPendingUntilSettled()

    let settled = try await snapshot(fixture.library, fixture.namespace)
    XCTAssertTrue(try XCTUnwrap(settled.publications.first).metadataAccepted)
    XCTAssertTrue(retry.settled)
    let settledCount = await server.acceptedOperationCount(for: payloadID)
    XCTAssertEqual(settledCount, 1)
  }

  func testReplacementPublishesNewPayloadAndMetadataBeforeDeletingOldPayload() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let namespace = namespaceValue()
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    let server = FakeCloudServer()
    let source = root.appendingPathComponent("first.txt")
    try Data("first".utf8).write(to: source)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let added = try await library.perform(
      .add(
        content: "replace",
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
    let attachmentID = try XCTUnwrap(added.snapshot.snips.first?.attachments.first?.id)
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
    let firstStorage = try await snapshot(library, namespace)
    let firstPublication = try XCTUnwrap(firstStorage.publications.first)
    let oldPayloadID = CloudAttachmentRecordCodec.recordID(
      firstPublication.metadata.payloadIdentity
    )

    let replacement = root.appendingPathComponent("second.txt")
    try Data("second payload".utf8).write(to: replacement)
    let currentSnapshot = try await library.checkedSnapshot(sortedBy: .manual)
    let current = try XCTUnwrap(currentSnapshot.snips.first)
    _ = try await library.perform(
      .editAttachments(
        snipID: snipID,
        content: current.content,
        edits: [.replacement(attachmentID: attachmentID, sourceURL: replacement)],
        expectedUpdatedAt: current.updatedAt,
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )
    let replacedSnapshot = try await library.checkedSnapshot(sortedBy: .manual)
    let replacementAttachmentID = try XCTUnwrap(
      replacedSnapshot.snips.first?.attachments.first?.id
    )
    XCTAssertNotEqual(replacementAttachmentID, attachmentID)

    try await sync.fetchThenSendOneBatch()

    let payloadStorage = try await snapshot(library, namespace)
    let payloadAccepted = try XCTUnwrap(payloadStorage.publications.first(where: {
      $0.metadata.attachmentID == replacementAttachmentID
    }))
    let newPayloadID = CloudAttachmentRecordCodec.recordID(
      payloadAccepted.metadata.payloadIdentity
    )
    XCTAssertNotEqual(newPayloadID, oldPayloadID)
    let oldAfterPayload = await server.fullSnapshot(for: oldPayloadID)
    let newAfterPayload = await server.fullSnapshot(for: newPayloadID)
    XCTAssertNotNil(oldAfterPayload)
    XCTAssertNotNil(newAfterPayload)
    XCTAssertFalse(payloadAccepted.metadataAccepted)

    try await sync.fetchThenSendOneBatch()

    let metadataAccepted = try await snapshot(library, namespace)
    XCTAssertTrue(try XCTUnwrap(metadataAccepted.publications.first(where: {
      $0.metadata.attachmentID == replacementAttachmentID
    })).metadataAccepted)
    XCTAssertEqual(
      metadataAccepted.cleanups.map(\.identity),
      [firstPublication.metadata.payloadIdentity]
    )
    let oldAfterMetadata = await server.fullSnapshot(for: oldPayloadID)
    XCTAssertNotNil(oldAfterMetadata)

    try await sync.fetchThenSendOneBatch()

    let afterMetadataDeletion = try await snapshot(library, namespace)
    XCTAssertTrue(afterMetadataDeletion.cleanups.isEmpty)
    let oldAfterMetadataDeletion = await server.fullSnapshot(for: oldPayloadID)
    XCTAssertNil(oldAfterMetadataDeletion)
    let newAfterCleanup = await server.fullSnapshot(for: newPayloadID)
    let finalStorage = try await snapshot(library, namespace)
    XCTAssertNotNil(newAfterCleanup)
    XCTAssertTrue(finalStorage.cleanups.isEmpty)
  }

  func testMetadataConflictRetriesFromServerShadowAndKeepsUnknownFields() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let namespace = namespaceValue()
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    let first = root.appendingPathComponent("first.txt")
    let second = root.appendingPathComponent("second.txt")
    try Data("first".utf8).write(to: first)
    try Data("second".utf8).write(to: second)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let update = try await library.perform(
      .add(
        content: "two",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [first, second],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    guard case .add(.added(let snipID)) = update.outcome else {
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

    let initial = try await snapshot(library, namespace)
    let target = try XCTUnwrap(initial.publications.first)
    let metadataID = CloudAttachmentRecordCodec.recordID(target.metadataIdentity)
    let fetchedServerRecord = await server.fullSnapshot(for: metadataID)
    let serverRecord = try XCTUnwrap(fetchedServerRecord)
    var externalFields = serverRecord.encryptedFields
    externalFields["futureClientField"] = .string("keep me")
    let externalDraft = CloudRecordDraft(
      id: metadataID,
      recordType: serverRecord.recordType,
      schemaVersion: serverRecord.schemaVersion,
      routingFields: serverRecord.routingFields,
      encryptedFields: externalFields,
      base: serverRecord.shadow
    )
    let external = FakeCloudRecordTransport(server: server, namespace: namespace)
    let externalResult = try await external.send(CloudOutboundBatch(operations: [.save(externalDraft)]))
    try await external.confirmApplied(externalResult.id)

    let local = try await library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first(where: { $0.id == snipID }))
    _ = try await library.perform(
      .editAttachments(
        snipID: snipID,
        content: snip.content,
        edits: snip.attachments.reversed().map { .existing(attachmentID: $0.id) },
        expectedUpdatedAt: snip.updatedAt,
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )

    try await sync.sendOneBatch()
    let conflicted = try await snapshot(library, namespace)
    XCTAssertFalse(try XCTUnwrap(conflicted.publications.first(where: {
      $0.metadata.attachmentID == target.metadata.attachmentID
    })).metadataAccepted)

    try await sync.sendOneBatch()
    let settled = try await snapshot(library, namespace)
    XCTAssertTrue(try XCTUnwrap(settled.publications.first(where: {
      $0.metadata.attachmentID == target.metadata.attachmentID
    })).metadataAccepted)
    let fetchedFinalServer = await server.fullSnapshot(for: metadataID)
    let finalServer = try XCTUnwrap(fetchedFinalServer)
    XCTAssertEqual(finalServer.encryptedFields["futureClientField"], .string("keep me"))
  }

  func testMetadataSaveAfterRemoteDeleteUsesNewAttachmentIdentity() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let namespace = namespaceValue()
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    let first = root.appendingPathComponent("first.txt")
    let second = root.appendingPathComponent("second.txt")
    try Data("first".utf8).write(to: first)
    try Data("second".utf8).write(to: second)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let update = try await library.perform(
      .add(
        content: "remote delete race",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [first, second],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    guard case .add(.added(let snipID)) = update.outcome else {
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
    let initial = try await snapshot(library, namespace)
    let target = try XCTUnwrap(initial.publications.first(where: {
      $0.metadata.fileName == "first.txt"
    }))
    let oldAttachmentID = target.metadata.attachmentID
    let oldMetadataID = CloudAttachmentRecordCodec.recordID(target.metadataIdentity)
    let oldPayloadID = CloudAttachmentRecordCodec.recordID(target.metadata.payloadIdentity)
    let fetchedServerMetadata = await server.fullSnapshot(for: oldMetadataID)
    let serverMetadata = try XCTUnwrap(fetchedServerMetadata)
    let secondClient = FakeCloudRecordTransport(server: server, namespace: namespace)
    let deleted = try await secondClient.send(CloudOutboundBatch(operations: [
      .delete(oldMetadataID, base: serverMetadata.shadow)
    ]))
    try await secondClient.confirmApplied(deleted.id)

    let local = try await library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first(where: { $0.id == snipID }))
    _ = try await library.perform(
      .editAttachments(
        snipID: snipID,
        content: snip.content,
        edits: snip.attachments.reversed().map { .existing(attachmentID: $0.id) },
        expectedUpdatedAt: snip.updatedAt,
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )

    try await sync.sendOneBatch()

    let recovered = try await snapshot(library, namespace)
    let replacement = try XCTUnwrap(recovered.publications.first(where: {
      $0.metadata.fileName == target.metadata.fileName
    }))
    let replacementID = replacement.metadata.attachmentID
    let newMetadataID = CloudAttachmentRecordCodec.recordID(replacement.metadataIdentity)
    let freshPayloadID = CloudAttachmentRecordCodec.recordID(replacement.metadata.payloadIdentity)
    XCTAssertNotEqual(replacementID, oldAttachmentID)
    XCTAssertNotEqual(replacement.metadataIdentity, target.metadataIdentity)
    XCTAssertNotEqual(freshPayloadID, oldPayloadID)
    XCTAssertFalse(replacement.payloadAccepted)
    XCTAssertFalse(replacement.metadataAccepted)
    let domain = try await library.checkedSnapshot(sortedBy: .manual)
    let domainSnip = try XCTUnwrap(domain.snips.first(where: { $0.id == snipID }))
    XCTAssertFalse(domainSnip.attachments.contains(where: { $0.id == oldAttachmentID }))
    XCTAssertTrue(domainSnip.attachments.contains(where: { $0.id == replacementID }))

    try await sync.sendOneBatch()

    let afterUpload = try await snapshot(library, namespace)
    let uploaded = try publication(of: replacementID, in: afterUpload)
    XCTAssertTrue(uploaded.payloadAccepted)
    XCTAssertFalse(uploaded.metadataAccepted)
    let freshPayload = await server.fullSnapshot(for: freshPayloadID)
    let metadataBeforePublish = await server.fullSnapshot(for: newMetadataID)
    let oldPayloadBeforePublish = await server.fullSnapshot(for: oldPayloadID)
    XCTAssertNotNil(freshPayload)
    XCTAssertNil(metadataBeforePublish)
    XCTAssertNotNil(oldPayloadBeforePublish)

    try await sync.sendOneBatch()

    let afterPublish = try await snapshot(library, namespace)
    XCTAssertTrue(try publication(of: replacementID, in: afterPublish).metadataAccepted)
    let newMetadata = try await serverAttachmentMetadata(newMetadataID, on: server)
    XCTAssertEqual(CloudAttachmentRecordCodec.recordID(newMetadata.payloadIdentity), freshPayloadID)
    let oldPayloadBeforeCleanup = await server.fullSnapshot(for: oldPayloadID)
    XCTAssertNotNil(oldPayloadBeforeCleanup)

    let cleanup = try await sync.sendPendingUntilSettled()

    XCTAssertTrue(cleanup.settled)
    let oldMetadata = await server.fullSnapshot(for: oldMetadataID)
    let oldPayload = await server.fullSnapshot(for: oldPayloadID)
    let remainingPayload = await server.fullSnapshot(for: freshPayloadID)
    XCTAssertNil(oldMetadata)
    XCTAssertNil(oldPayload)
    XCTAssertNotNil(remainingPayload)
  }

  func testPayloadUnknownItemRetriesWithANewOpaquePayloadIdentity() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("payload-race.txt")
    try Data("payload race".utf8).write(to: source)
    let namespace = namespaceValue()
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let update = try await library.perform(
      .add(
        content: "payload unknown race",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    guard case .add(.added(let snipID)) = update.outcome else {
      return XCTFail("Expected a saved snip")
    }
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
    let outbound = try await store.pendingChanges()
    let payloadDraft = try XCTUnwrap(outbound.operations.compactMap { operation -> CloudRecordDraft? in
      guard case .save(let draft) = operation,
        draft.recordType == CloudAttachmentRecordCodec.payloadRecordType
      else { return nil }
      return draft
    }.first)
    let results = outbound.operations.map { operation -> CloudSendItemResult in
      operation.id == payloadDraft.id
        ? .unknownItem(operation.id)
        : .failed(operation.id, .retryable)
    }
    let sent = CloudSentBatch(id: UUID(), items: results, engineState: nil)

    try await store.stage(.sent(sent), outbound: outbound)
    try await store.applyStaged(sent.id)

    let after = try await snapshot(library, namespace)
    let publication = try XCTUnwrap(after.publications.first)
    XCTAssertNotEqual(
      CloudAttachmentRecordCodec.recordID(publication.metadata.payloadIdentity),
      payloadDraft.id
    )
    XCTAssertFalse(publication.payloadAccepted)
    XCTAssertFalse(publication.metadataAccepted)
    let retry = try await store.pendingChanges()
    let replacementPayloadID = CloudAttachmentRecordCodec.recordID(
      publication.metadata.payloadIdentity
    )
    XCTAssertFalse(retry.operations.contains { $0.id == payloadDraft.id })
    XCTAssertTrue(retry.operations.contains { $0.id == replacementPayloadID })
    XCTAssertFalse(retry.operations.contains { operation in
      guard case .save(let draft) = operation else { return false }
      return draft.recordType == CloudAttachmentRecordCodec.metadataRecordType
    })

    let server = FakeCloudServer()
    let transport = FakeCloudRecordTransport(
      server: server,
      namespace: namespace,
      automaticallyFetchedZones: [dataZone]
    )
    let sync = CloudFullSyncCoordinator(
      store: store,
      transport: transport,
      fetchScope: .zones([dataZone])
    )
    try await sync.sendOneBatch()

    let afterPayload = try await snapshot(library, namespace)
    let payloadAccepted = try XCTUnwrap(afterPayload.publications.first)
    XCTAssertTrue(payloadAccepted.payloadAccepted)
    XCTAssertFalse(payloadAccepted.metadataAccepted)
    let metadataBatch = try await store.pendingChanges()
    let metadataDraft = try XCTUnwrap(metadataBatch.operations.compactMap {
      operation -> CloudRecordDraft? in
      guard case .save(let draft) = operation,
        draft.recordType == CloudAttachmentRecordCodec.metadataRecordType
      else { return nil }
      return draft
    }.first)
    XCTAssertEqual(
      metadataDraft.encryptedFields["payloadRecordName"],
      .string(replacementPayloadID.name)
    )

    try await sync.sendOneBatch()
    let settled = try await snapshot(library, namespace)
    XCTAssertTrue(try XCTUnwrap(settled.publications.first).metadataAccepted)
  }
}
