import Foundation
import SnipSnapCore
import SwiftData
import XCTest

@testable import SnipSnapPersistence

/// A command saves the records it changes and leaves the rest of the library alone.
final class LibraryTargetedWriteTests: XCTestCase {
  private var root: URL!
  private var storeURL: URL { root.appendingPathComponent("snips.store") }

  override func setUp() {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("LibraryTargetedWriteTests-\(UUID().uuidString)")
  }

  override func tearDown() { try? FileManager.default.removeItem(at: root) }

  func testACommandTouchesOnlyTheRecordsItChanges() async throws {
    let library = try await makeLibrary(count: 40)
    let snips = try await library.checkedSnapshot(sortedBy: .manual).snips
    let openContainer = await library.container
    let container = try XCTUnwrap(openContainer)
    let expected: [(name: String, command: SnipLibraryCommand, touched: Touched)] = [
      ("edit", edit(snips[5].id, "Edited"), Touched(changed: 1)),
      ("pin", .setPinned(ids: [snips[6].id], pinned: true), Touched(inserted: 1, changed: 1)),
      ("done", .setDone(ids: [snips[7].id], done: true), Touched(inserted: 1, changed: 1)),
      ("move", .place(ids: [snips[8].id], in: SnipList.inboxID, before: snips[2].id, basedOn: .manual),
        Touched(changed: 2)),
      ("add", add("Added"), Touched(inserted: 3)),
      ("delete", .delete(ids: [snips[9].id]), Touched(deleted: 2)),
    ]
    for (name, command, touched) in expected {
      let context = SwiftDataSnipLibrary.makeContext(container: container)
      let loaded = try SwiftDataSnipLibrary.load(
        context: SwiftDataSnipLibrary.makeContext(container: container), seenRequestIDs: [])
      var state = loaded.state
      _ = try state.perform(
        command, prepareAttachments: { _, _ in [] }, pruneAttachments: { _, _ in })
      try SwiftDataSnipLibrary.applyChanges(from: loaded, to: state, context: context)
      XCTAssertEqual(
        Touched(
          inserted: context.insertedModelsArray.count,
          changed: context.changedModelsArray.count,
          deleted: context.deletedModelsArray.count
        ), touched, name)
    }
  }

  func testEveryCommandSavesTheLibraryItReturns() async throws {
    // More snips than one query names, so changes to all of them span several.
    let library = try await makeLibrary(count: 1_100)
    let snips = try await library.checkedSnapshot(sortedBy: .manual).snips
    let ids = Set(snips.map(\.id))
    let file = root.appendingPathComponent("note.txt")
    try Data("note".utf8).write(to: file)
    guard
      case .listCreated(let work) = try await save(.createList(name: "Work", systemImage: "tray"), in: library).outcome,
      case .listCreated(let home) = try await save(.createList(name: "Home", systemImage: "house"), in: library).outcome
    else { return XCTFail("The lists were not created") }

    let commands: [SnipLibraryCommand] = [
      .updateList(id: work.id, name: "Office", systemImage: "folder", color: .set(.blue)),
      .moveList(id: home.id, before: work.id),
      .setDone(ids: ids, done: true),
      .setPinned(ids: ids, pinned: true),
      .setPinned(ids: ids, pinned: false),
      .place(ids: snips.map(\.id).reversed(), in: work.id, before: nil, basedOn: .manual),
      .place(ids: [snips[3].id], in: work.id, before: snips[900].id, basedOn: .manual),
      .update(id: snips[0].id, content: "With a file", attachmentURLs: [file], expectedUpdatedAt: nil, now: Date()),
      .update(id: snips[0].id, content: "Without it", attachmentURLs: [], expectedUpdatedAt: nil, now: Date()),
      .merge(ids: [snips[10].id, snips[11].id], now: Date()),
      .batch([edit(snips[12].id, "Batched"), .setDone(ids: [snips[13].id], done: true), add("In a batch")]),
      .deleteList(id: home.id),
      .delete(ids: ids),
      .restore(snips: snips),
    ]
    for command in commands { _ = try await save(command, in: library) }
    let restored = try await library.checkedSnapshot(sortedBy: .manual)
    XCTAssertTrue(ids.isSubset(of: Set(restored.snips.map(\.id))))
  }

  func testAWriteGivesEverySnipAnOrderRecordAndRemovesUnusedOnes() async throws {
    let library = try await makeLibrary(count: 6)
    let before = try await library.checkedSnapshot(sortedBy: .manual)
    let missing = StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: before.snips[2].id)
    let unused = UUID()
    try await change(library) { context in
      for record in try context.fetch(FetchDescriptor<StoredLibraryMetadataRecord>())
      where record.id == missing { context.delete(record) }
      context.insert(StoredLibraryMetadataRecord(
        kind: .snip, domainID: unused, orderKey: SnipOrderKey(rawDigits: [7])))
    }

    let update = try await library.perform(edit(before.snips[4].id, "Edited"), sortedBy: .manual)

    let rows = try await storedRows(library)
    let expected = Dictionary(uniqueKeysWithValues: update.snapshot.snips.map {
      (StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: $0.id), $0.manualSortKey.data)
    } + update.snapshot.lists.map {
      (StoredLibraryMetadataRecord.identifier(kind: .list, domainID: $0.id), $0.sortKey.data)
    })
    XCTAssertEqual(rows.metadata.mapValues(\.orderKeyData), expected)
  }

  func testAStoreWithTheSameRowTwiceRefusesChanges() async throws {
    for table in ["SNIP", "LIST", "ATTACHMENT", "SNIPPIN", "SNIPDONE", "LIBRARYMETADATA", "REFERENCE"] {
      let library = try await makeLibrary(count: 3)
      let file = root.appendingPathComponent("note.txt")
      try Data("note".utf8).write(to: file)
      let snips = try await library.checkedSnapshot(sortedBy: .manual).snips
      _ = try await library.perform(.batch([
        .update(id: snips[0].id, content: "With a file", attachmentURLs: [file], expectedUpdatedAt: nil, now: Date()),
        .setPinned(ids: [snips[1].id], pinned: true),
        .setDone(ids: [snips[2].id], done: true),
      ]), sortedBy: .manual)
      let name = table == "REFERENCE" ? "ZSTOREDSNIPATTACHMENTREFERENCE" : "ZSTORED\(table)RECORD"
      try StoreSQL.duplicateFirstRow(of: name, on: storeURL)

      do {
        _ = try await library.perform(edit(snips[1].id, "Refused"), sortedBy: .manual)
        XCTFail("\(table): a store with duplicate rows must refuse the change")
      } catch {
        XCTAssertEqual(error as? SnipLibraryError, .invalidStore, table)
      }
      let contents = try await storedContents(library)
      XCTAssertFalse(contents.contains("Refused"), table)
      try FileManager.default.removeItem(at: root)
    }
  }

  // MARK: Helpers

  private struct Touched: Equatable {
    var inserted = 0
    var changed = 0
    var deleted = 0
  }

  private func makeLibrary(count: Int) async throws -> SwiftDataSnipLibrary {
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let snips = (0..<count).map { index in
      Snip(
        createdAt: Date(timeIntervalSince1970: Double(1_700_000_000 + index)),
        content: "Snip \(index)", origin: .quickEntry, manualSortKey: .legacy(Int64(index)))
    }
    _ = try await library.perform(.restore(snips: snips), sortedBy: .manual)
    return library
  }

  /// Runs a command and checks that a library opened afterwards reads what the command returned.
  private func save(
    _ command: SnipLibraryCommand, in library: SwiftDataSnipLibrary, line: UInt = #line
  ) async throws -> SnipLibraryUpdate {
    let update = try await library.perform(command, sortedBy: .manual)
    let expected = try await library.archive()
    let reopened = try await SwiftDataSnipLibrary(storeURL: storeURL).archive()
    let snapshot = try await SwiftDataSnipLibrary(storeURL: storeURL).checkedSnapshot(sortedBy: .manual)
    XCTAssertTrue(snapshot == update.snapshot, "\(command)".prefix(80).description, line: line)
    XCTAssertEqual(reopened.seenRequestIDs, expected.seenRequestIDs, line: line)
    return update
  }

  private func storedRows(_ library: SwiftDataSnipLibrary) async throws -> StoredLibraryRows {
    let container = await library.container
    return try StoredLibraryRows(
      context: SwiftDataSnipLibrary.makeContext(container: try XCTUnwrap(container)))
  }

  private func storedContents(_ library: SwiftDataSnipLibrary) async throws -> [String] {
    let container = await library.container
    let context = SwiftDataSnipLibrary.makeContext(container: try XCTUnwrap(container))
    return try context.fetch(FetchDescriptor<StoredSnipRecord>()).map(\.content)
  }

  private func change(
    _ library: SwiftDataSnipLibrary, _ edit: (ModelContext) throws -> Void
  ) async throws {
    let container = await library.container
    let context = SwiftDataSnipLibrary.makeContext(container: try XCTUnwrap(container))
    try edit(context)
    try context.save()
  }

  private func add(_ content: String) -> SnipLibraryCommand {
    .add(content: content, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
      attachmentURLs: [], requestID: UUID(), now: Date())
  }

  private func edit(_ id: UUID, _ content: String) -> SnipLibraryCommand {
    .update(id: id, content: content, attachmentURLs: nil, expectedUpdatedAt: nil, now: Date())
  }
}
