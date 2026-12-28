import CoreData
import Foundation
import SQLite3
import SnipSnapCore
import SnipSnapTestSupport
import SwiftData
import Synchronization
import XCTest

@testable import SnipSnapPersistence

/// The library is read as plain rows. Those reads must match what SwiftData would return, see
/// every writer, and leave the store alone.
final class StoredLibraryReaderTests: XCTestCase {
  private var root: URL!
  private var storeURL: URL { root.appendingPathComponent("snips.store") }

  override func setUp() {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("StoredLibraryReaderTests-\(UUID().uuidString)")
  }

  override func tearDown() { try? FileManager.default.removeItem(at: root) }

  func testReadsTheSameLibraryAsSwiftData() async throws {
    let library = try await makeLibrary()
    let container = try await openContainer(of: library)
    let read = try assertSameRead(container, "saved library")
    XCTAssertEqual(read?.snips.count, 60)
    XCTAssertTrue(read?.snips.contains { $0.source?.agentContext != nil } == true)
    XCTAssertTrue(read?.snips.contains { !$0.attachments.isEmpty } == true)
    XCTAssertTrue(read?.snips.contains { $0.isPinned } == true)
    XCTAssertTrue(read?.snips.contains { $0.doneAt != nil } == true)
  }

  func testReadsDamagedAndOlderRowsTheSameWayAsSwiftData() async throws {
    let snip = "ZSTOREDSNIPRECORD", metadata = "ZSTOREDLIBRARYMETADATARECORD"
    let first = "Z_PK = (SELECT MIN(Z_PK) FROM"
    let cases: [(name: String, sql: [String], isReadable: Bool)] = [
      ("no order records", ["DELETE FROM \(metadata)"], true),
      ("one missing order record", ["DELETE FROM \(metadata) WHERE \(first) \(metadata))"], true),
      ("unused order record", ["DELETE FROM \(snip) WHERE \(first) \(snip))"], true),
      ("no completion dates", ["DELETE FROM ZSTOREDSNIPDONERECORD"], true),
      ("unknown list color", ["UPDATE ZSTOREDLISTRECORD SET ZCOLORPRESETID = 'plaid'"], true),
      ("empty text", ["UPDATE \(snip) SET ZCONTENT = ''"], true),
      ("missing text", ["UPDATE \(snip) SET ZCONTENT = NULL WHERE \(first) \(snip))"], true),
      ("missing date", ["UPDATE \(snip) SET ZCREATEDAT = NULL WHERE \(first) \(snip))"], true),
      ("unknown origin", ["UPDATE \(snip) SET ZORIGIN = 'elsewhere' WHERE \(first) \(snip))"], false),
      ("invalid order key", ["UPDATE \(metadata) SET ZORDERKEYDATA = x'0100'"], false),
      ("missing attachment", ["DELETE FROM ZSTOREDATTACHMENTRECORD"], false),
      ("missing table", ["DROP TABLE ZSTOREDSNIPPINRECORD"], false),
    ]
    for (name, sql, isReadable) in cases {
      let library = try await makeLibrary()
      try StoreSQL.run(sql, on: storeURL)
      let read = try assertSameRead(try await openContainer(of: library), name)
      XCTAssertEqual(read != nil, isReadable, name)
      if !isReadable {
        do {
          _ = try await library.checkedSnapshot(sortedBy: .manual)
          XCTFail("\(name): the library must refuse this store")
        } catch {}
      }
      try FileManager.default.removeItem(at: root)
    }
  }

  func testARowWithoutAnIDIsRefusedInsteadOfCrashing() async throws {
    let ids = [
      ("ZSTOREDSNIPRECORD", "ZID"), ("ZSTOREDSNIPRECORD", "ZLISTID"),
      ("ZSTOREDSNIPRECORD", "ZREQUESTID"), ("ZSTOREDLISTRECORD", "ZID"),
      ("ZSTOREDATTACHMENTRECORD", "ZID"), ("ZSTOREDSNIPATTACHMENTREFERENCE", "ZSNIPID"),
      ("ZSTOREDSNIPATTACHMENTREFERENCE", "ZATTACHMENTID"), ("ZSTOREDREQUESTRECORD", "ZID"),
      ("ZSTOREDSNIPPINRECORD", "ZID"), ("ZSTOREDSNIPDONERECORD", "ZID"),
    ]
    for (table, column) in ids {
      let library = try await makeLibrary()
      try StoreSQL.run(
        ["UPDATE \(table) SET \(column) = NULL WHERE Z_PK = (SELECT MIN(Z_PK) FROM \(table))"],
        on: storeURL)
      try await assertRefusedByTheReader(library, "\(table) \(column)")
      try FileManager.default.removeItem(at: root)
    }
  }

  func testAStoreWithTheSameRowTwiceIsRefusedByTheReader() async throws {
    for duplicate in DuplicateRow.allCases {
      let library = try await makeLibrary()
      try duplicate.add(to: storeURL)
      try await assertRefusedByTheReader(library, "\(duplicate)")
      try FileManager.default.removeItem(at: root)
    }
  }

  func testReadersShareAModelThatCannotChange() throws {
    // A new model, because an earlier test's reader would have fixed the shared one.
    let model = try XCTUnwrap(StoredLibraryReader.makeFixedModel())
    // Core Data has no public way to ask.
    XCTAssertTrue(model.responds(to: NSSelectorFromString("isEditable")))
    XCTAssertEqual(model.value(forKey: "isEditable") as? Bool, false)
  }

  func testReadsAStoreFromAnOlderVersionWithoutSwiftDataObjects() async throws {
    let old = Snip(content: "From version 4", origin: .quickEntry, manualSortKey: .legacy(3))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    do {
      let schema = Schema(versionedSchema: SnipSnapSchemaV4.self)
      let container = try ModelContainer(for: schema, configurations: [
        ModelConfiguration("SnipSnapLocal", schema: schema, url: storeURL, cloudKitDatabase: .none)
      ])
      let context = ModelContext(container)
      context.insert(SnipSnapSchemaV4.StoredListRecord(.inbox))
      context.insert(StoredSnipRecord(old))
      try context.save()
    }

    let events = Mutex<[AppDiagnosticEvent]>([])
    let objectReads = try await objectReads {
      let library = try SwiftDataSnipLibrary(
        storeURL: storeURL,
        diagnostics: AppDiagnosticRecorder { event in events.withLock { $0.append(event) } })
      let read = try await library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(read.snips.map(\.content), ["From version 4"])
      XCTAssertEqual(read.snips.map(\.id), [old.id])
    }
    XCTAssertEqual(objectReads, 0)
    XCTAssertEqual(events.withLock { $0 }, [])
  }

  func testReadsAndCommandsBuildNoObjectForEveryRow() async throws {
    _ = try await makeLibrary()
    let count = try await objectReads {
      let library = try SwiftDataSnipLibrary(storeURL: storeURL)
      let snips = try await library.checkedSnapshot(sortedBy: .manual).snips
      _ = try await library.archive()
      _ = try await library.perform(
        .update(id: snips[0].id, content: "Edited", attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()),
        sortedBy: .manual)
    }
    XCTAssertEqual(count, 0)
  }

  func testAChangeFromAnotherProcessShowsInTheNextRead() async throws {
    let library = try await makeLibrary()
    _ = try await library.checkedSnapshot(sortedBy: .manual)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [storeURL.path, "UPDATE ZSTOREDSNIPRECORD SET ZCONTENT = 'From outside';"]
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)

    let read = try await library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(Set(read.snips.map(\.content)), ["From outside"])
  }

  func testReadingLeavesTheStoreFilesUnchanged() async throws {
    let library = try await makeLibrary()
    let container = try await openContainer(of: library)
    let before = try storeBytes()
    do {
      let reader = try StoredLibraryReader(container: container)
      XCTAssertEqual(try reader.rows().snips.count, 60)
    }
    XCTAssertEqual(try storeBytes(), before)
  }

  func testReadersAndWritersDoNotWaitForEachOther() async throws {
    let library = try await makeLibrary()
    let container = try await openContainer(of: library)
    let reader = try StoredLibraryReader(container: container)
    XCTAssertEqual(try reader.rows().snips.count, 60)

    try StoreSQL.withDatabase(storeURL) { database in
      try StoreSQL.run(["BEGIN IMMEDIATE", "DELETE FROM ZSTOREDSNIPRECORD"], in: database)
      XCTAssertEqual(try reader.rows().snips.count, 60, "A read must not wait for an open write")
      try StoreSQL.run(["ROLLBACK"], in: database)
      sqlite3_busy_timeout(database, 0)
      // A reader that kept a transaction open would make this report busy.
      let busy = try StoreSQL.strings("PRAGMA wal_checkpoint(TRUNCATE)", in: database)
      XCTAssertEqual(busy, ["0"])
    }
    let context = SwiftDataSnipLibrary.makeContext(container: container)
    context.insert(StoredSnipRecord(Snip(content: "Saved beside a reader", origin: .quickEntry)))
    try context.save()
    XCTAssertEqual(try reader.rows().snips.count, 61)
  }

  func testAReaderThatFailsFallsBackToSwiftDataAndIsReported() async throws {
    let library = try await makeLibrary()
    let container = try await openContainer(of: library)
    let otherURL = root.appendingPathComponent("Other/snips.store")
    let other = try SwiftDataSnipLibrary(storeURL: otherURL)
    var reader: StoredLibraryReader? = try StoredLibraryReader(
      container: try await openContainer(of: other))
    try StoreSQL.run(["DROP TABLE ZSTOREDSNIPRECORD"], on: otherURL)
    let events = Mutex<[AppDiagnosticEvent]>([])
    let diagnostics = AppDiagnosticRecorder { event in events.withLock { $0.append(event) } }

    let fallback = try SwiftDataSnipLibrary.read(
      container: container, reader: &reader, seenRequestIDs: [], diagnostics: diagnostics)
    XCTAssertEqual(fallback.state.snips.count, 60)
    XCTAssertEqual(events.withLock { $0.map(\.operation) }, ["library.fast_read"])
    XCTAssertEqual(events.withLock { $0.map(\.outcome) }, [.failed])

    let next = try SwiftDataSnipLibrary.read(
      container: container, reader: &reader, seenRequestIDs: [], diagnostics: diagnostics)
    XCTAssertEqual(next.state.snips.count, 60)
    XCTAssertEqual(events.withLock { $0.count }, 1, "The next read must use a new reader")
  }

  // MARK: Helpers

  private func makeLibrary() async throws -> SwiftDataSnipLibrary {
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let created = try await library.perform(
      .createList(name: "Work", systemImage: "folder", color: .teal), sortedBy: .manual)
    guard case .listCreated(let work) = created.outcome else { throw SnipLibraryError.invalidList }
    let file = root.appendingPathComponent("résumé.txt")
    try Data("file".utf8).write(to: file)
    let base = Date(timeIntervalSince1970: 1_700_000_000.123)
    let sources: [SnipSource?] = [
      nil,
      SnipSource(applicationName: "Editor", windowTitle: "Window", url: "https://example.com"),
      SnipSource(applicationName: "", agentContext: SnipAgentContext(sessionTitle: "Task", branchName: "main")),
    ]
    let snips = (0..<59).map { index in
      Snip(
        createdAt: base.addingTimeInterval(Double(index) / 3),
        updatedAt: base.addingTimeInterval(Double(index)),
        content: "Snip \(index) 👩🏽‍💻 é\nsecond line\t" + String(repeating: "x", count: index * 40),
        origin: index % 3 == 2 ? .agent : index % 3 == 1 ? .selection : .quickEntry,
        source: sources[index % 3],
        listID: index % 4 == 0 ? work.id : SnipList.inboxID,
        isDone: index % 5 == 1,
        doneAt: index % 10 == 1 ? base.addingTimeInterval(9) : nil,
        pinnedAt: index % 7 == 0 ? base.addingTimeInterval(Double(index)) : nil,
        manualSortKey: .legacy(Int64(index)))
    }
    _ = try await library.perform(.restore(snips: snips), sortedBy: .manual)
    _ = try await library.perform(.add(
      content: "With files", origin: .quickEntry, source: nil, listID: work.id,
      attachmentURLs: [file], requestID: UUID(), now: base), sortedBy: .manual)
    return library
  }

  private func openContainer(of library: SwiftDataSnipLibrary) async throws -> ModelContainer {
    let container = await library.container
    return try XCTUnwrap(container)
  }

  /// Reads both ways and requires the same library or the same refusal. Returns nil for a refusal.
  @discardableResult
  private func assertSameRead(_ container: ModelContainer, _ name: String) throws -> SnipLibraryState? {
    let objects = Result {
      try SwiftDataSnipLibrary.load(
        context: SwiftDataSnipLibrary.makeContext(container: container), seenRequestIDs: [])
    }
    var reader: StoredLibraryReader?
    let rows = Result {
      try SwiftDataSnipLibrary.read(
        container: container, reader: &reader, seenRequestIDs: [],
        diagnostics: AppDiagnosticRecorder { _ in })
    }
    switch (objects, rows) {
    case (.success(let objects), .success(let rows)):
      let byID: (Snip, Snip) -> Bool = { $0.id.uuidString < $1.id.uuidString }
      XCTAssertEqual(rows.state.snips.sorted(by: byID), objects.state.snips.sorted(by: byID), name)
      XCTAssertEqual(rows.state.allLists(), objects.state.allLists(), name)
      XCTAssertEqual(rows.state.seenRequestIDs, objects.state.seenRequestIDs, name)
      XCTAssertEqual(rows.rows.requestIDs, objects.rows.requestIDs, name)
      XCTAssertEqual(rows.rows.pinnedAt, objects.rows.pinnedAt, name)
      XCTAssertEqual(rows.rows.doneAt, objects.rows.doneAt, name)
      XCTAssertEqual(
        rows.rows.metadata.mapValues { "\($0.orderKeyData.base64EncodedString()) \($0.desiredName ?? "-")" },
        objects.rows.metadata.mapValues { "\($0.orderKeyData.base64EncodedString()) \($0.desiredName ?? "-")" },
        name)
      return rows.state
    case (.failure(let objects), .failure(let rows)):
      XCTAssertEqual(
        AppDiagnosticEvent.failure(operation: "library.fast_read", error: rows, visibility: .background),
        AppDiagnosticEvent.failure(operation: "library.fast_read", error: objects, visibility: .background),
        name)
      return nil
    case (.success, .failure(let error)):
      XCTFail("\(name): only the row read failed, with \(error)")
    case (.failure(let error), .success):
      XCTFail("\(name): only SwiftData refused, with \(error)")
    }
    return nil
  }

  /// Requires an open library and a new one to refuse the store without asking SwiftData, and to
  /// leave it as it was.
  private func assertRefusedByTheReader(_ library: SwiftDataSnipLibrary, _ name: String) async throws {
    let rows = try StoreSQL.rows(on: storeURL)
    let url = storeURL
    let events = Mutex<[AppDiagnosticEvent]>([])
    let objectReads = try await objectReads {
      let reader = try StoredLibraryReader(container: try await openContainer(of: library))
      XCTAssertThrowsError(try reader.rows(), name) {
        XCTAssertEqual($0 as? SnipLibraryError, .invalidStore, name)
      }
      do {
        _ = try await library.checkedSnapshot(sortedBy: .manual)
        XCTFail("\(name): an open library must refuse the store")
      } catch { XCTAssertEqual(error as? SnipLibraryError, .invalidStore, name) }
      XCTAssertThrowsError(
        try SwiftDataSnipLibrary(
          storeURL: url,
          diagnostics: AppDiagnosticRecorder { event in events.withLock { $0.append(event) } }),
        name
      ) { XCTAssertEqual($0 as? SnipLibraryError, .invalidStore, name) }
    }
    XCTAssertEqual(objectReads, 0, name)
    XCTAssertEqual(events.withLock { $0 }, [], name)
    XCTAssertEqual(try StoreSQL.rows(on: storeURL), rows, name)
  }

  private func objectReads(_ operation: () async throws -> Void) async throws -> Int {
    let count = Mutex(0)
    try await SnipStoreUse.$observer.withValue({ use in
      if use == .objectRead { count.withLock { $0 += 1 } }
    }) { try await operation() }
    return count.withLock { $0 }
  }

  private func storeBytes() throws -> [Data] {
    try ["", "-wal"].map { try Data(contentsOf: URL(fileURLWithPath: storeURL.path + $0)) }
  }
}
