import CryptoKit
import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudAttachmentTransferTests {
  func testTwentyFiveMiBDownloadVerifiesHashRetriesInterruptionAndUsesBoundedCache() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("payload.txt")
    let bytes = Data(
      repeating: 0xA5,
      count: Int(SnipSnapCloudAttachmentLimits.maximumFileBytes)
    )
    let expectedSHA256 = Data(SHA256.hash(data: bytes))
    try bytes.write(to: source)
    let storeURL = root.appendingPathComponent("store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let namespace = namespaceValue()
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    _ = try await library.perform(
      .add(
        content: "file",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ), sortedBy: .manual
    )
    try await library.reconcileCloudAttachments(
      namespaceKey: namespace.namespaceKey,
      metadataZoneName: dataZone.name,
      metadataOwnerName: dataZone.ownerName,
      payloadZoneName: payloadZone.name,
      payloadOwnerName: payloadZone.ownerName
    )
    let initialSnapshot = try await snapshot(library, namespace)
    let initial = try XCTUnwrap(initialSnapshot.publications.first)
    XCTAssertEqual(initial.metadata.byteCount, SnipSnapCloudAttachmentLimits.maximumFileBytes)
    XCTAssertEqual(initial.metadata.sha256, expectedSHA256)
    let server = FakeCloudServer()
    let transport = FakeCloudRecordTransport(server: server, namespace: namespace)
    let payloadResult = try await transport.send(CloudOutboundBatch(
      operations: [.save(try CloudAttachmentRecordCodec.payloadDraft(initial))],
      zonesToSave: [payloadZone]
    ))
    guard case .saved(let payloadSnapshot) = try XCTUnwrap(payloadResult.items.first) else {
      return XCTFail("Expected payload save")
    }
    try await transport.confirmApplied(payloadResult.id)
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [.payloadAccepted(
        attachmentID: initial.metadata.attachmentID,
        expectedRevision: initial.revision,
        shadowData: payloadSnapshot.shadow.data,
        systemFields: payloadSnapshot.shadow.systemFields
      )]
    )
    let acceptedSnapshot = try await snapshot(library, namespace)
    let payloadAccepted = try XCTUnwrap(acceptedSnapshot.publications.first)
    let metadataResult = try await transport.send(CloudOutboundBatch(
      operations: [.save(try CloudAttachmentRecordCodec.metadataDraft(payloadAccepted))],
      zonesToSave: [dataZone]
    ))
    guard case .saved(let metadataSnapshot) = try XCTUnwrap(metadataResult.items.first) else {
      return XCTFail("Expected metadata save")
    }
    try await transport.confirmApplied(metadataResult.id)
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [.metadataAccepted(
        attachmentID: initial.metadata.attachmentID,
        expectedRevision: payloadAccepted.revision,
        shadowData: metadataSnapshot.shadow.data,
        systemFields: metadataSnapshot.shadow.systemFields
      )]
    )

    let receiverLibrary = try SwiftDataSnipLibrary(
      storeURL: root.appendingPathComponent("receiver.store")
    )
    let receiverStore = CloudFullSyncPersistence(
      library: receiverLibrary,
      namespace: namespace,
      dataZone: dataZone,
      payloadZone: payloadZone
    )
    let receiver = CloudFullSyncCoordinator(
      store: receiverStore,
      transport: FakeCloudRecordTransport(
        server: server,
        namespace: namespace,
        automaticallyFetchedZones: [dataZone]
      ),
      fetchScope: .zones([dataZone])
    )
    try await receiver.fetchRemote()
    let downloads = CloudAttachmentTransferCoordinator(
      library: receiverLibrary,
      namespace: namespace,
      payloadZone: payloadZone,
      transport: transport,
      maximumCacheBytes: SnipSnapCloudAttachmentLimits.maximumFileBytes,
      now: { Date(timeIntervalSince1970: 10) }
    )
    let invalidReceiptDownloads = CloudAttachmentTransferCoordinator(
      library: receiverLibrary,
      namespace: namespace,
      payloadZone: payloadZone,
      transport: MismatchedAssetReceiptTransport(base: transport),
      maximumCacheBytes: SnipSnapCloudAttachmentLimits.maximumFileBytes
    )
    do {
      _ = try await invalidReceiptDownloads.download(
        attachmentID: initial.metadata.attachmentID
      )
      XCTFail("A mismatched asset receipt must not be installed.")
    } catch {
      XCTAssertEqual(error as? CloudAttachmentStorageError, .invalidMetadata)
    }
    let invalidReceiptStagingRoot = try await receiverLibrary.cloudAttachmentStagingRoot(
      namespaceKey: namespace.namespaceKey
    )
    let stagedFiles = FileManager.default.enumerator(
      at: invalidReceiptStagingRoot,
      includingPropertiesForKeys: [.isRegularFileKey]
    )?.compactMap { item -> URL? in
      guard let url = item as? URL,
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
      else { return nil }
      return url
    } ?? []
    XCTAssertTrue(stagedFiles.isEmpty)
    let outsideReceiptFile = root.appendingPathComponent("outside-receipt.txt")
    try bytes.write(to: outsideReceiptFile)
    let outsideReceiptDownloads = CloudAttachmentTransferCoordinator(
      library: receiverLibrary,
      namespace: namespace,
      payloadZone: payloadZone,
      transport: OutsideAssetReceiptTransport(fileURL: outsideReceiptFile),
      maximumCacheBytes: SnipSnapCloudAttachmentLimits.maximumFileBytes
    )
    do {
      _ = try await outsideReceiptDownloads.download(
        attachmentID: initial.metadata.attachmentID
      )
      XCTFail("A receipt outside staging must not be installed.")
    } catch {}
    XCTAssertEqual(try Data(contentsOf: outsideReceiptFile), bytes)
    enum InjectedLocalStorageFailure: Error { case full }
    let failingLibrary = try SwiftDataSnipLibrary(
      storeURL: root.appendingPathComponent("receiver.store"),
      afterMutationBeforeSave: { throw InjectedLocalStorageFailure.full }
    )
    let failingDownloads = CloudAttachmentTransferCoordinator(
      library: failingLibrary,
      namespace: namespace,
      payloadZone: payloadZone,
      transport: transport,
      maximumCacheBytes: SnipSnapCloudAttachmentLimits.maximumFileBytes
    )
    do {
      _ = try await failingDownloads.download(attachmentID: initial.metadata.attachmentID)
      XCTFail("A local storage failure must not publish an untracked cache file.")
    } catch is InjectedLocalStorageFailure {}
    let afterLocalFailure = try await snapshot(receiverLibrary, namespace)
    XCTAssertTrue(afterLocalFailure.cacheEntries.isEmpty)
    XCTAssertTrue(afterLocalFailure.publications.first?.metadataAccepted == true)
    await transport.failNextAssetFetch()
    do {
      _ = try await downloads.download(attachmentID: initial.metadata.attachmentID)
      XCTFail("An interrupted direct fetch should fail without hiding the remote metadata.")
    } catch {
      XCTAssertEqual(error as? FakeCloudError, .injectedAssetFailure)
    }
    let afterInterruption = try await snapshot(receiverLibrary, namespace)
    XCTAssertEqual(afterInterruption.publications.count, 1)
    XCTAssertTrue(afterInterruption.cacheEntries.isEmpty)
    let downloaded = try await downloads.download(attachmentID: initial.metadata.attachmentID)
    XCTAssertEqual(try Data(contentsOf: downloaded), bytes)
    let filesRoot = downloaded.deletingLastPathComponent().deletingLastPathComponent()
    let orphan = filesRoot.appendingPathComponent("orphan/file", isDirectory: false)
    try FileManager.default.createDirectory(
      at: orphan.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try Data("orphan".utf8).write(to: orphan)
    let stagingRoot = try await receiverLibrary.cloudAttachmentStagingRoot(
      namespaceKey: namespace.namespaceKey
    )
    let interrupted = stagingRoot.appendingPathComponent("interrupted/payload")
    try FileManager.default.createDirectory(
      at: interrupted.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try Data("partial".utf8).write(to: interrupted)
    let reopenedDownloads = CloudAttachmentTransferCoordinator(
      library: receiverLibrary,
      namespace: namespace,
      payloadZone: payloadZone,
      transport: transport,
      maximumCacheBytes: SnipSnapCloudAttachmentLimits.maximumFileBytes,
      now: { Date(timeIntervalSince1970: 11) }
    )
    _ = try await reopenedDownloads.downloadedURL(attachmentID: initial.metadata.attachmentID)
    XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: interrupted.path))
    for use in [
      SyncedAttachmentUse.preview,
      .open,
      .copy,
      .export,
    ] {
      let prepared = try await downloads.prepare(
        attachmentID: initial.metadata.attachmentID,
        for: use
      )
      XCTAssertEqual(prepared, downloaded)
    }
    let cached = try await downloads.downloadedURL(attachmentID: initial.metadata.attachmentID)
    XCTAssertEqual(cached, downloaded)
    let outsideCache = root.appendingPathComponent("outside-cache.txt")
    try bytes.write(to: outsideCache)
    try FileManager.default.removeItem(at: downloaded)
    try FileManager.default.createSymbolicLink(at: downloaded, withDestinationURL: outsideCache)
    let rejectedSymlink = try await downloads.downloadedURL(
      attachmentID: initial.metadata.attachmentID
    )
    XCTAssertNil(rejectedSymlink)
    XCTAssertEqual(try Data(contentsOf: outsideCache), bytes)
    let redownloaded = try await downloads.download(attachmentID: initial.metadata.attachmentID)
    let replacementBytes = Data("replacement from another client".utf8)
    let replacementSource = root.appendingPathComponent("remote-replacement.txt")
    try replacementBytes.write(to: replacementSource)
    let replacementPayloadIdentity = CloudTextStorageIdentity(
      zoneName: payloadZone.name,
      ownerName: payloadZone.ownerName,
      recordName: UUID().uuidString.lowercased()
    )
    let replacementMetadata = CloudAttachmentMetadataValue(
      attachmentID: initial.metadata.attachmentID,
      snipID: initial.metadata.snipID,
      position: initial.metadata.position,
      fileName: "remote-replacement.txt",
      contentType: "text/plain",
      byteCount: Int64(replacementBytes.count),
      sha256: Data(SHA256.hash(data: replacementBytes)),
      payloadIdentity: replacementPayloadIdentity
    )
    let replacementPublication = CloudAttachmentPublication(
      metadata: replacementMetadata,
      metadataIdentity: initial.metadataIdentity,
      sourceURL: replacementSource,
      payloadAccepted: false,
      payloadShadowData: nil,
      metadataAccepted: true,
      metadataShadowData: metadataSnapshot.shadow.data,
      revision: 0
    )
    let otherClient = FakeCloudRecordTransport(server: server, namespace: namespace)
    let replacementPayloadResult = try await otherClient.send(CloudOutboundBatch(
      operations: [.save(try CloudAttachmentRecordCodec.payloadDraft(replacementPublication))]
    ))
    try await otherClient.confirmApplied(replacementPayloadResult.id)
    let replacementMetadataResult = try await otherClient.send(CloudOutboundBatch(
      operations: [.save(try CloudAttachmentRecordCodec.metadataDraft(replacementPublication))]
    ))
    try await otherClient.confirmApplied(replacementMetadataResult.id)
    try await receiver.fetchRemote()
    XCTAssertFalse(FileManager.default.fileExists(atPath: redownloaded.path))
    let invalidatedDownload = try await downloads.downloadedURL(
      attachmentID: initial.metadata.attachmentID
    )
    XCTAssertNil(invalidatedDownload)
    let replacementDownload = try await downloads.download(
      attachmentID: initial.metadata.attachmentID
    )
    XCTAssertEqual(try Data(contentsOf: replacementDownload), replacementBytes)
    try FileManager.default.createDirectory(
      at: orphan.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try Data("orphan again".utf8).write(to: orphan)
    try await downloads.clearDownloads()
    XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    let cleared = try await downloads.downloadedURL(attachmentID: initial.metadata.attachmentID)
    XCTAssertNil(cleared)
    let afterClear = try await snapshot(receiverLibrary, namespace)
    XCTAssertEqual(afterClear.publications.count, 1)
    XCTAssertTrue(afterClear.publications[0].metadataAccepted)
  }

  func testCacheInstallRejectsOversizeAndCleansStagedFile() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source.txt")
    let bytes = Data("too large for this cache".utf8)
    try bytes.write(to: source)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    _ = try await library.perform(
      .add(
        content: "oversize",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    let namespace = namespaceValue()
    try await library.reconcileCloudAttachments(
      namespaceKey: namespace.namespaceKey,
      metadataZoneName: "data",
      metadataOwnerName: "owner",
      payloadZoneName: "payload",
      payloadOwnerName: "owner"
    )
    let stored = try await snapshot(library, namespace)
    let publication = try XCTUnwrap(stored.publications.first)
    let stagingRoot = try await library.cloudAttachmentStagingRoot(
      namespaceKey: namespace.namespaceKey
    )
    let staged = stagingRoot.appendingPathComponent("oversize/payload")
    try FileManager.default.createDirectory(
      at: staged.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try bytes.write(to: staged)

    do {
      _ = try await library.installCloudAttachmentDownload(
        namespaceKey: namespace.namespaceKey,
        attachmentID: publication.metadata.attachmentID,
        expectedPayloadIdentity: publication.metadata.payloadIdentity,
        expectedField: CloudAttachmentRecordCodec.assetField,
        download: CloudAttachmentCacheDownload(
          payloadIdentity: publication.metadata.payloadIdentity,
          field: CloudAttachmentRecordCodec.assetField,
          fileURL: staged,
          byteCount: Int64(bytes.count),
          sha256: Data(SHA256.hash(data: bytes))
        ),
        maximumBytes: Int64(bytes.count - 1),
        now: .distantPast
      )
      XCTFail("An oversize file must not enter the cache.")
    } catch {
      XCTAssertEqual(error as? CloudAttachmentStorageError, .sizeMismatch)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
  }

  func testCacheInstallRejectsPayloadReplacedDuringDownload() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source.txt")
    let oldBytes = Data("old payload".utf8)
    try oldBytes.write(to: source)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    _ = try await library.perform(
      .add(
        content: "race",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    let namespace = namespaceValue()
    try await library.reconcileCloudAttachments(
      namespaceKey: namespace.namespaceKey,
      metadataZoneName: "data",
      metadataOwnerName: "owner",
      payloadZoneName: "payload",
      payloadOwnerName: "owner"
    )
    let before = try await snapshot(library, namespace)
    let publication = try XCTUnwrap(before.publications.first)
    let stagingRoot = try await library.cloudAttachmentStagingRoot(
      namespaceKey: namespace.namespaceKey
    )
    let staged = stagingRoot.appendingPathComponent("race/payload")
    try FileManager.default.createDirectory(
      at: staged.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try oldBytes.write(to: staged)
    let replacementBytes = Data("new payload".utf8)
    let replacement = CloudAttachmentMetadataValue(
      attachmentID: publication.metadata.attachmentID,
      snipID: publication.metadata.snipID,
      position: publication.metadata.position,
      fileName: publication.metadata.fileName,
      contentType: publication.metadata.contentType,
      byteCount: Int64(replacementBytes.count),
      sha256: Data(SHA256.hash(data: replacementBytes)),
      payloadIdentity: CloudTextStorageIdentity(
        zoneName: "payload",
        ownerName: "owner",
        recordName: UUID().uuidString.lowercased()
      )
    )
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [.remoteMetadataAccepted(
        metadata: replacement,
        metadataIdentity: publication.metadataIdentity,
        shadowData: Data(),
        systemFields: Data()
      )]
    )

    do {
      _ = try await library.installCloudAttachmentDownload(
        namespaceKey: namespace.namespaceKey,
        attachmentID: publication.metadata.attachmentID,
        expectedPayloadIdentity: publication.metadata.payloadIdentity,
        expectedField: CloudAttachmentRecordCodec.assetField,
        download: CloudAttachmentCacheDownload(
          payloadIdentity: publication.metadata.payloadIdentity,
          field: CloudAttachmentRecordCodec.assetField,
          fileURL: staged,
          byteCount: Int64(oldBytes.count),
          sha256: Data(SHA256.hash(data: oldBytes))
        ),
        maximumBytes: 1_024,
        now: .distantPast
      )
      XCTFail("A replaced payload must not enter the cache.")
    } catch {
      XCTAssertEqual(error as? CloudAttachmentStorageError, .staleTransition)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
  }

  func testTouchRemovesCachedFileWhenPublicationIsNotAvailable() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source.txt")
    let bytes = Data("not published yet".utf8)
    try bytes.write(to: source)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    _ = try await library.perform(
      .add(
        content: "waiting",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    let namespace = namespaceValue()
    try await library.reconcileCloudAttachments(
      namespaceKey: namespace.namespaceKey,
      metadataZoneName: "data",
      metadataOwnerName: "owner",
      payloadZoneName: "payload",
      payloadOwnerName: "owner"
    )
    let stored = try await snapshot(library, namespace)
    let publication = try XCTUnwrap(stored.publications.first)
    let stagingRoot = try await library.cloudAttachmentStagingRoot(
      namespaceKey: namespace.namespaceKey
    )
    let staged = stagingRoot.appendingPathComponent("unavailable/payload")
    try FileManager.default.createDirectory(
      at: staged.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try bytes.write(to: staged)
    let cached = try await library.installCloudAttachmentDownload(
      namespaceKey: namespace.namespaceKey,
      attachmentID: publication.metadata.attachmentID,
      expectedPayloadIdentity: publication.metadata.payloadIdentity,
      expectedField: CloudAttachmentRecordCodec.assetField,
      download: CloudAttachmentCacheDownload(
        payloadIdentity: publication.metadata.payloadIdentity,
        field: CloudAttachmentRecordCodec.assetField,
        fileURL: staged,
        byteCount: Int64(bytes.count),
        sha256: Data(SHA256.hash(data: bytes))
      ),
      maximumBytes: 1_024,
      now: .distantPast
    )
    XCTAssertTrue(FileManager.default.fileExists(atPath: cached.path))

    let unavailable = try await library.touchCloudAttachmentCache(
      namespaceKey: namespace.namespaceKey,
      attachmentID: publication.metadata.attachmentID,
      now: Date(timeIntervalSince1970: 1)
    )

    XCTAssertNil(unavailable)
    XCTAssertFalse(FileManager.default.fileExists(atPath: cached.path))
  }

  func testTouchRejectsSameSizeCachedFileWithChangedBytes() async throws {
    let fixture = try await makeAvailableCacheFixture(named: "touch-corrupt")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try Data(repeating: 0xEE, count: fixture.bytes.count).write(to: fixture.cachedURL)

    let available = try await fixture.library.touchCloudAttachmentCache(
      namespaceKey: fixture.namespace.namespaceKey,
      attachmentID: fixture.attachmentID,
      now: Date(timeIntervalSince1970: 2)
    )

    XCTAssertNil(available)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cachedURL.path))
  }

  func testSweepRejectsSameSizeCachedFileWithChangedBytes() async throws {
    let fixture = try await makeAvailableCacheFixture(named: "sweep-corrupt")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try Data(repeating: 0xDD, count: fixture.bytes.count).write(to: fixture.cachedURL)

    try await fixture.library.sweepCloudAttachmentCache(
      namespaceKey: fixture.namespace.namespaceKey,
      maximumBytes: 1_024
    )

    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.cachedURL.path))
    let stored = try await snapshot(fixture.library, fixture.namespace)
    XCTAssertTrue(stored.cacheEntries.isEmpty)
  }

  func testPreparedLocalSourceRejectsBytesChangedAfterPublicationWasPrepared() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source.txt")
    try Data("original".utf8).write(to: source)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    _ = try await library.perform(
      .add(
        content: "local source",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    let namespace = namespaceValue()
    try await library.reconcileCloudAttachments(
      namespaceKey: namespace.namespaceKey,
      metadataZoneName: "data",
      metadataOwnerName: "owner",
      payloadZoneName: "payload",
      payloadOwnerName: "owner"
    )
    let stored = try await snapshot(library, namespace)
    let publication = try XCTUnwrap(stored.publications.first)
    let localURL = try XCTUnwrap(publication.localSourceURL)
    try Data("tampered".utf8).write(to: localURL)
    let coordinator = CloudAttachmentTransferCoordinator(
      library: library,
      namespace: namespace,
      payloadZone: CloudZoneID(name: "payload", ownerName: "owner"),
      transport: FakeCloudRecordTransport(server: FakeCloudServer()),
      maximumCacheBytes: 1024
    )

    do {
      _ = try await coordinator.prepare(
        attachmentID: publication.metadata.attachmentID,
        for: .preview
      )
      XCTFail("A changed local source must not be used.")
    } catch {
      XCTAssertEqual(error as? CloudAttachmentStorageError, .hashMismatch)
    }
  }

  func testDeletedPreparedLocalSourceDownloadsAcceptedCloudPayload() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source.txt")
    let bytes = Data("remote fallback".utf8)
    try bytes.write(to: source)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    _ = try await library.perform(
      .add(
        content: "local source",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    let namespace = namespaceValue()
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    try await library.reconcileCloudAttachments(
      namespaceKey: namespace.namespaceKey,
      metadataZoneName: "data",
      metadataOwnerName: "owner",
      payloadZoneName: payloadZone.name,
      payloadOwnerName: payloadZone.ownerName
    )
    let prepared = try await snapshot(library, namespace)
    let publication = try XCTUnwrap(prepared.publications.first)
    let server = FakeCloudServer()
    let transport = FakeCloudRecordTransport(server: server, namespace: namespace)
    let payloadResult = try await transport.send(CloudOutboundBatch(
      operations: [.save(try CloudAttachmentRecordCodec.payloadDraft(publication))],
      zonesToSave: [payloadZone]
    ))
    guard case .saved(let payloadSnapshot) = try XCTUnwrap(payloadResult.items.first) else {
      return XCTFail("Expected payload save")
    }
    try await transport.confirmApplied(payloadResult.id)
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [.payloadAccepted(
        attachmentID: publication.metadata.attachmentID,
        expectedRevision: publication.revision,
        shadowData: payloadSnapshot.shadow.data,
        systemFields: payloadSnapshot.shadow.systemFields
      )]
    )
    let afterPayload = try await snapshot(library, namespace)
    let accepted = try XCTUnwrap(afterPayload.publications.first)
    let metadataResult = try await transport.send(CloudOutboundBatch(
      operations: [.save(try CloudAttachmentRecordCodec.metadataDraft(accepted))],
      zonesToSave: [CloudZoneID(name: "data", ownerName: "owner")]
    ))
    guard case .saved(let metadataSnapshot) = try XCTUnwrap(metadataResult.items.first) else {
      return XCTFail("Expected metadata save")
    }
    try await transport.confirmApplied(metadataResult.id)
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [.metadataAccepted(
        attachmentID: accepted.metadata.attachmentID,
        expectedRevision: accepted.revision,
        shadowData: metadataSnapshot.shadow.data,
        systemFields: metadataSnapshot.shadow.systemFields
      )]
    )
    let localURL = try XCTUnwrap(accepted.localSourceURL)
    try FileManager.default.removeItem(at: localURL)
    let coordinator = CloudAttachmentTransferCoordinator(
      library: library,
      namespace: namespace,
      payloadZone: payloadZone,
      transport: transport,
      maximumCacheBytes: 1024
    )

    let downloaded = try await coordinator.prepare(
      attachmentID: publication.metadata.attachmentID,
      for: .preview
    )

    XCTAssertEqual(try Data(contentsOf: downloaded), bytes)
    XCTAssertNotEqual(downloaded.standardizedFileURL, localURL.standardizedFileURL)
  }

  private func makeAvailableCacheFixture(
    named name: String
  ) async throws -> AvailableCacheFixture {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let bytes = Data("verified cache bytes".utf8)
    let source = root.appendingPathComponent("\(name).txt")
    try bytes.write(to: source)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    _ = try await library.perform(
      .add(
        content: name,
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    let namespace = namespaceValue()
    try await library.reconcileCloudAttachments(
      namespaceKey: namespace.namespaceKey,
      metadataZoneName: "data",
      metadataOwnerName: "owner",
      payloadZoneName: "payload",
      payloadOwnerName: "owner"
    )
    let storage = try await snapshot(library, namespace)
    let publication = try XCTUnwrap(storage.publications.first)
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [.remoteMetadataAccepted(
        metadata: publication.metadata,
        metadataIdentity: publication.metadataIdentity,
        shadowData: Data("metadata-shadow".utf8),
        systemFields: Data()
      )]
    )
    let stagingRoot = try await library.cloudAttachmentStagingRoot(
      namespaceKey: namespace.namespaceKey
    )
    let staged = stagingRoot.appendingPathComponent("\(name)/payload")
    try FileManager.default.createDirectory(
      at: staged.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try bytes.write(to: staged)
    let cachedURL = try await library.installCloudAttachmentDownload(
      namespaceKey: namespace.namespaceKey,
      attachmentID: publication.metadata.attachmentID,
      expectedPayloadIdentity: publication.metadata.payloadIdentity,
      expectedField: CloudAttachmentRecordCodec.assetField,
      download: CloudAttachmentCacheDownload(
        payloadIdentity: publication.metadata.payloadIdentity,
        field: CloudAttachmentRecordCodec.assetField,
        fileURL: staged,
        byteCount: Int64(bytes.count),
        sha256: Data(SHA256.hash(data: bytes))
      ),
      maximumBytes: 1_024,
      now: .distantPast
    )
    return AvailableCacheFixture(
      root: root,
      bytes: bytes,
      library: library,
      namespace: namespace,
      attachmentID: publication.metadata.attachmentID,
      cachedURL: cachedURL
    )
  }
}

private actor MismatchedAssetReceiptTransport: CloudRecordTransport {
  private let base: any CloudRecordTransport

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
    guard let receipt = try await base.fetchAsset(id, field: field, destination: destination) else {
      return nil
    }
    return CloudAssetReceipt(
      recordID: receipt.recordID,
      field: "wrong-field",
      fileURL: receipt.fileURL,
      byteCount: receipt.byteCount,
      sha256: receipt.sha256
    )
  }
}

private actor OutsideAssetReceiptTransport: CloudRecordTransport {
  private let fileURL: URL

  init(fileURL: URL) {
    self.fileURL = fileURL
  }

  func start(state: CloudEngineStateEnvelope?) async throws {}
  func fetch(scope: CloudFetchScope) async throws -> CloudFetchedBatch {
    throw CloudTransportError.invalidRecord
  }
  func send(_ batch: CloudOutboundBatch) async throws -> CloudSentBatch {
    throw CloudTransportError.invalidRecord
  }
  func confirmApplied(_ batchID: UUID) async throws {}
  func fetchRecord(
    _ id: CloudRecordID,
    fields: Set<String>
  ) async throws -> CloudRecordSnapshot? { nil }
  func fetchAsset(
    _ id: CloudRecordID,
    field: String,
    destination: CloudAssetDestination
  ) async throws -> CloudAssetReceipt? {
    CloudAssetReceipt(
      recordID: id,
      field: field,
      fileURL: fileURL,
      byteCount: 0,
      sha256: Data()
    )
  }
}

private struct AvailableCacheFixture {
  let root: URL
  let bytes: Data
  let library: SwiftDataSnipLibrary
  let namespace: CloudSyncNamespace
  let attachmentID: UUID
  let cachedURL: URL
}
