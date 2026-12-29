import Foundation
import SnipSnapCore
import SnipSnapTestSupport
import SwiftData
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

/// A store that holds the same row twice shows an error, and refusing it changes nothing in it or
/// beside it. An older store can still be upgraded first.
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
            sortedBy: .manual, onlyIn: nil, undo: nil, retainingAttachments: { _ in [] },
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

  /// SQLite's unique IDs stop the upgrade of an older store that holds a row twice. They can't see a
  /// link repeated under another ID, so that store is upgraded and then refused. It loses its list
  /// colors, as every version 7 store does.
  func testADamagedOlderStoreIsRefusedWithNothingElseLost() async throws {
    let changedByEveryUpgrade: Set<String> = [
      "ZCOLORID", "ZLIGHTHEX", "ZDARKHEX", "ZCOLORPRESETID", "Z_ENT",
    ]
    // Version 7 kept no Done dates.
    for duplicate in DuplicateRow.allCases where duplicate != .doneDate {
      for readsOnOpen in [true, false] {
        try makeVersion7Store()
        try duplicate.add(to: storeURL)
        let url = storeURL
        try await assertRefused(
          duplicate, readsOnOpen ? "open" : "first read",
          ignoring: duplicate == .linkWithAnotherID ? changedByEveryUpgrade : []
        ) {
          _ = try await SwiftDataSnipLibrary(storeURL: url, readsOnOpen: readsOnOpen)
            .checkedSnapshot(sortedBy: .manual)
        }
        try FileManager.default.removeItem(at: root)
      }
    }
  }

  // MARK: Helpers

  private func makeVersion7Store() throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let schema = Schema(versionedSchema: SnipSnapSchemaV7.self)
    let container = try ModelContainer(for: schema, configurations: [
      ModelConfiguration("SnipSnapLocal", schema: schema, url: storeURL, cloudKitDatabase: .none)
    ])
    let context = ModelContext(container)
    context.autosaveEnabled = false
    let list = SnipList(id: UUID(), name: "Colored", systemImage: "star", position: 1)
    let snip = Snip(content: "With a file", origin: .quickEntry)
    let attachment = SnipAttachment(
      id: UUID(), fileName: "note.txt", relativePath: "used/note.txt", contentType: nil, byteCount: 4)
    context.insert(SnipSnapSchemaV6.StoredListRecord(.inbox))
    context.insert(SnipSnapSchemaV6.StoredListRecord(
      list, colorID: "purple", lightHex: "#112233", darkHex: "#445566"))
    context.insert(StoredSnipRecord(snip))
    context.insert(StoredSnipPinRecord(id: snip.id, pinnedAt: Date()))
    context.insert(StoredRequestRecord(id: UUID()))
    context.insert(StoredAttachmentRecord(attachment))
    context.insert(
      StoredSnipAttachmentReference(snipID: snip.id, attachmentID: attachment.id, position: 0))
    context.insert(
      StoredLibraryMetadataRecord(kind: .list, domainID: list.id, orderKey: list.sortKey))
    try context.save()
    for (folder, text) in [("used", "note"), ("unused", "unused")] {
      let directory = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: storeURL)
        .appendingPathComponent(folder)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data(text.utf8).write(to: directory.appendingPathComponent("note.txt"))
    }
  }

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
    _ duplicate: DuplicateRow, _ action: String, ignoring ignored: Set<String> = [],
    _ operation: () async throws -> Void
  ) async throws {
    let rows = try StoreSQL.rows(on: storeURL, ignoring: ignored)
    let files = try attachmentFiles()
    XCTAssertEqual(files.count, 2)
    do {
      try await operation()
      XCTFail("\(duplicate): \(action) must be refused")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, .invalidStore, "\(duplicate): \(action)")
    }
    XCTAssertEqual(
      try StoreSQL.rows(on: storeURL, ignoring: ignored), rows,
      "\(duplicate): \(action) changed the store")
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
