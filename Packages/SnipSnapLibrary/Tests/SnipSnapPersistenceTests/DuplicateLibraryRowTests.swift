import Foundation
import SnipSnapCore
import SnipSnapTestSupport
import XCTest

@testable import SnipSnapPersistence

/// The ways a damaged store can hold the same library row twice.
enum DuplicateRow: String, CaseIterable {
  case snip = "ZSTOREDSNIPRECORD"
  case list = "ZSTOREDLISTRECORD"
  case attachment = "ZSTOREDATTACHMENTRECORD"
  case link = "ZSTOREDSNIPATTACHMENTREFERENCE"
  case linkWithNoSnip
  case linkWithAnotherID
  case request = "ZSTOREDREQUESTRECORD"
  case order = "ZSTOREDLIBRARYMETADATARECORD"
  case pin = "ZSTOREDSNIPPINRECORD"
  case doneDate = "ZSTOREDSNIPDONERECORD"

  func add(to storeURL: URL) throws {
    let link = Self.link.rawValue
    switch self {
    case .linkWithNoSnip:
      try StoreSQL.duplicateFirstRow(of: link, on: storeURL)
      try StoreSQL.run(["UPDATE \(link) SET ZSNIPID = randomblob(16)"], on: storeURL)
    case .linkWithAnotherID:
      try StoreSQL.duplicateFirstRow(of: link, on: storeURL)
      try StoreSQL.run(
        ["UPDATE \(link) SET ZID = 'other' WHERE Z_PK = (SELECT MAX(Z_PK) FROM \(link))"],
        on: storeURL)
    default:
      try StoreSQL.duplicateFirstRow(of: rawValue, on: storeURL)
    }
  }
}

/// A store that holds the same row twice shows an error, and nothing in it or beside it changes.
final class DuplicateLibraryRowTests: XCTestCase {
  private var root: URL!
  private var storeURL: URL { root.appendingPathComponent("snips.store") }

  override func setUp() {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("DuplicateLibraryRowTests-\(UUID().uuidString)")
  }

  override func tearDown() { try? FileManager.default.removeItem(at: root) }

  func testAnOpenLibraryRefusesEveryReadAndChange() async throws {
    for duplicate in DuplicateRow.allCases {
      let (library, snips) = try await makeLibrary()
      try damage(duplicate)
      let withFile = try XCTUnwrap(snips.first { !$0.attachments.isEmpty })
      let plain = try XCTUnwrap(snips.first { $0.content == "Plain" })
      let commands: [(String, SnipLibraryCommand)] = [
        ("add", .add(
          content: "New", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
          attachmentURLs: [root.appendingPathComponent("note.txt")], requestID: UUID(), now: Date())),
        ("guarded Done", .guarded(
          expectation: SnipLibraryExpectation(expectedSnips: [plain]),
          command: .setDone(ids: [plain.id], done: true))),
        ("attachment edit", .editAttachments(
          snipID: withFile.id, content: "Edited",
          edits: withFile.attachments.map { .existing(attachmentID: $0.id) },
          expectedUpdatedAt: nil, now: Date())),
        ("delete", .delete(ids: [withFile.id])),
        ("prune", .pruneAttachments(retaining: [])),
      ]

      try await assertRefused(duplicate, "read") {
        _ = try await library.checkedSnapshot(sortedBy: .manual)
      }
      try await assertRefused(duplicate, "archive") { _ = try await library.archive() }
      for (name, command) in commands {
        try await assertRefused(duplicate, name) {
          _ = try await library.perform(command, sortedBy: .manual)
        }
        try await assertRefused(duplicate, "\(name) and sweep") {
          _ = try await library.performWithResult(
            sortedBy: .manual, retainingAttachments: { _ in [] },
            decide: { _ in
              XCTFail("\(duplicate): a command was chosen from a damaged library")
              return command
            })
        }
      }
      try FileManager.default.removeItem(at: root)
    }
  }

  func testOpeningTheLibraryIsRefused() async throws {
    for duplicate in DuplicateRow.allCases {
      do { _ = try await makeLibrary() }
      try damage(duplicate)
      let url = storeURL
      try await assertRefused(duplicate, "open") { _ = try SwiftDataSnipLibrary(storeURL: url) }
      try await assertRefused(duplicate, "first read") {
        _ = try await SwiftDataSnipLibrary(storeURL: url, readsOnOpen: false)
          .checkedSnapshot(sortedBy: .manual)
      }
      try await assertRefused(duplicate, "first prune") {
        _ = try await SwiftDataSnipLibrary(storeURL: url, readsOnOpen: false)
          .perform(.pruneAttachments(retaining: []), sortedBy: .manual)
      }
      try FileManager.default.removeItem(at: root)
    }
  }

  // MARK: Helpers

  /// A library with a row in every table and a file that no snip uses, which a prune would remove.
  private func makeLibrary() async throws -> (SwiftDataSnipLibrary, [Snip]) {
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let file = root.appendingPathComponent("note.txt")
    try Data("note".utf8).write(to: file)
    for content in ["With a file", "Pinned", "Done", "Plain"] {
      _ = try await library.perform(.add(
        content: content, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
        attachmentURLs: content == "With a file" ? [file] : [], requestID: UUID(), now: Date()),
        sortedBy: .manual)
    }
    let added = try await library.checkedSnapshot(sortedBy: .manual).snips
    let id = { (content: String) in Set(added.filter { $0.content == content }.map(\.id)) }
    _ = try await library.perform(.setPinned(ids: id("Pinned"), pinned: true), sortedBy: .manual)
    _ = try await library.perform(.setDone(ids: id("Done"), done: true), sortedBy: .manual)
    let unused = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: storeURL)
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: unused, withIntermediateDirectories: true)
    try Data("unused".utf8).write(to: unused.appendingPathComponent("unused.txt"))
    return (library, try await library.checkedSnapshot(sortedBy: .manual).snips)
  }

  /// Also leaves out an order record and a request, which a healthy library would get back.
  private func damage(_ duplicate: DuplicateRow) throws {
    for table in [DuplicateRow.order.rawValue, DuplicateRow.request.rawValue] {
      try StoreSQL.run(
        ["DELETE FROM \(table) WHERE Z_PK = (SELECT MAX(Z_PK) FROM \(table))"], on: storeURL)
    }
    try duplicate.add(to: storeURL)
  }

  private func assertRefused(
    _ duplicate: DuplicateRow, _ action: String, _ operation: () async throws -> Void
  ) async throws {
    let rows = try StoreSQL.rows(on: storeURL)
    let files = try attachmentFiles()
    XCTAssertEqual(files.count, 2)
    do {
      try await operation()
      XCTFail("\(duplicate): \(action) must be refused")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, .invalidStore, "\(duplicate): \(action)")
    }
    XCTAssertEqual(try StoreSQL.rows(on: storeURL), rows, "\(duplicate): \(action) changed the store")
    XCTAssertEqual(try attachmentFiles(), files, "\(duplicate): \(action) changed attachment files")
  }

  private func attachmentFiles() throws -> [String: Data] {
    let folder = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: storeURL)
    var files: [String: Data] = [:]
    for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
      let url = folder.appendingPathComponent(path)
      if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
        files[path] = try Data(contentsOf: url)
      }
    }
    return files
  }
}
