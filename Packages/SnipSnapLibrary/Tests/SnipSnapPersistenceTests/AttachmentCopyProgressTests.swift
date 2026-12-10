import CryptoKit
import Foundation
import SnipSnapCore
import Synchronization
import XCTest

@testable import SnipSnapPersistence

private final class ReportedChunks: Sendable {
  private let chunks = Mutex<[Int64]>([])

  var all: [Int64] { chunks.withLock { $0 } }

  func append(_ chunk: Int64) {
    chunks.withLock { $0.append(chunk) }
  }
}

extension SnipLibraryBehaviorTests {
  func testAddReportsEachAttachmentChunkInOrderUpToTheTotal() async throws {
    try await withLibrary { directory, library in
      // Three 64 KB reads, one of them all zeros, which the copy skips sparsely but still reports.
      var firstBytes = Data((0 ..< 150_000).map { UInt8($0 % 251 + 1) })
      firstBytes.replaceSubrange(65_536 ..< 131_072, with: Data(count: 65_536))
      let first = directory.appendingPathComponent("first.bin")
      try firstBytes.write(to: first)
      let second = directory.appendingPathComponent("second.txt")
      try Data("Second".utf8).write(to: second)
      let reported = ReportedChunks()

      let added = try await AttachmentCopyProgress.$report.withValue({ reported.append($0) }) {
        try await library.perform(
          .add(
            content: "Two files",
            origin: .quickEntry,
            source: nil,
            listID: SnipList.inboxID,
            attachmentURLs: [first, second],
            requestID: UUID(),
            now: Date(timeIntervalSince1970: 100)
          ),
          sortedBy: .manual
        )
      }

      XCTAssertEqual(reported.all, [65_536, 65_536, 18_928, 6])
      XCTAssertEqual(reported.all.reduce(0, +), Int64(firstBytes.count + 6))
      let attachments = try XCTUnwrap(added.snapshot.snips.first?.attachments)
      let stored = try attachments.map { try XCTUnwrap(added.snapshot.attachmentURLs[$0.id]) }
      XCTAssertEqual(try stored.map { try Data(contentsOf: $0) }, [firstBytes, Data("Second".utf8)])
    }
  }

  /// The iOS app saves through its session and the mode-managed library, so the reporter must reach the copy
  /// through both.
  func testAddThroughTheAppSessionAndManagedLibraryReportsTheCopy() async throws {
    let root = temporaryDirectory().appendingPathComponent("Library", isDirectory: true)
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    let namespace = ICloudSyncNamespaceBinding(scope: "private", accountLineage: "test-account",
      generation: UUID(), zones: [.init(name: "test-zone", ownerName: "test-owner")])
    try await persistence.seedEmptyActiveStore(namespace: namespace)
    let session = SavedSnipsSession(library: try await persistence.activeLibrary())
    let source = root.deletingLastPathComponent().appendingPathComponent("photo.bin")
    try Data((0 ..< 100_000).map { UInt8($0 % 13 + 1) }).write(to: source)
    let reported = ReportedChunks()

    _ = try await AttachmentCopyProgress.$report.withValue({ reported.append($0) }) {
      try await session.performUserCommandWithResult(
        .add(
          content: "Photo",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [source],
          requestID: UUID(),
          now: Date()
        ),
        sortedBy: .manual
      )
    }

    XCTAssertEqual(reported.all.reduce(0, +), 100_000)
  }

  func testCopyWithoutAReporterCopiesTheSameBytesAndReportsNothing() throws {
    let directory = temporaryDirectory()
    let source = directory.appendingPathComponent("source.bin")
    let bytes = Data((0 ..< 70_000).map { UInt8($0 % 7) })
    try bytes.write(to: source)
    let reported = ReportedChunks()
    let watched = directory.appendingPathComponent("watched.bin")
    let watchedCopy = try AttachmentCopyProgress.$report.withValue({ reported.append($0) }) {
      try AttachmentFileIO.copyRegularFile(from: source, to: watched)
    }
    XCTAssertEqual(reported.all, [65_536, 4_464])

    XCTAssertNil(AttachmentCopyProgress.report)
    let unwatched = directory.appendingPathComponent("unwatched.bin")
    let unwatchedCopy = try AttachmentFileIO.copyRegularFile(from: source, to: unwatched)

    XCTAssertEqual(reported.all, [65_536, 4_464], "A copy outside the reporter's scope reports nothing")
    XCTAssertEqual(try Data(contentsOf: unwatched), bytes)
    XCTAssertEqual(unwatchedCopy.digest, Data(SHA256.hash(data: bytes)))
    XCTAssertEqual(unwatchedCopy.byteCount, Int64(bytes.count))
    XCTAssertEqual(unwatchedCopy.digest, watchedCopy.digest)
  }
}
