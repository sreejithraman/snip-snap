import Foundation
import SQLite3
import SnipSnapCore
import SwiftData
import XCTest

@testable import SnipSnapPersistence

/// Throwaway: what opening a damaged version 7 store changes.
final class MigrationProbe: XCTestCase {
  func testProbe() async throws {
    for damage in ["none", "snip", "list"] {
      for readsOnOpen in [true, false] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MigrationProbe-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("snips.store")
        try makeStore(at: url)
        if damage == "snip" { try StoreSQL.duplicateFirstRow(of: "ZSTOREDSNIPRECORD", on: url) }
        if damage == "list" { try StoreSQL.duplicateFirstRow(of: "ZSTOREDLISTRECORD", on: url) }
        let before = try dump(url), filesBefore = try files(root)
        var outcome = "opened"
        do {
          let library = try SwiftDataSnipLibrary(storeURL: url, readsOnOpen: readsOnOpen)
          outcome = "container opened"
          _ = try await library.checkedSnapshot(sortedBy: .manual)
          outcome = "read"
        } catch { outcome += ", then \(error)" }
        let after = try dump(url), filesAfter = try files(root)
        say("CASE damage=\(damage) readsOnOpen=\(readsOnOpen) outcome=\(outcome)")
        let removed = before.filter { !after.contains($0) }, added = after.filter { !before.contains($0) }
        say("  lines before=\(before.count) after=\(after.count) removed=\(removed.count) added=\(added.count)")
        if readsOnOpen { for line in removed { say("  - \(line.prefix(420))") }; for line in added { say("  + \(line.prefix(420))") } }
        say("  files before=\(filesBefore) after=\(filesAfter)")
      }
    }
  }

  private func makeStore(at url: URL) throws {
    let schema = Schema(versionedSchema: SnipSnapSchemaV7.self)
    let container = try ModelContainer(for: schema, configurations: [
      ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
    ])
    let context = ModelContext(container)
    context.autosaveEnabled = false
    context.insert(SnipSnapSchemaV6.StoredListRecord(.inbox))
    context.insert(SnipSnapSchemaV6.StoredListRecord(
      SnipList(id: UUID(), name: "Colored", systemImage: "star", position: 1),
      colorID: "purple", lightHex: "#112233", darkHex: "#445566"))
    for text in ["One", "Two"] { context.insert(StoredSnipRecord(Snip(content: text, origin: .quickEntry))) }
    try context.save()
    let folder = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: url).appendingPathComponent("a")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("file".utf8).write(to: folder.appendingPathComponent("note.txt"))
  }

  private func dump(_ url: URL) throws -> [String] {
    let schema = try StoreSQL.withDatabase(url) {
      try StoreSQL.strings("SELECT 'SCHEMA ' || COALESCE(sql, name) FROM sqlite_master ORDER BY name", in: $0)
        + StoreSQL.strings("SELECT 'VERSION ' || Z_VERSION || ' ' || Z_UUID FROM Z_METADATA", in: $0)
        + StoreSQL.strings("SELECT 'KEYS ' || Z_ENT || ' ' || Z_NAME || ' ' || Z_MAX FROM Z_PRIMARYKEY", in: $0)
    }
    return schema + (try StoreSQL.rows(on: url))
  }

  private func files(_ root: URL) throws -> [String] {
    try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted()
  }
  private func say(_ line: String) { FileHandle.standardOutput.write(Data(("MIGRATE " + line + "\n").utf8)) }
}
