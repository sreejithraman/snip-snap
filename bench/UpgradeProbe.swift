import SnipSnapCore
import SwiftData
import XCTest
@testable import SnipSnapPersistence
import Foundation
import SQLite3

/// Changes a test store's SQLite file the way another process, or damage, would.
enum ProbeSQL {
  struct Failure: Error { let message: String }

  static func run(_ statements: [String], on storeURL: URL) throws {
    try withDatabase(storeURL) { try run(statements, in: $0) }
  }

  static func run(_ statements: [String], in database: OpaquePointer) throws {
    for sql in statements where sqlite3_exec(database, sql, nil, nil, nil) != SQLITE_OK {
      throw Failure(message: "\(sql): \(String(cString: sqlite3_errmsg(database)))")
    }
  }

  static func withDatabase<Value>(
    _ storeURL: URL, _ work: (OpaquePointer) throws -> Value
  ) throws -> Value {
    var database: OpaquePointer?
    defer { sqlite3_close(database) }
    guard sqlite3_open(storeURL.path, &database) == SQLITE_OK, let database else {
      throw Failure(message: "The store did not open")
    }
    sqlite3_busy_timeout(database, 5_000)
    return try work(database)
  }

  /// SQLite enforces unique IDs, so a duplicate needs the table's indexes gone.
  static func duplicateFirstRow(of table: String, on storeURL: URL) throws {
    try withDatabase(storeURL) { database in
      let indexes = try strings(
        "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = '\(table)' AND sql IS NOT NULL",
        in: database)
      try run(
        indexes.map { "DROP INDEX \"\($0)\"" } + [
          "CREATE TEMP TABLE duplicate AS SELECT * FROM \(table) LIMIT 1",
          "UPDATE duplicate SET Z_PK = (SELECT MAX(Z_PK) + 1 FROM \(table))",
          "INSERT INTO \(table) SELECT * FROM duplicate",
        ], in: database)
    }
  }

  /// How the store defines its tables and indexes.
  static func schema(on storeURL: URL) throws -> [String] {
    try withDatabase(storeURL) {
      try strings("SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name", in: $0)
    }
  }

  /// Takes back the last `duplicateFirstRow(of:on:)`.
  static func removeLastRow(of table: String, on storeURL: URL) throws {
    try run(["DELETE FROM \(table) WHERE Z_PK = (SELECT MAX(Z_PK) FROM \(table))"], on: storeURL)
  }

  /// Every stored value in every table the app owns.
  static func rows(on storeURL: URL) throws -> [String] {
    try withDatabase(storeURL) { database in
      let tables = try strings(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'ZSTORED%' ORDER BY name",
        in: database)
      return try tables.flatMap { table -> [String] in
        let values = try strings("SELECT name FROM pragma_table_info('\(table)')", in: database)
          .map { "quote(\"\($0)\")" }.joined(separator: " || ',' || ")
        return try strings("SELECT '\(table) ' || \(values) FROM \(table) ORDER BY 1", in: database)
      }
    }
  }

  static func strings(_ sql: String, in database: OpaquePointer) throws -> [String] {
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
      throw Failure(message: "\(sql): \(String(cString: sqlite3_errmsg(database)))")
    }
    var values: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      values.append(String(cString: sqlite3_column_text(statement, 0)))
    }
    return values
  }
}
enum ProbeRow: String, CaseIterable {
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
      try ProbeSQL.duplicateFirstRow(of: link, on: storeURL)
      try ProbeSQL.run(["UPDATE \(link) SET ZSNIPID = randomblob(16)"], on: storeURL)
    case .linkWithAnotherID:
      try ProbeSQL.duplicateFirstRow(of: link, on: storeURL)
      try ProbeSQL.run(
        ["UPDATE \(link) SET ZID = 'other' WHERE Z_PK = (SELECT MAX(Z_PK) FROM \(link))"],
        on: storeURL)
    default:
      try ProbeSQL.duplicateFirstRow(of: rawValue, on: storeURL)
    }
  }
}


final class UpgradeProbe: XCTestCase {
  private var root: URL!
  private var storeURL: URL { root.appendingPathComponent("snips.store") }
  func testProbe() async throws {
    let kinds: [ProbeRow?] = [nil] + ProbeRow.allCases.filter { $0 != .doneDate && $0 != .linkWithAnotherID } + [.linkWithAnotherID]
    for kind in kinds {
      root = FileManager.default.temporaryDirectory.appendingPathComponent("UpgradeProbe-\(UUID())")
      try makeVersion7Store()
      try kind?.add(to: storeURL)
      let name = kind.map { "\($0)" } ?? "none"
      let schema = try ProbeSQL.schema(on: storeURL), rows = try ProbeSQL.rows(on: storeURL)
      for attempt in 1...2 {
        say("OPENING \(name) attempt=\(attempt)")
        var outcome = "refused to open"
        do {
          let library = try SwiftDataSnipLibrary(storeURL: storeURL)
          outcome = "opened"
          let snips = try await library.checkedSnapshot(sortedBy: .manual).snips
          outcome = "read \(snips.count) snips, \(snips.flatMap(\.attachments).count) attachments"
        } catch { outcome += ": \(error)" }
        let schemaNow = try ProbeSQL.schema(on: storeURL), rowsNow = try ProbeSQL.rows(on: storeURL)
        say("CASE \(name) attempt=\(attempt) outcome=\(outcome) schemaSame=\(schemaNow == schema) rowsSame=\(rowsNow == rows)")
        guard attempt == 1 else { continue }
        for line in schema where !schemaNow.contains(line) { say("  - \(line.prefix(300))") }
        for line in schemaNow where !schema.contains(line) { say("  + \(line.prefix(300))") }
        for line in rows where !rowsNow.contains(line) { say("  - \(line.prefix(300))") }
        for line in rowsNow where !rows.contains(line) { say("  + \(line.prefix(300))") }
      }
      try FileManager.default.removeItem(at: root)
    }
  }
  private func say(_ line: String) { FileHandle.standardOutput.write(Data(("PROBE " + line + "\n").utf8)) }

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
}
