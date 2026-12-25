import Foundation
import SnipSnapCore
import SwiftData
import XCTest

@testable import SnipSnapPersistence

/// Throwaway: what each reader returns for a row with a missing required value.
final class NullProbe: XCTestCase {
  func testNull() async throws {
    let column = ProcessInfo.processInfo.environment["NULL_COLUMN"]!
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("Null-\(UUID())/snips.store")
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let snips = (0..<3).map { Snip(content: "text \($0)", origin: .quickEntry, manualSortKey: .legacy(Int64($0))) }
    _ = try await library.perform(.restore(snips: snips), sortedBy: .manual)
    try StoreSQL.run(["UPDATE ZSTOREDSNIPRECORD SET \(column) = NULL WHERE Z_PK = (SELECT MIN(Z_PK) FROM ZSTOREDSNIPRECORD)"], on: url)
    try StoreSQL.withDatabase(url) { database in
      let sql = "SELECT Z_PK || ' content=' || ifnull(ZCONTENT,'NULL') || ' created=' || ifnull(ZCREATEDAT,'NULL') || ' list=' || ifnull(hex(ZLISTID),'NULL') || ' type=' || typeof(\(column)) FROM ZSTOREDSNIPRECORD"
      for line in try StoreSQL.strings(sql, in: database) { say("SQL \(line)") }
      for line in try StoreSQL.strings("SELECT sql FROM sqlite_master WHERE tbl_name = 'ZSTOREDSNIPRECORD' AND sql IS NOT NULL", in: database) { say("SCHEMA \(line)") }
    }
    let held = await library.container
    let container = try XCTUnwrap(held)
    do {
      for row in try StoredLibraryReader(container: container).rows().snips { say("READER \(show(row))") }
    } catch { say("READER refused \(error)") }
    do {
      let context = SwiftDataSnipLibrary.makeContext(container: container)
      for row in try StoredLibraryRows(context: context).snips { say("SWIFTDATA \(show(row))") }
    } catch { say("SWIFTDATA refused \(error)") }
    for fresh in [false, true] {
      do {
        let source = fresh ? try SwiftDataSnipLibrary(storeURL: url, readsOnOpen: false) : library
        let read = try await source.checkedSnapshot(sortedBy: .manual)
        say("LIBRARY fresh=\(fresh) \(read.snips.map { "\($0.content.debugDescription) \($0.listID)" })")
      } catch { say("LIBRARY fresh=\(fresh) refused \(error)") }
    }
  }
  private func show(_ row: StoredLibraryRows.SnipRow) -> String {
    "id=\(row.id) content=\(row.content.debugDescription) created=\(row.createdAt.timeIntervalSinceReferenceDate) origin=\(row.origin.debugDescription) list=\(row.listID)"
  }
  private func say(_ line: String) { FileHandle.standardOutput.write(Data(("NULL " + line + "\n").utf8)) }
}
