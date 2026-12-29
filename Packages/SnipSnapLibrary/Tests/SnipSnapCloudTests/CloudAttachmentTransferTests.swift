import CloudKit
import CryptoKit
import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

final class CloudAttachmentTransferTests: XCTestCase {
  static let dataZone = CloudZoneID(name: "snips-data", ownerName: "owner")
  static let payloadZone = CloudZoneID(name: "payloads-data", ownerName: "owner")


  /// One client with one snip whose attachments come from local files, enrolled but not synced.
  func makeAttachmentClient(fileNames: [String]) async throws -> AttachmentClient {
    try await enroll(makeLocalAttachmentSeed(names: fileNames))
  }

  func makeAttachmentClient(
    files: [(name: String, bytes: Data)],
    content: String,
    storeName: String = "store"
  ) async throws -> AttachmentClient {
    try await enroll(makeLocalAttachmentSeed(files: files, content: content, storeName: storeName))
  }

  /// Approves the seed's Inbox and snip for sync with a new fake server, before any send.
  func enroll(_ seed: LocalAttachmentSeed) async throws -> AttachmentClient {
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
      cacheRoot: client.cacheRoot,
      namespace: client.namespace,
      server: client.server,
      snipID: client.snipID
    )
  }

  func attachmentClient(
    root: URL,
    storeURL: URL,
    cacheRoot: URL? = nil,
    namespace: CloudSyncNamespace,
    server: FakeCloudServer,
    snipID: UUID
  ) throws -> AttachmentClient {
    attachmentClient(
      root: root,
      storeURL: storeURL,
      cacheRoot: cacheRoot,
      library: try SwiftDataSnipLibrary(storeURL: storeURL, attachmentCacheRootURL: cacheRoot),
      namespace: namespace,
      server: server,
      snipID: snipID
    )
  }

  func attachmentClient(
    root: URL,
    storeURL: URL,
    cacheRoot: URL? = nil,
    library: SwiftDataSnipLibrary,
    namespace: CloudSyncNamespace,
    server: FakeCloudServer,
    snipID: UUID
  ) -> AttachmentClient {
    let store = syncStore(library, namespace)
    let transport = FakeCloudRecordTransport(
      server: server,
      namespace: namespace,
      automaticallyFetchedZones: [Self.dataZone]
    )
    return AttachmentClient(
      root: root,
      storeURL: storeURL,
      cacheRoot: cacheRoot,
      namespace: namespace,
      server: server,
      snipID: snipID,
      library: library,
      store: store,
      transport: transport,
      sync: CloudFullSyncCoordinator(store: store, transport: transport, fetchScope: .zones([Self.dataZone]))
    )
  }

  /// A fake transport to `server` and a coordinator that syncs `store` through it.
  func syncCoordinator(
    _ store: CloudFullSyncPersistence,
    _ namespace: CloudSyncNamespace,
    server: FakeCloudServer
  ) -> (transport: FakeCloudRecordTransport, sync: CloudFullSyncCoordinator) {
    let transport = FakeCloudRecordTransport(
      server: server,
      namespace: namespace,
      automaticallyFetchedZones: [Self.dataZone]
    )
    return (transport, CloudFullSyncCoordinator(store: store, transport: transport, fetchScope: .zones([Self.dataZone])))
  }

  /// The data-zone identity the app gives an attachment's metadata record.
  func metadataIdentity(of attachmentID: UUID) -> CloudTextStorageIdentity {
    CloudTextStorageIdentity(
      zoneName: Self.dataZone.name,
      ownerName: "owner",
      recordName: "a-\(attachmentID.uuidString.lowercased())"
    )
  }

  /// A new opaque payload identity in the payload zone.
  func newPayloadIdentity() -> CloudTextStorageIdentity {
    CloudTextStorageIdentity(
      zoneName: Self.payloadZone.name,
      ownerName: "owner",
      recordName: UUID().uuidString.lowercased()
    )
  }

  /// Sync persistence for this library in the namespace's data and payload zones.
  func syncStore(
    _ library: SwiftDataSnipLibrary,
    _ namespace: CloudSyncNamespace,
    attachmentPolicy: CloudAttachmentCompatibilityPolicy = .openSourceDefault
  ) -> CloudFullSyncPersistence {
    CloudFullSyncPersistence(
      library: library,
      namespace: namespace,
      dataZone: Self.dataZone,
      payloadZone: Self.payloadZone,
      attachmentPolicy: attachmentPolicy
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

  /// Puts the snip back as it was before its attachments changed: delete, then restore it.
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
    try await makeLocalAttachmentSeed(
      files: names.map { (name: "\($0).txt", bytes: Data("\($0) payload".utf8)) }
    )
  }

  /// A new store in a fresh temporary folder, holding one Inbox snip saved from these files.
  func makeLocalAttachmentSeed(
    files: [(name: String, bytes: Data)],
    content: String = "attachment fixture",
    storeName: String = "store"
  ) async throws -> LocalAttachmentSeed {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let sources = try files.map { file in
      let url = root.appendingPathComponent(file.name)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try file.bytes.write(to: url)
      return url
    }
    let storeURL = root.appendingPathComponent(storeName)
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let added = try await library.perform(
      .add(
        content: content,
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
      snipID: try XCTUnwrap(added.snapshot.snips.first?.id, "The fixture must save its snip."),
      saved: added.snapshot
    )
  }

  /// Plans publications for the library's attachments in this namespace's data and payload zones.
  func reconcileAttachments(
    in library: SwiftDataSnipLibrary,
    _ namespace: CloudSyncNamespace
  ) async throws {
    try await library.reconcileCloudAttachments(
      namespaceKey: namespace.namespaceKey,
      metadataZoneName: Self.dataZone.name,
      metadataOwnerName: "owner",
      payloadZoneName: Self.payloadZone.name,
      payloadOwnerName: "owner"
    )
  }

  /// Writes bytes where an asset fetch stages a download.
  func stageDownload(
    _ bytes: Data,
    named name: String,
    in library: SwiftDataSnipLibrary,
    _ namespace: CloudSyncNamespace
  ) async throws -> URL {
    let stagingRoot = try await library.cloudAttachmentStagingRoot(
      namespaceKey: namespace.namespaceKey
    )
    let staged = stagingRoot.appendingPathComponent("\(name)/payload")
    try FileManager.default.createDirectory(
      at: staged.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try bytes.write(to: staged)
    return staged
  }

  /// Installs staged bytes in the cache as the download of this payload.
  func installDownload(
    _ staged: URL,
    bytes: Data,
    attachmentID: UUID,
    payloadIdentity: CloudTextStorageIdentity,
    maximumBytes: Int64 = 1_024,
    in library: SwiftDataSnipLibrary,
    _ namespace: CloudSyncNamespace
  ) async throws -> URL {
    try await library.installCloudAttachmentDownload(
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
      maximumBytes: maximumBytes,
      now: .distantPast
    )
  }

  /// Saves the payload and then the metadata through `transport`, accepting each like a send.
  func publishByHand(
    _ publication: CloudAttachmentPublication,
    through transport: FakeCloudRecordTransport,
    in library: SwiftDataSnipLibrary,
    _ namespace: CloudSyncNamespace
  ) async throws -> (payloadAccepted: CloudAttachmentPublication, metadata: CloudRecordSnapshot) {
    let payload = try await sendAndConfirm(
      CloudAttachmentRecordCodec.payloadDraft(publication), zone: Self.payloadZone, via: transport
    )
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [.payloadAccepted(
        attachmentID: publication.metadata.attachmentID,
        expectedRevision: publication.revision,
        shadowData: payload.shadow.data,
        systemFields: payload.shadow.systemFields
      )]
    )
    let afterPayload = try await snapshot(library, namespace)
    let payloadAccepted = try XCTUnwrap(afterPayload.publications.first)
    let metadata = try await sendAndConfirm(
      CloudAttachmentRecordCodec.metadataDraft(payloadAccepted), zone: Self.dataZone, via: transport
    )
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [.metadataAccepted(
        attachmentID: publication.metadata.attachmentID,
        expectedRevision: payloadAccepted.revision,
        shadowData: metadata.shadow.data,
        systemFields: metadata.shadow.systemFields
      )]
    )
    return (payloadAccepted, metadata)
  }

  private func sendAndConfirm(
    _ draft: CloudRecordDraft,
    zone: CloudZoneID,
    via transport: FakeCloudRecordTransport
  ) async throws -> CloudRecordSnapshot {
    let result = try await transport.send(CloudOutboundBatch(
      operations: [.save(draft)],
      zonesToSave: [zone]
    ))
    let saved: CloudRecordSnapshot? =
      if case .saved(let snapshot) = result.items.first { snapshot } else { nil }
    try await transport.confirmApplied(result.id)
    return try XCTUnwrap(saved, "Expected \(draft.recordType) save")
  }

  /// Every record ID the transport sent, in order, across all its sends.
  func sentRecordIDs(_ transport: FakeCloudRecordTransport) async -> [CloudRecordID] {
    await transport.events().compactMap { event -> [CloudRecordID]? in
      guard case .sent(let ids) = event else { return nil }
      return ids
    }.flatMap { $0 }
  }

  func transferCoordinator(
    _ library: SwiftDataSnipLibrary,
    _ namespace: CloudSyncNamespace,
    transport: any CloudRecordTransport = FakeCloudRecordTransport(server: FakeCloudServer()),
    maximumCacheBytes: Int64 = 1_024,
    now: @escaping @Sendable () -> Date = Date.init
  ) -> CloudAttachmentTransferCoordinator {
    CloudAttachmentTransferCoordinator(
      library: library,
      namespace: namespace,
      payloadZone: Self.payloadZone,
      transport: transport,
      maximumCacheBytes: maximumCacheBytes,
      now: now
    )
  }

  func makePendingAttachmentFixture(
    names: [String]
  ) async throws -> PendingAttachmentFixture {
    let seed = try await makeLocalAttachmentSeed(names: names)
    let store = syncStore(seed.library, seed.namespace)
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
    let contents = [
      (name: "first.txt", bytes: Data("first downloaded attachment".utf8)),
      (name: "second.txt", bytes: Data("second downloaded attachment".utf8)),
    ]
    let seed = try await makeLocalAttachmentSeed(
      files: contents, content: "two attachments", storeName: "sender.store"
    )
    let savedSnip = try XCTUnwrap(seed.saved.snips.first(where: { $0.id == seed.snipID }))
    let snipID = savedSnip.id
    let senderClient = try await enroll(seed)
    let (root, namespace, server) = (seed.root, seed.namespace, senderClient.server)
    let (senderLibrary, sender) = (seed.library, senderClient.sync)
    // The first sync accepts the payloads; the second publishes the metadata that names them.
    try await sender.fetchThenSend()
    try await sender.fetchThenSend()
    let published = try await snapshot(senderLibrary, namespace)
    XCTAssertEqual(published.publications.count, contents.count)
    XCTAssertTrue(published.publications.allSatisfy(\.metadataAccepted))

    let receiverClient = try attachmentClient(
      root: root, storeURL: root.appendingPathComponent("receiver.store"),
      namespace: namespace, server: server, snipID: snipID
    )
    let (receiverLibrary, receiver) = (receiverClient.library, receiverClient.sync)
    try await receiver.fetchRemote()
    let assetFetches = AssetFetchCountingTransport(base: receiverClient.transport)
    let downloads = transferCoordinator(receiverLibrary, namespace, transport: assetFetches)
    let received = try await receiverLibrary.checkedSnapshot(sortedBy: .manual)
    let receivedSnip = try XCTUnwrap(received.snips.first(where: { $0.id == snipID }))
    XCTAssertEqual(receivedSnip.attachments.map(\.id), savedSnip.attachments.map(\.id))
    XCTAssertEqual(receivedSnip.attachments.map(\.fileName), contents.map { $0.name })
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
        fileName: content.name,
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
      receiverStore: receiverClient.store,
      receiver: receiver,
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
      zones: [Self.dataZone, Self.payloadZone]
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
  /// Where downloads go. The apps keep them apart from the attachment root.
  let cacheRoot: URL?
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
  /// The library right after the snip was saved.
  let saved: SnipLibrarySnapshot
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
actor AssetFetchCountingTransport: AssetFetchWrappingTransport {
  let base: any CloudRecordTransport
  private(set) var count = 0

  init(base: any CloudRecordTransport) {
    self.base = base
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

/// Forwards the required `CloudRecordTransport` calls except `fetchAsset` to `base`.
/// Defaulted transport methods keep `CloudRecordTransport`'s defaults.
protocol AssetFetchWrappingTransport: CloudRecordTransport {
  var base: any CloudRecordTransport { get }
}

extension AssetFetchWrappingTransport {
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
}
