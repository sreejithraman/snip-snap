import CloudKit
import CryptoKit
import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

final class CloudAttachmentTransferTests: XCTestCase {

  /// One client with one snip whose attachments come from local files, enrolled but not synced.
  func makeAttachmentClient(fileNames: [String]) async throws -> AttachmentClient {
    let seed = try await makeLocalAttachmentSeed(names: fileNames)
    let client = attachmentClient(
      root: seed.root,
      storeURL: seed.storeURL,
      library: seed.library,
      namespace: seed.namespace,
      server: FakeCloudServer(),
      snipID: seed.snipID
    )
    try await client.store.approveEnrollment(references: [
      CloudEntityReference(kind: .list, domainID: SnipList.inbox.id),
      CloudEntityReference(kind: .snip, domainID: seed.snipID),
    ])
    return client
  }

  /// The same store after a relaunch: a new library, persistence, transport, and coordinator.
  func reopened(_ client: AttachmentClient) throws -> AttachmentClient {
    try attachmentClient(
      root: client.root,
      storeURL: client.storeURL,
      namespace: client.namespace,
      server: client.server,
      snipID: client.snipID
    )
  }

  func attachmentClient(
    root: URL,
    storeURL: URL,
    namespace: CloudSyncNamespace,
    server: FakeCloudServer,
    snipID: UUID
  ) throws -> AttachmentClient {
    attachmentClient(
      root: root,
      storeURL: storeURL,
      library: try SwiftDataSnipLibrary(storeURL: storeURL),
      namespace: namespace,
      server: server,
      snipID: snipID
    )
  }

  func attachmentClient(
    root: URL,
    storeURL: URL,
    library: SwiftDataSnipLibrary,
    namespace: CloudSyncNamespace,
    server: FakeCloudServer,
    snipID: UUID
  ) -> AttachmentClient {
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let store = CloudFullSyncPersistence(
      library: library,
      namespace: namespace,
      dataZone: dataZone,
      payloadZone: CloudZoneID(name: "payload", ownerName: "owner")
    )
    let transport = FakeCloudRecordTransport(
      server: server,
      namespace: namespace,
      automaticallyFetchedZones: [dataZone]
    )
    return AttachmentClient(
      root: root,
      storeURL: storeURL,
      namespace: namespace,
      server: server,
      snipID: snipID,
      library: library,
      store: store,
      transport: transport,
      sync: CloudFullSyncCoordinator(store: store, transport: transport, fetchScope: .zones([dataZone]))
    )
  }

  /// Edits the snip so it keeps only these attachments, in this order, as the editor does.
  func keepAttachments(
    _ attachmentIDs: [UUID],
    ofSnip snipID: UUID,
    in library: SwiftDataSnipLibrary
  ) async throws {
    let local = try await library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first(where: { $0.id == snipID }), "The snip must exist.")
    _ = try await library.perform(
      .editAttachments(
        snipID: snipID,
        content: snip.content,
        edits: attachmentIDs.map { SnipAttachmentEdit.existing(attachmentID: $0) },
        expectedUpdatedAt: snip.updatedAt,
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )
  }

  /// Puts the snip back as it was before its attachments changed: delete, then the undo's restore.
  func restoreSnip(_ snip: Snip, in library: SwiftDataSnipLibrary) async throws {
    let current = try await library.checkedSnapshot(sortedBy: .manual)
    XCTAssertTrue(current.snips.contains { $0.id == snip.id }, "The snip must exist.")
    _ = try await library.perform(.delete(ids: [snip.id]), sortedBy: .manual)
    _ = try await library.perform(.restore(snips: [snip]), sortedBy: .manual)
  }

  func editText(
    ofSnip snipID: UUID,
    to content: String,
    in library: SwiftDataSnipLibrary
  ) async throws {
    _ = try await library.perform(
      .update(
        id: snipID,
        content: content,
        attachmentURLs: nil,
        expectedUpdatedAt: nil,
        now: Date(timeIntervalSince1970: 4)
      ),
      sortedBy: .manual
    )
  }

  func snapshot(
    _ library: SwiftDataSnipLibrary,
    _ namespace: CloudSyncNamespace
  ) async throws -> CloudAttachmentStorageSnapshot {
    try await library.cloudAttachmentStorageSnapshot(namespaceKey: namespace.namespaceKey)
  }

  /// A metadata shadow that decodes like one CloudKit returned, so planned deletes keep it.
  func metadataShadow(_ identity: CloudTextStorageIdentity) throws -> CloudRecordShadow {
    try CloudRecordShadow.archive(CKRecord(
      recordType: CloudAttachmentRecordCodec.metadataRecordType,
      recordID: CloudKitRecordMapper.recordID(for: CloudAttachmentRecordCodec.recordID(identity))
    ))
  }

  /// A payload shadow that decodes like one CloudKit returned, so its cleanup's delete keeps it.
  func payloadShadow(_ identity: CloudTextStorageIdentity) throws -> CloudRecordShadow {
    try CloudRecordShadow.archive(CKRecord(
      recordType: CloudAttachmentRecordCodec.payloadRecordType,
      recordID: CloudKitRecordMapper.recordID(for: CloudAttachmentRecordCodec.recordID(identity))
    ))
  }

  /// Publishes two local-source attachments, removes the one at position 0, and plans the
  /// batch that deletes its metadata while the other moves to position 0 with metadata pending.
  func makeRemovedPublishedAttachmentFixture() async throws -> (
    fixture: PendingAttachmentFixture,
    removed: CloudAttachmentPublication,
    remaining: CloudAttachmentPublication
  ) {
    let fixture = try await makePendingAttachmentFixture(names: ["removed", "remaining"])
    let pending = try await snapshot(fixture.library, fixture.namespace)
    var acceptPayloads: [CloudAttachmentTransition] = []
    for publication in pending.publications {
      let shadow = try payloadShadow(publication.metadata.payloadIdentity)
      acceptPayloads.append(.payloadAccepted(
        attachmentID: publication.metadata.attachmentID,
        expectedRevision: publication.revision,
        shadowData: shadow.data,
        systemFields: shadow.systemFields
      ))
    }
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: acceptPayloads
    )
    let payloadsAccepted = try await snapshot(fixture.library, fixture.namespace)
    var acceptMetadata: [CloudAttachmentTransition] = []
    for publication in payloadsAccepted.publications {
      let shadow = try metadataShadow(publication.metadataIdentity)
      acceptMetadata.append(.metadataAccepted(
        attachmentID: publication.metadata.attachmentID,
        expectedRevision: publication.revision,
        shadowData: shadow.data,
        systemFields: shadow.systemFields
      ))
    }
    try await fixture.library.commitCloudAttachmentTransitions(
      namespaceKey: fixture.namespace.namespaceKey,
      transitions: acceptMetadata
    )
    let published = try await snapshot(fixture.library, fixture.namespace)
    XCTAssertTrue(published.publications.allSatisfy(\.metadataAccepted))
    let removedPublished = try XCTUnwrap(published.publications.first(where: {
      $0.metadata.fileName == "removed.txt"
    }))
    let remainingPublished = try XCTUnwrap(published.publications.first(where: {
      $0.metadata.fileName == "remaining.txt"
    }))
    XCTAssertEqual(removedPublished.metadata.position, 0)
    XCTAssertEqual(remainingPublished.metadata.position, 1)
    let local = try await fixture.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first(where: {
      $0.id == remainingPublished.metadata.snipID
    }))
    _ = try await fixture.library.perform(
      .editAttachments(
        snipID: snip.id,
        content: snip.content,
        edits: [.existing(attachmentID: remainingPublished.metadata.attachmentID)],
        expectedUpdatedAt: snip.updatedAt,
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )
    let sent = try await fixture.store.pendingChanges()
    XCTAssertTrue(sent.operations.contains(where: {
      $0.id == CloudAttachmentRecordCodec.recordID(removedPublished.metadataIdentity)
    }))
    XCTAssertTrue(sent.operations.contains(where: {
      $0.id == CloudAttachmentRecordCodec.recordID(remainingPublished.metadataIdentity)
    }))
    let planned = try await snapshot(fixture.library, fixture.namespace)
    let removed = try XCTUnwrap(planned.publications.first(where: {
      $0.metadata.attachmentID == removedPublished.metadata.attachmentID
    }))
    let remaining = try XCTUnwrap(planned.publications.first(where: {
      $0.metadata.attachmentID == remainingPublished.metadata.attachmentID
    }))
    XCTAssertFalse(removed.isLocallyPresent)
    XCTAssertTrue(remaining.isLocallyPresent)
    XCTAssertEqual(remaining.metadata.position, 0)
    XCTAssertFalse(remaining.metadataAccepted)
    return (fixture, removed, remaining)
  }

  func makeLocalAttachmentSeed(names: [String]) async throws -> LocalAttachmentSeed {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let sources = try names.map { name in
      let url = root.appendingPathComponent("\(name).txt")
      try Data("\(name) payload".utf8).write(to: url)
      return url
    }
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let added = try await library.perform(
      .add(
        content: "attachment fixture",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: sources,
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    return LocalAttachmentSeed(
      root: root,
      storeURL: storeURL,
      library: library,
      namespace: namespaceValue(),
      snipID: try XCTUnwrap(added.snapshot.snips.first?.id, "The fixture must save its snip.")
    )
  }

  func makePendingAttachmentFixture(
    names: [String]
  ) async throws -> PendingAttachmentFixture {
    let seed = try await makeLocalAttachmentSeed(names: names)
    let store = CloudFullSyncPersistence(
      library: seed.library,
      namespace: seed.namespace,
      dataZone: CloudZoneID(name: "data", ownerName: "owner"),
      payloadZone: CloudZoneID(name: "payload", ownerName: "owner")
    )
    _ = try await store.pendingChanges()
    return PendingAttachmentFixture(
      root: seed.root,
      library: seed.library,
      namespace: seed.namespace,
      store: store
    )
  }

  /// Client 1 publishes one snip with two attachments from its local files. Client 2 fetches
  /// the snip, so both of its copies are remote-only, and downloads both into its cache.
  func makeDownloadedAttachmentPair() async throws -> DownloadedAttachmentPair {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let namespace = namespaceValue()
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    let server = FakeCloudServer()
    let contents = [
      (fileName: "first.txt", bytes: Data("first downloaded attachment".utf8)),
      (fileName: "second.txt", bytes: Data("second downloaded attachment".utf8)),
    ]
    let sources = try contents.map { content in
      let url = root.appendingPathComponent(content.fileName)
      try content.bytes.write(to: url)
      return url
    }
    let senderLibrary = try SwiftDataSnipLibrary(
      storeURL: root.appendingPathComponent("sender.store")
    )
    _ = try await senderLibrary.perform(
      .add(
        content: "two attachments",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: sources,
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    let added = try await senderLibrary.checkedSnapshot(sortedBy: .manual)
    let savedSnip = try XCTUnwrap(added.snips.first(where: { $0.content == "two attachments" }))
    let snipID = savedSnip.id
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
    // The first sync accepts the payloads; the second publishes the metadata that names them.
    try await sender.fetchThenSend()
    try await sender.fetchThenSend()
    let published = try await snapshot(senderLibrary, namespace)
    XCTAssertEqual(published.publications.count, contents.count)
    XCTAssertTrue(published.publications.allSatisfy(\.metadataAccepted))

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
    let assetFetches = AssetFetchCountingTransport(base: receiverTransport)
    let downloads = CloudAttachmentTransferCoordinator(
      library: receiverLibrary,
      namespace: namespace,
      payloadZone: payloadZone,
      transport: assetFetches,
      maximumCacheBytes: 1_024
    )
    let received = try await receiverLibrary.checkedSnapshot(sortedBy: .manual)
    let receivedSnip = try XCTUnwrap(received.snips.first(where: { $0.id == snipID }))
    XCTAssertEqual(receivedSnip.attachments.map(\.id), savedSnip.attachments.map(\.id))
    XCTAssertEqual(receivedSnip.attachments.map(\.fileName), contents.map { $0.fileName })
    let receivedStorage = try await snapshot(receiverLibrary, namespace)
    var attachments: [DownloadedPairAttachment] = []
    for (attachment, content) in zip(receivedSnip.attachments, contents) {
      let remote = try publication(of: attachment.id, in: receivedStorage)
      let original = try publication(of: attachment.id, in: published)
      XCTAssertTrue(remote.metadataAccepted)
      XCTAssertNil(remote.localSourceURL)
      XCTAssertEqual(remote.metadataIdentity, original.metadataIdentity)
      XCTAssertEqual(remote.metadata.payloadIdentity, original.metadata.payloadIdentity)
      let cachedURL = try await downloads.download(attachmentID: attachment.id)
      XCTAssertEqual(try Data(contentsOf: cachedURL), content.bytes)
      attachments.append(DownloadedPairAttachment(
        id: attachment.id,
        fileName: content.fileName,
        bytes: content.bytes,
        metadataIdentity: original.metadataIdentity,
        payloadIdentity: original.metadata.payloadIdentity,
        cachedURL: cachedURL
      ))
    }
    let first = try XCTUnwrap(attachments.first)
    let second = try XCTUnwrap(attachments.last)
    return DownloadedAttachmentPair(
      root: root,
      namespace: namespace,
      server: server,
      snipID: snipID,
      first: first,
      second: second,
      senderLibrary: senderLibrary,
      sender: sender,
      receiverLibrary: receiverLibrary,
      receiverStore: receiverStore,
      receiver: receiver,
      receiverTransport: receiverTransport,
      downloads: downloads,
      assetFetches: assetFetches
    )
  }

  /// Edits client 2's snip so it keeps only these attachments, in this order.
  func editDownloadedAttachments(
    _ pair: DownloadedAttachmentPair,
    keeping attachmentIDs: [UUID]
  ) async throws {
    try await keepAttachments(attachmentIDs, ofSnip: pair.snipID, in: pair.receiverLibrary)
  }

  func publication(
    of attachmentID: UUID,
    in storage: CloudAttachmentStorageSnapshot
  ) throws -> CloudAttachmentPublication {
    try XCTUnwrap(storage.publications.first(where: { $0.metadata.attachmentID == attachmentID }))
  }

  func namespaceValue() -> CloudSyncNamespace {
    CloudSyncNamespace(
      cloudScope: "private",
      accountLineage: "account",
      generation: UUID(),
      zones: [
        CloudZoneID(name: "data", ownerName: "owner"),
        CloudZoneID(name: "payload", ownerName: "owner"),
      ]
    )
  }

  func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudAttachmentTransferTests-\(UUID().uuidString)", isDirectory: true)
  }

  func serverAttachmentMetadata(
    _ id: CloudRecordID,
    on server: FakeCloudServer
  ) async throws -> CloudAttachmentMetadataValue {
    let record = await server.fullSnapshot(for: id)
    return try CloudAttachmentRecordCodec.metadata(from: XCTUnwrap(record))
  }
}

struct AttachmentClient {
  let root: URL
  let storeURL: URL
  let namespace: CloudSyncNamespace
  let server: FakeCloudServer
  let snipID: UUID
  let library: SwiftDataSnipLibrary
  let store: CloudFullSyncPersistence
  let transport: FakeCloudRecordTransport
  let sync: CloudFullSyncCoordinator
}

struct LocalAttachmentSeed {
  let root: URL
  let storeURL: URL
  let library: SwiftDataSnipLibrary
  let namespace: CloudSyncNamespace
  let snipID: UUID
}

struct PendingAttachmentFixture {
  let root: URL
  let library: SwiftDataSnipLibrary
  let namespace: CloudSyncNamespace
  let store: CloudFullSyncPersistence
}

struct DownloadedAttachmentPair {
  let root: URL
  let namespace: CloudSyncNamespace
  let server: FakeCloudServer
  let snipID: UUID
  /// Published at position 0.
  let first: DownloadedPairAttachment
  /// Published at position 1.
  let second: DownloadedPairAttachment
  /// Client 1, which published from its local files.
  let senderLibrary: SwiftDataSnipLibrary
  let sender: CloudFullSyncCoordinator
  /// Client 2, which only fetched and downloaded.
  let receiverLibrary: SwiftDataSnipLibrary
  let receiverStore: CloudFullSyncPersistence
  let receiver: CloudFullSyncCoordinator
  let receiverTransport: FakeCloudRecordTransport
  let downloads: CloudAttachmentTransferCoordinator
  let assetFetches: AssetFetchCountingTransport
}

struct DownloadedPairAttachment {
  let id: UUID
  let fileName: String
  let bytes: Data
  let metadataIdentity: CloudTextStorageIdentity
  let payloadIdentity: CloudTextStorageIdentity
  /// Where client 2's cache installed the download.
  let cachedURL: URL
}

/// Counts payload fetches, so a test can tell an open served from the cache from a download.
actor AssetFetchCountingTransport: CloudRecordTransport {
  private let base: any CloudRecordTransport
  private(set) var count = 0

  init(base: any CloudRecordTransport) {
    self.base = base
  }

  func start(state: CloudEngineStateEnvelope?) async throws {
    try await base.start(state: state)
  }

  func fetch(scope: CloudFetchScope) async throws -> CloudFetchedBatch {
    try await base.fetch(scope: scope)
  }

  func send(_ batch: CloudOutboundBatch) async throws -> CloudSentBatch {
    try await base.send(batch)
  }

  func confirmApplied(_ batchID: UUID) async throws {
    try await base.confirmApplied(batchID)
  }

  func fetchRecord(
    _ id: CloudRecordID,
    fields: Set<String>
  ) async throws -> CloudRecordSnapshot? {
    try await base.fetchRecord(id, fields: fields)
  }

  func fetchAsset(
    _ id: CloudRecordID,
    field: String,
    destination: CloudAssetDestination
  ) async throws -> CloudAssetReceipt? {
    count += 1
    return try await base.fetchAsset(id, field: field, destination: destination)
  }
}
