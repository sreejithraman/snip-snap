import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudAttachmentTransferTests {
  func testCompatibilityListsEveryUnsupportedAttachment() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = root.appendingPathComponent("first.bin")
    let second = root.appendingPathComponent("second.bin")
    try Data(repeating: 1, count: 5).write(to: first)
    try Data(repeating: 2, count: 6).write(to: second)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let namespace = namespaceValue()
    _ = try await library.perform(
      .add(
        content: "two files",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [first, second],
        requestID: UUID(),
        now: .distantPast
      ), sortedBy: .manual
    )
    try await library.reconcileCloudAttachments(
      namespaceKey: namespace.namespaceKey,
      metadataZoneName: "data",
      metadataOwnerName: "owner",
      payloadZoneName: "payload",
      payloadOwnerName: "owner"
    )
    let coordinator = CloudAttachmentTransferCoordinator(
      library: library,
      namespace: namespace,
      payloadZone: CloudZoneID(name: "payload", ownerName: "owner"),
      transport: FakeCloudRecordTransport(server: FakeCloudServer()),
      maximumCacheBytes: 1024
    )
    let unsupported = try await coordinator.unsupportedFiles(
      policy: CloudAttachmentCompatibilityPolicy(
        maximumFileBytes: 10,
        maximumAttachmentBytesPerSnip: 10
      )
    )
    XCTAssertEqual(unsupported.map(\.fileName), ["first.bin", "second.bin"])
    XCTAssertEqual(
      unsupported.map(\.reason),
      Array(repeating: .snipTotalTooLarge(maximumBytes: 10), count: 2)
    )
  }

  func testAcceptedRemoteOnlyAttachmentCountsTowardSnipTotalWithoutMissingFileError() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let localURL = root.appendingPathComponent("local.bin")
    try Data(repeating: 1, count: 30).write(to: localURL)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let added = try await library.perform(
      .add(
        content: "local and remote",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [localURL],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )
    guard case .add(.added(let snipID)) = added.outcome else {
      return XCTFail("Expected a saved snip")
    }
    let namespace = namespaceValue()
    try await library.reconcileCloudAttachments(
      namespaceKey: namespace.namespaceKey,
      metadataZoneName: "data",
      metadataOwnerName: "owner",
      payloadZoneName: "payload",
      payloadOwnerName: "owner"
    )
    let remoteID = UUID()
    try await library.commitCloudAttachmentTransitions(
      namespaceKey: namespace.namespaceKey,
      transitions: [
        .remoteMetadataAccepted(
          metadata: CloudAttachmentMetadataValue(
            attachmentID: remoteID,
            snipID: snipID,
            position: 1,
            fileName: "remote.bin",
            contentType: "application/octet-stream",
            byteCount: 80,
            sha256: Data(repeating: 2, count: 32),
            payloadIdentity: CloudTextStorageIdentity(
              zoneName: "payload",
              ownerName: "owner",
              recordName: remoteID.uuidString
            )
          ),
          metadataIdentity: CloudTextStorageIdentity(
            zoneName: "data",
            ownerName: "owner",
            recordName: remoteID.uuidString
          ),
          shadowData: Data("shadow".utf8),
          systemFields: Data("fields".utf8)
        )
      ]
    )
    let coordinator = CloudAttachmentTransferCoordinator(
      library: library,
      namespace: namespace,
      payloadZone: CloudZoneID(name: "payload", ownerName: "owner"),
      transport: FakeCloudRecordTransport(server: FakeCloudServer()),
      maximumCacheBytes: 1024
    )
    let unsupported = try await coordinator.unsupportedFiles(
      policy: CloudAttachmentCompatibilityPolicy(
        maximumAttachmentBytesPerSnip: 100
      )
    )

    XCTAssertEqual(unsupported.map(\.fileName), ["local.bin"])
    XCTAssertEqual(unsupported.first?.reason, .snipTotalTooLarge(maximumBytes: 100))
  }

  func testActiveSyncQuarantinesOversizeAttachmentsWithoutBlockingOtherRecords() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = root.appendingPathComponent("first.bin")
    let second = root.appendingPathComponent("second.bin")
    try Data(repeating: 1, count: 5).write(to: first)
    try Data(repeating: 2, count: 6).write(to: second)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let added = try await library.perform(
      .add(
        content: "too large after sync is on",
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
    let namespace = namespaceValue()
    let dataZone = CloudZoneID(name: "data", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    let server = FakeCloudServer()
    let store = CloudFullSyncPersistence(
      library: library,
      namespace: namespace,
      dataZone: dataZone,
      payloadZone: payloadZone,
      attachmentPolicy: CloudAttachmentCompatibilityPolicy(
        maximumFileBytes: 10,
        maximumAttachmentBytesPerSnip: 10
      )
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

    try await sync.fetchThenSend()

    let storage = try await snapshot(library, namespace)
    XCTAssertEqual(storage.publications.count, 2)
    for publication in storage.publications {
      let payloadSendCount = await server.acceptedOperationCount(
        for: CloudAttachmentRecordCodec.recordID(publication.metadata.payloadIdentity)
      )
      let metadataSendCount = await server.acceptedOperationCount(
        for: CloudAttachmentRecordCodec.recordID(publication.metadataIdentity)
      )
      XCTAssertEqual(payloadSendCount, 0)
      XCTAssertEqual(metadataSendCount, 0)
      XCTAssertEqual(publication.lastFailure, .invalidRecord)
    }
    let snipSendCount = await server.acceptedOperationCount(
      for: .snip(snipID, in: dataZone)
    )
    XCTAssertEqual(snipSendCount, 1)
    XCTAssertEqual(added.snapshot.snips.first?.attachments.count, 2)
  }

  func testPublicCompatibilityPolicyUsesTheTestedSnipSnapLimits() {
    XCTAssertEqual(
      CloudAttachmentCompatibilityPolicy.openSourceDefault.maximumFileBytes,
      25 * 1_048_576
    )
    XCTAssertEqual(
      CloudAttachmentCompatibilityPolicy.openSourceDefault.maximumAttachmentBytesPerSnip,
      100 * 1_048_576
    )
  }

  func testLocalOnlyLibraryKeepsAttachmentAboveTheSyncLimit() async throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("local-only-large.bin")
    _ = FileManager.default.createFile(atPath: source.path, contents: nil)
    let handle = try FileHandle(forWritingTo: source)
    try handle.truncate(
      atOffset: UInt64(SnipSnapCloudAttachmentLimits.maximumFileBytes + 1)
    )
    try handle.close()
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("local.store"))

    let saved = try await library.perform(
      .add(
        content: "local-only large file",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [source],
        requestID: UUID(),
        now: .distantPast
      ),
      sortedBy: .manual
    )

    let attachment = try XCTUnwrap(saved.snapshot.snips.first?.attachments.first)
    let storedURL = try XCTUnwrap(saved.snapshot.attachmentURLs[attachment.id])
    XCTAssertEqual(
      attachment.byteCount,
      SnipSnapCloudAttachmentLimits.maximumFileBytes + 1
    )
    XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))
  }

  func testCompatibilityLimitsAreInclusiveAndReportEveryFileInAnOversizeSnip() throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let policy = CloudAttachmentCompatibilityPolicy(
      maximumFileBytes: 25,
      maximumAttachmentBytesPerSnip: 100
    )

    let atBoundary = try compatibilitySnapshot(
      in: root.appendingPathComponent("boundary"),
      sizes: [25, 25, 25, 25]
    )
    XCTAssertTrue(
      CloudAttachmentTransferCoordinator.unsupportedFiles(
        in: atBoundary,
        policy: policy
      ).isEmpty
    )

    let fileOverflow = try compatibilitySnapshot(
      in: root.appendingPathComponent("file-overflow"),
      sizes: [26, 27]
    )
    let oversizedFiles = CloudAttachmentTransferCoordinator.unsupportedFiles(
      in: fileOverflow,
      policy: policy
    )
    XCTAssertEqual(oversizedFiles.map(\.fileName), ["file-0.bin", "file-1.bin"])
    XCTAssertEqual(
      oversizedFiles.map(\.reason),
      [.fileTooLarge(maximumBytes: 25), .fileTooLarge(maximumBytes: 25)]
    )

    let totalOverflow = try compatibilitySnapshot(
      in: root.appendingPathComponent("total-overflow"),
      sizes: [25, 25, 25, 25, 1]
    )
    let oversizedSnip = CloudAttachmentTransferCoordinator.unsupportedFiles(
      in: totalOverflow,
      policy: policy
    )
    XCTAssertEqual(
      oversizedSnip.map(\.fileName),
      ["file-0.bin", "file-1.bin", "file-2.bin", "file-3.bin", "file-4.bin"]
    )
    XCTAssertEqual(
      oversizedSnip.map(\.reason),
      Array(repeating: .snipTotalTooLarge(maximumBytes: 100), count: 5)
    )
    for fileName in oversizedSnip.map(\.fileName) {
      XCTAssertTrue(
        CloudAttachmentSetupError.unsupportedFiles(oversizedSnip)
          .localizedDescription.contains(fileName)
      )
    }
  }

  func testHundredMiBPerSnipLimitAcceptsInclusiveTotalAndRejectsOneByteOver() throws {
    let root = temporaryDirectory()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let fileLimit = SnipSnapCloudAttachmentLimits.maximumFileBytes
    let policy = CloudAttachmentCompatibilityPolicy.openSourceDefault
    let boundary = try compatibilitySnapshot(
      in: root.appendingPathComponent("boundary"),
      sizes: [fileLimit, fileLimit, fileLimit, fileLimit]
    )

    XCTAssertTrue(
      CloudAttachmentTransferCoordinator.unsupportedFiles(
        in: boundary,
        policy: policy
      ).isEmpty
    )

    let overflow = try compatibilitySnapshot(
      in: root.appendingPathComponent("overflow"),
      sizes: [fileLimit, fileLimit, fileLimit, fileLimit, 1]
    )
    let unsupported = CloudAttachmentTransferCoordinator.unsupportedFiles(
      in: overflow,
      policy: policy
    )
    XCTAssertEqual(unsupported.count, 5)
    XCTAssertEqual(
      unsupported.map(\.reason),
      Array(
        repeating: .snipTotalTooLarge(
          maximumBytes: SnipSnapCloudAttachmentLimits.maximumAttachmentBytesPerSnip
        ),
        count: 5
      )
    )
  }

  private func compatibilitySnapshot(
    in root: URL,
    sizes: [Int64]
  ) throws -> SnipLibrarySnapshot {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var attachments: [SnipAttachment] = []
    var urls: [UUID: URL] = [:]
    for (index, size) in sizes.enumerated() {
      let id = UUID()
      let fileName = "file-\(index).bin"
      let url = root.appendingPathComponent(fileName)
      _ = FileManager.default.createFile(atPath: url.path, contents: nil)
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: UInt64(size))
      try handle.close()
      attachments.append(SnipAttachment(
        id: id,
        fileName: fileName,
        relativePath: id.uuidString,
        contentType: "application/octet-stream",
        byteCount: size
      ))
      urls[id] = url
    }
    return SnipLibrarySnapshot(
      snips: [Snip(content: "limits", origin: .quickEntry, attachments: attachments)],
      lists: [.inbox],
      attachmentURLs: urls
    )
  }
}
