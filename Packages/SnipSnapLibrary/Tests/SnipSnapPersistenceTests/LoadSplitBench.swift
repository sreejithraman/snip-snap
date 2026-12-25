import CoreData
import Darwin
import Foundation
import SQLite3
import SnipSnapCore
import SwiftData
import XCTest

@testable import SnipSnapPersistence

/// Throwaway W13 benchmark: where one library load goes, and what cheaper reads cost.
final class LoadSplitBench: XCTestCase {
  func testSplit() async throws {
    let sizes = (ProcessInfo.processInfo.environment["BENCH_SIZES"] ?? "100")
      .split(separator: ",").compactMap { Int($0) }
    for count in sizes { try await run(count) }
  }

  private func run(_ count: Int) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("LoadSplit-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("snips.store")
    try await seed(url, count: count)
    let rounds = count >= 5_000 ? 8 : 12
    let bench = Rounds(count: count)

    // Keep one container open, as an app library does.
    let container = try SwiftDataSnipLibrary.makeContainer(storeURL: url)
    let expected = try SwiftDataSnipLibrary.load(context: fresh(container), seenRequestIDs: []).state
    XCTAssertEqual(expected.snips.count, count)
    let history = try historyRows(url)
    report("STORE n=\(count) bytes=\(fileSize(url)) wal=\(fileSize(url, "-wal")) requests=\(expected.seenRequestIDs.count) \(history)")

    addSplit(bench, container, count: count)
    try addCandidates(bench, container, url, expected: expected)
    try addRevisionChecks(bench, container, url)
    for round in 0..<rounds { try bench.run(round) }
    bench.finish()

    try writes(container, url, count: count)
    try fingerprints(url, count: count)
    try await actions(root, url, count: count)
  }

  private func seed(_ url: URL, count: Int) async throws {
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let snips = (0..<count).map { index in
      Snip(
        createdAt: base.addingTimeInterval(Double(index)),
        content: "Synthetic snip \(index). " + String(repeating: "Some saved text. ", count: 12),
        origin: index % 3 == 0 ? .selection : .quickEntry,
        source: index % 3 == 0 ? SnipSource(applicationName: "Editor", windowTitle: "Window \(index)", url: nil) : nil,
        isDone: index % 10 == 1,
        doneAt: index % 10 == 1 ? base.addingTimeInterval(Double(index) + 60) : nil,
        pinnedAt: index % 100 == 0 ? base.addingTimeInterval(Double(index)) : nil,
        manualSortKey: .legacy(Int64(index)),
        attachments: index % 25 == 2
          ? [SnipAttachment(id: UUID(), fileName: "a.txt", relativePath: "\(UUID())/a.txt", contentType: "public.plain-text", byteCount: 4)]
          : [])
    }
    let library = try SwiftDataSnipLibrary(storeURL: url)
    _ = try await library.perform(.restore(snips: snips), sortedBy: .manual)
    _ = try await library.perform(add("Settles the request rows"), sortedBy: .manual)
    let extra = try await library.checkedSnapshot(sortedBy: .manual).snips.first { $0.content.hasPrefix("Settles") }
    _ = try await library.perform(.delete(ids: [try XCTUnwrap(extra).id]), sortedBy: .manual)
  }

  private func fresh(_ container: ModelContainer) -> ModelContext {
    SwiftDataSnipLibrary.makeContext(container: container)
  }

  // MARK: One load, step by step

  private func addSplit(_ bench: Rounds, _ container: ModelContainer, count: Int) {
    bench.add("load") { [self] in
      try SwiftDataSnipLibrary.load(context: fresh(container), seenRequestIDs: []).state.snips.count
    }
    bench.addSection("split") { [self] mark in
      let context = fresh(container)
      mark("context", 1)
      let snips = try context.fetch(FetchDescriptor<StoredSnipRecord>())
      mark("fetch.snips", snips.count)
      let lists = try context.fetch(FetchDescriptor<StoredListRecord>())
      mark("fetch.lists", lists.count)
      let attachments = try context.fetch(FetchDescriptor<StoredAttachmentRecord>())
      mark("fetch.attachments", attachments.count)
      let references = try context.fetch(FetchDescriptor<StoredSnipAttachmentReference>())
      mark("fetch.references", references.count)
      let requests = try context.fetch(FetchDescriptor<StoredRequestRecord>())
      mark("fetch.requests", requests.count)
      let metadata = try context.fetch(FetchDescriptor<StoredLibraryMetadataRecord>())
      mark("fetch.metadata", metadata.count)
      let pins = try context.fetch(FetchDescriptor<StoredSnipPinRecord>())
      mark("fetch.pins", pins.count)
      let done = try context.fetch(FetchDescriptor<StoredSnipDoneRecord>())
      mark("fetch.done", done.count)

      var raw = RawRows()
      raw.snips = snips.map {
        RawSnip(id: $0.id, requestID: $0.requestID, createdAt: $0.createdAt, updatedAt: $0.updatedAt,
          content: $0.content, origin: $0.origin, app: $0.sourceApplicationName, window: $0.sourceWindowTitle,
          url: $0.sourceURL, listID: $0.listID, isDone: $0.isDone, position: $0.manualPosition)
      }
      mark("read.snips", raw.snips.count)
      raw.lists = lists.map { RawList(id: $0.id, name: $0.name, image: $0.systemImage, color: $0.colorPresetID, position: $0.position) }
      mark("read.lists", raw.lists.count)
      raw.attachments = attachments.map {
        SnipAttachment(id: $0.id, fileName: $0.fileName, relativePath: $0.relativePath, contentType: $0.contentType, byteCount: $0.byteCount)
      }
      mark("read.attachments", raw.attachments.count)
      raw.references = references.map { ($0.snipID, $0.attachmentID, $0.position) }
      mark("read.references", raw.references.count)
      raw.requests = requests.map(\.id)
      mark("read.requests", raw.requests.count)
      raw.metadata = metadata.map { ($0.id, $0.orderKeyData, $0.desiredName) }
      mark("read.metadata", raw.metadata.count)
      raw.pins = pins.map { ($0.id, $0.pinnedAt) }
      mark("read.pins", raw.pins.count)
      raw.done = done.map { ($0.id, $0.doneAt) }
      mark("read.done", raw.done.count)

      let parts = try raw.build()
      mark("build.structs", parts.snips.count)
      let state = SnipLibraryState(snips: parts.snips, lists: parts.lists, seenRequestIDs: parts.requests)
      mark("build.state", state.snips.count)
      try SwiftDataSnipLibrary.validate(state)
      mark("validate", 1)
      let manual = state.allSnips(sortMode: .manual)
      mark("sort.manual", manual.count)
      let newest = state.allSnips(sortMode: .chronological)
      mark("sort.newest", newest.count)
      var changed = state
      changed.snips[changed.snips.count - 1].content += "x"
      let copy = changed.snips.map { $0 }
      mark("copy", copy.count)
      XCTAssertTrue(copy != state.snips)
      mark("compare", 1)
    }
  }

  // MARK: Cheaper reads

  private func addCandidates(
    _ bench: Rounds, _ container: ModelContainer, _ url: URL, expected: SnipLibraryState
  ) throws {
    func check(_ state: SnipLibraryState) throws -> Int {
      XCTAssertTrue(LoadProbe.same(state, expected))
      return state.snips.count
    }
    bench.add("swiftdata.partial") { [self] in
      let context = fresh(container)
      var metadata = FetchDescriptor<StoredLibraryMetadataRecord>()
      metadata.propertiesToFetch = [\.id, \.orderKeyData, \.desiredName]
      let rows = try context.fetch(metadata)
      var total = 0
      for row in rows { total += row.orderKeyData.count }
      return total
    }
    bench.add("swiftdata.full-metadata") { [self] in
      var total = 0
      for row in try fresh(container).fetch(FetchDescriptor<StoredLibraryMetadataRecord>()) { total += row.orderKeyData.count }
      return total
    }
    bench.add("coredata.model") {
      try CoreDataRows.model().entities.count
    }
    bench.add("coredata.open") {
      try CoreDataRows(url).stores
    }
    let reader = try CoreDataRows(url)
    let description = try reader.describe()
    report("COREDATA \(description)")
    bench.addSection("coredata") { mark in
      let context = reader.newContext()
      var raw = RawRows()
      raw.snips = try reader.snips(context)
      mark("snips", raw.snips.count)
      raw.requests = try reader.requests(context)
      mark("requests", raw.requests.count)
      raw.metadata = try reader.metadata(context)
      mark("metadata", raw.metadata.count)
      try reader.rest(context, &raw)
      mark("rest", raw.lists.count)
      let state = try raw.state()
      mark("build", state.snips.count)
    }
    bench.add("coredata.dictionaries.warm", prepare: {}, check: check) {
      try reader.read(reader.newContext()).state()
    }
    bench.add("coredata.dictionaries.opened", prepare: {}, check: check) {
      let reader = try CoreDataRows(url)
      return try reader.read(reader.newContext()).state()
    }
    bench.add("sqlite", prepare: {}, check: check) {
      try SQLiteRows.read(url).state()
    }
    bench.add("swiftdata.load", prepare: {}, check: check) { [self] in
      try SwiftDataSnipLibrary.load(context: fresh(container), seenRequestIDs: []).state
    }
    bench.add("open-and-load") {
      let own = try SwiftDataSnipLibrary.makeContainer(storeURL: url)
      return try SwiftDataSnipLibrary.load(
        context: SwiftDataSnipLibrary.makeContext(container: own), seenRequestIDs: []).state.snips.count
    }
    bench.add("open-only") {
      let own = try SwiftDataSnipLibrary.makeContainer(storeURL: url)
      return own.configurations.count
    }
  }

  private func addRevisionChecks(_ bench: Rounds, _ container: ModelContainer, _ url: URL) throws {
    let last = try newestTransaction(fresh(container))
    report("HISTORY newest=\(last.map { "\($0.transactionIdentifier) changes=\($0.changes.count)" } ?? "none")")
    if let token = last?.token {
      bench.add("revision.history-since-token", mayBeEmpty: true) { [self] in
        try fresh(container).fetchHistory(
          HistoryDescriptor<DefaultHistoryTransaction>(predicate: #Predicate { $0.token > token })).count
      }
      bench.add("revision.history-newest") { [self] in
        try newestTransaction(fresh(container)) == nil ? 0 : 1
      }
    }
    let reader = try CoreDataRows(url)
    bench.add("revision.coredata-token") { reader.token() == nil ? 0 : 1 }
    bench.add("revision.stat") { Fingerprint(url).parts.count }
  }

  private func newestTransaction(_ context: ModelContext) throws -> DefaultHistoryTransaction? {
    var descriptor = HistoryDescriptor<DefaultHistoryTransaction>(
      sortBy: [SortDescriptor(\DefaultHistoryTransaction.transactionIdentifier, order: .reverse)])
    descriptor.fetchLimit = 1
    return try context.fetchHistory(descriptor).first
  }

  // MARK: Writes

  private func writes(_ container: ModelContainer, _ url: URL, count: Int) throws {
    let bench = Rounds(count: count)
    for skips in [false, true] {
      let name = skips ? "write.skip-equal" : "write"
      bench.addSection(name) { [self] mark in
        LoadProbe.skipsEqualUpdates = skips
        defer { LoadProbe.skipsEqualUpdates = false }
        let context = fresh(container)
        let loaded = try SwiftDataSnipLibrary.load(context: context, seenRequestIDs: [])
        mark("load", loaded.state.snips.count)
        var state = loaded.state
        let target = state.snips[count / 2].id
        _ = try state.perform(edit(target), prepareAttachments: { _, _ in [] }, pruneAttachments: { _, _ in })
        mark("command", 1)
        XCTAssertTrue(state.snips != loaded.state.snips)
        mark("compare", 1)
        try SwiftDataSnipLibrary.applyChanges(from: loaded, to: state, context: context)
        mark("apply", 1)
        let changed = context.changedModelsArray.count
        mark("changed-models", changed)
        let before = try Self.historyChanges(url)
        mark("count-history", 1)
        try context.save()
        mark("save", 1)
        let after = try Self.historyChanges(url)
        report("WRITE n=\(count) \(name) changed_models=\(changed) history_rows_added=\(after - before) wal=\(fileSize(url, "-wal"))")
        mark("count-history-again", 1)
      }
    }
    // Only the edited snip and its metadata are fetched as objects.
    let reader = try CoreDataRows(url)
    bench.addSection("write.targeted") { [self] mark in
      let state = try reader.read(reader.newContext()).state()
      mark("load", state.snips.count)
      var next = state
      let id = state.snips[count / 2].id
      _ = try next.perform(edit(id), prepareAttachments: { _, _ in [] }, pruneAttachments: { _, _ in })
      mark("command", 1)
      let snip = try XCTUnwrap(next.snips.first { $0.id == id })
      let context = fresh(container)
      let record = try XCTUnwrap(context.fetch(FetchDescriptor<StoredSnipRecord>(predicate: #Predicate { $0.id == id })).first)
      mark("fetch", 1)
      record.update(from: snip)
      try context.setSnipPinnedAt(snip.pinnedAt, id: id)
      mark("apply", 1)
      try context.save()
      mark("save", 1)
      let seen = try reader.read(reader.newContext()).state()
      XCTAssertEqual(seen.snips.first { $0.id == id }?.content, snip.content)
      mark("reread", 1)
    }
    for round in 0..<(count >= 5_000 ? 6 : 10) { try bench.run(round) }
    bench.finish()
  }

  // MARK: What a file fingerprint sees

  private func fingerprints(_ url: URL, count: Int) throws {
    guard count <= 1_000 else { return }
    func step(_ name: String, _ body: () throws -> Void) throws {
      let before = Fingerprint(url)
      let token = try CoreDataRows(url).token().map(String.init(describing:)) ?? "none"
      let middle = Fingerprint(url)
      try body()
      let after = Fingerprint(url)
      let next = try CoreDataRows(url).token().map(String.init(describing:)) ?? "none"
      report("FINGERPRINT \(name) changed=\(middle != after) by-coredata-open=\(before != middle) token_changed=\(token != next) | \(middle) -> \(after)")
    }
    let sleepy = { Thread.sleep(forTimeInterval: 0.05) }
    sleepy()
    let held = try SwiftDataSnipLibrary.makeContainer(storeURL: url)
    func edit(_ container: ModelContainer) throws {
      let context = SwiftDataSnipLibrary.makeContext(container: container)
      let record = try XCTUnwrap(context.fetch(FetchDescriptor<StoredSnipRecord>()).first)
      record.content += "."
      try context.save()
    }
    try step("load with a held container") {
      _ = try SwiftDataSnipLibrary.load(context: SwiftDataSnipLibrary.makeContext(container: held), seenRequestIDs: [])
    }
    try step("open, load, close beside it") {
      let own = try SwiftDataSnipLibrary.makeContainer(storeURL: url)
      _ = try SwiftDataSnipLibrary.load(context: SwiftDataSnipLibrary.makeContext(container: own), seenRequestIDs: [])
    }
    try step("edit with the held container") { try edit(held) }
    try step("edit from a second container, then close it") {
      try edit(try SwiftDataSnipLibrary.makeContainer(storeURL: url))
    }
    try step("sqlite3 process edits in place") {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
      process.arguments = [url.path, "UPDATE ZSTOREDSNIPRECORD SET ZCONTENT = ZCONTENT || '!' WHERE Z_PK = (SELECT MIN(Z_PK) FROM ZSTOREDSNIPRECORD);"]
      try process.run()
      process.waitUntilExit()
      XCTAssertEqual(process.terminationStatus, 0)
    }
    withExtendedLifetime(held) {}
  }

  // MARK: Whole library actions

  private func actions(_ root: URL, _ url: URL, count: Int) async throws {
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let snips = try await library.checkedSnapshot(sortedBy: .manual).snips
    var samples: [String: [Double]] = [:]
    func time(_ name: String, _ index: Int, _ body: () async throws -> Void) async throws {
      let start = cpu()
      try await body()
      if index > 0 { samples[name, default: []].append(cpu() - start) }
    }
    for index in 0..<(count >= 5_000 ? 6 : 10) {
      try await time("action.read", index) {
        let read = try await library.checkedSnapshot(sortedBy: .chronological)
        XCTAssertGreaterThanOrEqual(read.snips.count, count)
      }
      try await time("action.open-read-close", index) {
        let own = try SwiftDataSnipLibrary(storeURL: url, readsOnOpen: false)
        let read = try await own.checkedSnapshot(sortedBy: .chronological)
        XCTAssertGreaterThanOrEqual(read.snips.count, count)
      }
      try await time("action.edit", index) {
        let update = try await library.perform(edit(snips[index].id), sortedBy: .manual)
        XCTAssertGreaterThanOrEqual(update.snapshot.snips.count, count)
      }
      try await time("action.add", index) {
        _ = try await library.perform(add("Added \(index)"), sortedBy: .manual)
      }
      try await time("action.done", index) {
        let id = snips[snips.count / 2 + index].id
        _ = try await library.perform(.setDone(ids: [id], done: !snips[snips.count / 2 + index].isDone), sortedBy: .manual)
      }
    }
    for (name, values) in samples.sorted(by: { $0.key < $1.key }) {
      report("BENCH n=\(count) step=\(name) cpu_ms=\(f(median(values))) min=\(f(values.min()!)) runs=\(values.count)")
    }
  }

  private func add(_ content: String) -> SnipLibraryCommand {
    .add(content: content, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
      attachmentURLs: [], requestID: UUID(), now: Date())
  }
  private func edit(_ id: UUID) -> SnipLibraryCommand {
    .update(id: id, content: "Edited \(UUID())", attachmentURLs: nil, expectedUpdatedAt: nil, now: Date())
  }

  private func historyRows(_ url: URL) throws -> String {
    var values: [String] = []
    for table in ["ATRANSACTION", "ACHANGE"] {
      try SQLiteRows.withDatabase(url) { database in
        try SQLiteRows.query(database, "SELECT COUNT(*) FROM \(table)") { values.append("\(table)=\(sqlite3_column_int64($0, 0))") }
      }
    }
    return values.joined(separator: " ")
  }
  private static func historyChanges(_ url: URL) throws -> Int64 {
    var value: Int64 = -1
    try SQLiteRows.withDatabase(url) { database in
      try SQLiteRows.query(database, "SELECT COUNT(*) FROM ACHANGE") { value = sqlite3_column_int64($0, 0) }
    }
    return value
  }
}

private func fileSize(_ url: URL, _ suffix: String = "") -> Int {
  var info = stat()
  return stat(url.path + suffix, &info) == 0 ? Int(info.st_size) : -1
}

private struct Fingerprint: Equatable, CustomStringConvertible {
  var parts: [String]
  init(_ url: URL) {
    parts = ["", "-wal"].map { suffix in
      var info = stat()
      guard stat(url.path + suffix, &info) == 0 else { return "missing" }
      return "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec % 1000).\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec % 1000).\(info.st_ctimespec.tv_nsec)"
    }
  }
  var description: String { parts.joined(separator: " / ") }
}

// MARK: Rows without SwiftData objects

private struct RawSnip {
  var id: UUID, requestID: UUID, createdAt: Date, updatedAt: Date
  var content: String, origin: String, app: String?, window: String?, url: String?
  var listID: UUID, isDone: Bool, position: Int64
}
private struct RawList { var id: UUID, name: String, image: String, color: String?, position: Int }

private struct RawRows {
  var snips: [RawSnip] = []
  var lists: [RawList] = []
  var attachments: [SnipAttachment] = []
  var references: [(snip: UUID, attachment: UUID, position: Int)] = []
  var requests: [UUID] = []
  var metadata: [(id: String, key: Data, name: String?)] = []
  var pins: [(UUID, Date)] = []
  var done: [(UUID, Date)] = []

  func build() throws -> (snips: [Snip], lists: [SnipList], requests: Set<UUID>) {
    let pinsByID = Dictionary(uniqueKeysWithValues: pins)
    let doneByID = Dictionary(uniqueKeysWithValues: done)
    let metadataByID = Dictionary(uniqueKeysWithValues: metadata.map { ($0.id, $0) })
    let attachmentsByID = Dictionary(uniqueKeysWithValues: attachments.map { ($0.id, $0) })
    let referencesBySnip = Dictionary(grouping: references, by: \.snip)
    let built = try snips.map { row in
      guard let origin = SnipOrigin(rawValue: row.origin) else { throw SnipLibraryError.invalidStore }
      return Snip(
        id: row.id, requestID: row.requestID, createdAt: row.createdAt, updatedAt: row.updatedAt,
        content: row.content, origin: origin,
        source: StoredSnipRecord.PersistedSource(applicationName: row.app, windowTitle: row.window, url: row.url)
          .decoded(origin: origin),
        listID: row.listID, isDone: row.isDone, doneAt: doneByID[row.id], pinnedAt: pinsByID[row.id],
        manualPosition: row.position,
        manualSortKey: try metadataByID[StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: row.id)]
          .map { try SnipOrderKey(data: $0.key) },
        attachments: try (referencesBySnip[row.id] ?? []).sorted { $0.position < $1.position }.map {
          guard let attachment = attachmentsByID[$0.attachment] else { throw SnipLibraryError.invalidStore }
          return attachment
        })
    }
    let builtLists = try lists.map { row in
      let extra = metadataByID[StoredLibraryMetadataRecord.identifier(kind: .list, domainID: row.id)]
      return SnipList(id: row.id, desiredName: extra?.name ?? row.name, resolvedName: row.name,
        systemImage: row.image, color: row.color.flatMap(SnipListColorPreset.init(rawValue:)),
        sortKey: try extra.map { try SnipOrderKey(data: $0.key) } ?? .legacy(Int64(row.position)))
    }
    return (built, builtLists, Set(requests).union(built.map(\.requestID)))
  }

  func state() throws -> SnipLibraryState {
    let parts = try build()
    return SnipLibraryState(snips: parts.snips, lists: parts.lists, seenRequestIDs: parts.requests)
  }
}

private struct CoreDataRows {
  struct Failure: Error { let message: String }
  let coordinator: NSPersistentStoreCoordinator
  var stores: Int { coordinator.persistentStores.count }

  static func model() throws -> NSManagedObjectModel {
    guard let model = NSManagedObjectModel.makeManagedObjectModel(for: Schema(versionedSchema: SnipSnapSchemaV10.self))
    else { throw Failure(message: "no model") }
    return model
  }

  init(_ url: URL) throws {
    coordinator = NSPersistentStoreCoordinator(managedObjectModel: try Self.model())
    _ = try coordinator.addPersistentStore(
      ofType: NSSQLiteStoreType, configurationName: nil, at: url,
      options: [
        NSReadOnlyPersistentStoreOption: true,
        NSMigratePersistentStoresAutomaticallyOption: false,
        NSPersistentHistoryTrackingKey: true,
      ])
  }

  func newContext() -> NSManagedObjectContext {
    let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
    context.persistentStoreCoordinator = coordinator
    context.undoManager = nil
    return context
  }

  func token() -> NSPersistentHistoryToken? { coordinator.currentPersistentHistoryToken(fromStores: nil) }

  func describe() throws -> String {
    let entity = coordinator.managedObjectModel.entitiesByName["StoredSnipRecord"]
    let types = entity?.attributesByName.map { "\($0.key):\($0.value.attributeType.rawValue)" }.sorted() ?? []
    let first = try rows(newContext(), "StoredSnipRecord", ["id", "createdAt", "isDone", "content"]).first
    return "\(types.joined(separator: ",")) first=\(first.map { row in row.allKeys.map { "\($0)=\(type(of: row[$0]!))" }.joined(separator: ",") } ?? "none")"
  }

  func rows(_ context: NSManagedObjectContext, _ entity: String, _ names: [String]) throws -> [NSDictionary] {
    try context.performAndWait {
      let request = NSFetchRequest<NSDictionary>(entityName: entity)
      request.resultType = .dictionaryResultType
      request.propertiesToFetch = names
      return try context.fetch(request)
    }
  }

  private func value<T>(_ row: NSDictionary, _ key: String) throws -> T {
    guard let value = row[key] as? T else { throw Failure(message: "\(key) is \(String(describing: row[key]))") }
    return value
  }

  func snips(_ context: NSManagedObjectContext) throws -> [RawSnip] {
    try rows(context, "StoredSnipRecord", ["id", "requestID", "createdAt", "updatedAt", "content", "origin",
      "sourceApplicationName", "sourceWindowTitle", "sourceURL", "listID", "isDone", "manualPosition"]).map { row in
      RawSnip(id: try value(row, "id"), requestID: try value(row, "requestID"),
        createdAt: try value(row, "createdAt"), updatedAt: try value(row, "updatedAt"),
        content: try value(row, "content"), origin: try value(row, "origin"),
        app: row["sourceApplicationName"] as? String, window: row["sourceWindowTitle"] as? String,
        url: row["sourceURL"] as? String, listID: try value(row, "listID"),
        isDone: try value(row, "isDone"), position: try value(row, "manualPosition"))
    }
  }
  func requests(_ context: NSManagedObjectContext) throws -> [UUID] {
    try rows(context, "StoredRequestRecord", ["id"]).map { try value($0, "id") }
  }
  func metadata(_ context: NSManagedObjectContext) throws -> [(id: String, key: Data, name: String?)] {
    try rows(context, "StoredLibraryMetadataRecord", ["id", "orderKeyData", "desiredName"]).map {
      (try value($0, "id"), try value($0, "orderKeyData"), $0["desiredName"] as? String)
    }
  }
  func rest(_ context: NSManagedObjectContext, _ raw: inout RawRows) throws {
    raw.lists = try rows(context, "StoredListRecord", ["id", "name", "systemImage", "colorPresetID", "position"]).map {
      RawList(id: try value($0, "id"), name: try value($0, "name"), image: try value($0, "systemImage"),
        color: $0["colorPresetID"] as? String, position: try value($0, "position"))
    }
    raw.attachments = try rows(context, "StoredAttachmentRecord", ["id", "fileName", "relativePath", "contentType", "byteCount"]).map {
      SnipAttachment(id: try value($0, "id"), fileName: try value($0, "fileName"), relativePath: try value($0, "relativePath"),
        contentType: $0["contentType"] as? String, byteCount: try value($0, "byteCount"))
    }
    raw.references = try rows(context, "StoredSnipAttachmentReference", ["snipID", "attachmentID", "position"]).map {
      (try value($0, "snipID"), try value($0, "attachmentID"), try value($0, "position"))
    }
    raw.pins = try rows(context, "StoredSnipPinRecord", ["id", "pinnedAt"]).map { (try value($0, "id"), try value($0, "pinnedAt")) }
    raw.done = try rows(context, "StoredSnipDoneRecord", ["id", "doneAt"]).map { (try value($0, "id"), try value($0, "doneAt")) }
  }
  func read(_ context: NSManagedObjectContext) throws -> RawRows {
    var raw = RawRows()
    raw.snips = try snips(context)
    raw.requests = try requests(context)
    raw.metadata = try metadata(context)
    try rest(context, &raw)
    return raw
  }
}

private enum SQLiteRows {
  struct Failure: Error { let message: String }

  static func withDatabase(_ url: URL, _ work: (OpaquePointer) throws -> Void) throws {
    var database: OpaquePointer?
    defer { sqlite3_close(database) }
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
      throw Failure(message: "cannot open the store")
    }
    sqlite3_busy_timeout(database, 5_000)
    try work(database)
  }

  static func query(_ database: OpaquePointer, _ sql: String, _ row: (OpaquePointer) -> Void) throws {
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw Failure(message: "\(sql): \(String(cString: sqlite3_errmsg(database)))")
    }
    while sqlite3_step(statement) == SQLITE_ROW { row(statement) }
  }

  static func read(_ url: URL) throws -> RawRows {
    var raw = RawRows()
    func uuid(_ row: OpaquePointer, _ column: Int32) -> UUID {
      guard sqlite3_column_bytes(row, column) == 16, let bytes = sqlite3_column_blob(row, column) else { return UUID() }
      return UUID(uuid: bytes.loadUnaligned(as: uuid_t.self))
    }
    func text(_ row: OpaquePointer, _ column: Int32) -> String? { sqlite3_column_text(row, column).map { String(cString: $0) } }
    func date(_ row: OpaquePointer, _ column: Int32) -> Date { Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, column)) }
    try withDatabase(url) { database in
      try query(database, "SELECT ZID, ZREQUESTID, ZCREATEDAT, ZUPDATEDAT, ZCONTENT, ZORIGIN, ZSOURCEAPPLICATIONNAME, ZSOURCEWINDOWTITLE, ZSOURCEURL, ZLISTID, ZISDONE, ZMANUALPOSITION FROM ZSTOREDSNIPRECORD") {
        raw.snips.append(RawSnip(id: uuid($0, 0), requestID: uuid($0, 1), createdAt: date($0, 2), updatedAt: date($0, 3),
          content: text($0, 4) ?? "", origin: text($0, 5) ?? "", app: text($0, 6), window: text($0, 7), url: text($0, 8),
          listID: uuid($0, 9), isDone: sqlite3_column_int64($0, 10) != 0, position: sqlite3_column_int64($0, 11)))
      }
      try query(database, "SELECT ZID, ZNAME, ZSYSTEMIMAGE, ZCOLORPRESETID, ZPOSITION FROM ZSTOREDLISTRECORD") {
        raw.lists.append(RawList(id: uuid($0, 0), name: text($0, 1) ?? "", image: text($0, 2) ?? "", color: text($0, 3), position: Int(sqlite3_column_int64($0, 4))))
      }
      try query(database, "SELECT ZID, ZFILENAME, ZRELATIVEPATH, ZCONTENTTYPE, ZBYTECOUNT FROM ZSTOREDATTACHMENTRECORD") {
        raw.attachments.append(SnipAttachment(id: uuid($0, 0), fileName: text($0, 1) ?? "", relativePath: text($0, 2) ?? "", contentType: text($0, 3), byteCount: sqlite3_column_int64($0, 4)))
      }
      try query(database, "SELECT ZSNIPID, ZATTACHMENTID, ZPOSITION FROM ZSTOREDSNIPATTACHMENTREFERENCE") {
        raw.references.append((uuid($0, 0), uuid($0, 1), Int(sqlite3_column_int64($0, 2))))
      }
      try query(database, "SELECT ZID FROM ZSTOREDREQUESTRECORD") { raw.requests.append(uuid($0, 0)) }
      try query(database, "SELECT ZID, ZORDERKEYDATA, ZDESIREDNAME FROM ZSTOREDLIBRARYMETADATARECORD") {
        raw.metadata.append((text($0, 0) ?? "", Data(bytes: sqlite3_column_blob($0, 1), count: Int(sqlite3_column_bytes($0, 1))), text($0, 2)))
      }
      try query(database, "SELECT ZID, ZPINNEDAT FROM ZSTOREDSNIPPINRECORD") { raw.pins.append((uuid($0, 0), date($0, 1))) }
      try query(database, "SELECT ZID, ZDONEAT FROM ZSTOREDSNIPDONERECORD") { raw.done.append((uuid($0, 0), date($0, 1))) }
    }
    return raw
  }
}

// MARK: Timing

private func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6 }
private func f(_ value: Double) -> String { String(format: "%.2f", value) }
private func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
private func report(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

/// Runs every step once per round, reversing the order each round. The first round only warms up.
private final class Rounds {
  private let count: Int
  private var steps: [(inout [String: Double]) throws -> Void] = []
  private var samples: [String: [Double]] = [:]
  private var order: [String] = []

  init(count: Int) { self.count = count }

  func add(_ name: String, mayBeEmpty: Bool = false, _ body: @escaping () throws -> Int) {
    order.append(name)
    steps.append { times in
      let start = cpu()
      let work = try body()
      times[name] = cpu() - start
      XCTAssertTrue(mayBeEmpty || work > 0, "\(name) did nothing")
    }
  }
  func add<T>(_ name: String, prepare: @escaping () -> Void, check: @escaping (T) throws -> Int, _ body: @escaping () throws -> T) {
    order.append(name)
    steps.append { times in
      prepare()
      let start = cpu()
      let value = try body()
      times[name] = cpu() - start
      XCTAssertGreaterThan(try check(value), 0, "\(name) did nothing")
    }
  }
  func addSection(_ name: String, _ body: @escaping ((String, Int) -> Void) throws -> Void) {
    steps.append { [self] times in
      var found: [String: Double] = [:]
      var start = cpu()
      try body { part, work in
        let end = cpu()
        let key = "\(name).\(part)"
        if !order.contains(key) { order.append(key) }
        found[key] = end - start
        XCTAssertGreaterThan(work, 0, "\(key) did nothing")
        start = cpu()
      }
      times.merge(found) { $1 }
    }
  }
  func run(_ round: Int) throws {
    for step in round.isMultiple(of: 2) ? steps : steps.reversed() {
      var times: [String: Double] = [:]
      try step(&times)
      if round > 0 { for (key, value) in times { samples[key, default: []].append(value) } }
    }
  }
  func finish() {
    for name in order {
      guard let values = samples[name] else { continue }
      report("BENCH n=\(count) step=\(name) cpu_ms=\(f(median(values))) min=\(f(values.min()!)) runs=\(values.count)")
    }
  }
}
