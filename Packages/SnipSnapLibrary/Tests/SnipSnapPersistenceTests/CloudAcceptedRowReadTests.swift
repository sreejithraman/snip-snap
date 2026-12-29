import Foundation
import SnipSnapCore
import SnipSnapTestSupport
import SwiftData
import Synchronization
import XCTest

@testable import SnipSnapPersistence

/// Accepted records are read as plain rows. Those reads must match what SwiftData would return, in
/// the same order, and must refuse the same stores.
final class CloudAcceptedRowReadTests: XCTestCase {
  private static let table = "ZSTOREDCLOUDENTITYRECORD"
  private let account = CloudSyncNamespaceKey(rawValue: "private|account|1")
  private let otherAccount = CloudSyncNamespaceKey(rawValue: "private|account|10")
  private var oneRow: String {
    "WHERE Z_PK = (SELECT MIN(Z_PK) FROM \(Self.table) WHERE ZNAMESPACEKEY = '\(account.rawValue)')"
  }
  private var root: URL!
  private var storeURL: URL { root.appendingPathComponent("snips.store") }

  override func setUp() {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudAcceptedRowReadTests-\(UUID().uuidString)")
  }

  override func tearDown() { try? FileManager.default.removeItem(at: root) }

  func testReadsTheSameRecordsInTheSameOrderAsSwiftData() async throws {
    for seed in UInt64(1)...8 {
      let events = EventLog()
      let library = try await makeLibrary(seed: seed, diagnostics: events.recorder)
      for key in [account, otherAccount] {
        let objects = try await objectEntities(library, key)
        let (read, uses) = try await observe(library, key)
        XCTAssertEqual(read.readyEntities, objects.filter { !$0.isDeferred }, "seed \(seed)")
        XCTAssertEqual(read.deferredEntities, objects.filter(\.isDeferred), "seed \(seed)")
        XCTAssertEqual(objects.count, key == account ? 60 : 7, "seed \(seed)")
        XCTAssertEqual(read.conflicts.count, key == account ? 5 : 0, "seed \(seed)")
        XCTAssertEqual(uses, 0, "seed \(seed): no SwiftData object for a row")
        if key == account {
          XCTAssertTrue(objects.contains { $0.dependencyListID != nil })
          XCTAssertTrue(objects.contains { $0.dependencyListID == nil })
          XCTAssertTrue(objects.contains { $0.graphRepair != nil })
          XCTAssertTrue(objects.contains { $0.deferredLocalMutation != nil })
          XCTAssertTrue(objects.contains { !$0.isDeferred && $0.wasMaterializedBeforeDeferral })
          XCTAssertTrue(objects.contains(where: \.hasUnresolvedLegacyAbsence))
        }
      }
      XCTAssertEqual(events.all, [], "seed \(seed)")
      try FileManager.default.removeItem(at: root)
    }
  }

  func testAnAccountWithNoRecordsReadsAsEmpty() async throws {
    let library = try await makeLibrary(seed: 1)
    let read = try await library.cloudFullStorageSnapshot(
      namespaceKey: CloudSyncNamespaceKey(rawValue: "private|account"))
    XCTAssertEqual(read.readyEntities + read.deferredEntities, [])
  }

  func testARepeatedRecordIsRefused() async throws {
    let library = try await makeLibrary(seed: 2)
    try StoreSQL.duplicateFirstRow(of: Self.table, on: storeURL)
    let read = await result { try await library.cloudFullStorageSnapshot(namespaceKey: self.account) }
    XCTAssertThrowsError(try read.get()) { XCTAssertEqual($0 as? SnipLibraryError, .invalidStore) }
  }

  func testReadsDamagedRowsTheSameWayAsSwiftData() async throws {
    let first = oneRow
    let missing: [(name: String, sql: String, isReadable: Bool)] = [
      "DEPENDENCYLISTID", "DEFERREDMUTATIONDATA",
    ].map { ("missing \($0)", "UPDATE \(Self.table) SET Z\($0) = NULL \(first)", true) }
    let cases: [(name: String, sql: String, isReadable: Bool)] = missing + [
      ("empty record data", "UPDATE \(Self.table) SET ZSHADOWDATA = x'' \(first)", true),
      ("unknown kind", "UPDATE \(Self.table) SET ZKIND = 'folder' \(first)", false),
      ("invalid deferred change", "UPDATE \(Self.table) SET ZDEFERREDMUTATIONDATA = x'7B' \(first)", false),
      ("newer deferred change",
        "UPDATE \(Self.table) SET ZDEFERREDMUTATIONDATA = CAST('{\"storageVersion\":2}' AS BLOB) \(first)",
        false),
    ]
    // An open library may answer from values it already holds. A fresh one has to read the row.
    for (damage, reopens) in cases.flatMap({ [($0, false), ($0, true)] }) {
      let (sql, isReadable) = (damage.sql, damage.isReadable)
      let name = damage.name + (reopens ? ", reopened" : "")
      var library = try await makeLibrary(seed: 3)
      try StoreSQL.run([sql], on: storeURL)
      if reopens { library = try SwiftDataSnipLibrary(storeURL: storeURL) }
      let objects = await result { [library] in try await self.objectEntities(library, self.account) }
      let read = await result { [library] in try await library.cloudFullStorageSnapshot(namespaceKey: self.account) }
      switch (objects, read) {
      case (.success(let objects), .success(let read)):
        XCTAssertTrue(isReadable, name)
        XCTAssertEqual(objects.count, 60, name)
        XCTAssertEqual(read.readyEntities, objects.filter { !$0.isDeferred }, name)
        XCTAssertEqual(read.deferredEntities, objects.filter(\.isDeferred), name)
      case (.failure(let objects), .failure(let read)):
        XCTAssertFalse(isReadable, name)
        XCTAssertEqual(event(read), event(objects), name)
        XCTAssertEqual(String(reflecting: type(of: read)), String(reflecting: type(of: objects)), name)
        if damage.name == "unknown kind" {
          XCTAssertEqual(read as? SnipLibraryError, .invalidStore, name)
        }
      case (.success, .failure(let error)):
        XCTFail("\(name): only the row read failed, with \(error)")
      case (.failure(let error), .success):
        XCTFail("\(name): only SwiftData refused, with \(error)")
      }
      try FileManager.default.removeItem(at: root)
    }
  }

  /// Core Data leaves out the row or reads a made-up value, depending on the type.
  func testARecordWithoutARequiredValueIsRefused() async throws {
    for column in [
      "KIND", "ZONENAME", "OWNERNAME", "RECORDNAME", "SCHEMAVERSION", "ACCEPTEDDATA", "PRESENCEDATA",
      "SHADOWDATA", "SYSTEMFIELDS", "ISDEFERRED", "LOCALREVISION",
    ] {
      let library = try await makeLibrary(seed: 3)
      try StoreSQL.run(["UPDATE \(Self.table) SET Z\(column) = NULL \(oneRow)"], on: storeURL)
      let read = await result { try await library.cloudFullStorageSnapshot(namespaceKey: self.account) }
      XCTAssertThrowsError(try read.get(), column) {
        XCTAssertEqual($0 as? SnipLibraryError, .invalidStore, column)
      }
      try FileManager.default.removeItem(at: root)
    }
  }

  func testARecordWithoutAnIDIsRefusedInsteadOfCrashing() async throws {
    // The second row is damaged in another way too, which alone would fall back to SwiftData.
    for damage in ["", ", ZDEFERREDMUTATIONDATA = x'7B', ZKIND = 'folder'"] {
      let events = EventLog()
      let library = try await makeLibrary(seed: 4, diagnostics: events.recorder)
      try StoreSQL.run(["UPDATE \(Self.table) SET ZDOMAINID = NULL\(damage) \(oneRow)"], on: storeURL)
      let uses = Mutex(0)
      let read = await SnipStoreUse.$observer.withValue({ use in
        if use == .objectRead { uses.withLock { $0 += 1 } }
      }) { await result { try await library.cloudFullStorageSnapshot(namespaceKey: self.account) } }
      XCTAssertThrowsError(try read.get()) { XCTAssertEqual($0 as? SnipLibraryError, .invalidStore) }
      XCTAssertEqual(uses.withLock { $0 }, 0, "SwiftData crashes on a missing ID, so it is not asked")
      XCTAssertEqual(events.all, [])
      try FileManager.default.removeItem(at: root)
    }
  }

  func testTheReaderRefusesARevisionItCannotRepresent() async throws {
    let library = try await makeLibrary(seed: 4)
    let container = await library.container
    let reader = try StoredLibraryReader(container: try XCTUnwrap(container))
    XCTAssertEqual(try reader.acceptedEntities(namespaceKey: account.rawValue).count, 60)
    try StoreSQL.run(["UPDATE \(Self.table) SET ZLOCALREVISION = -1 \(oneRow)"], on: storeURL)
    XCTAssertThrowsError(try reader.acceptedEntities(namespaceKey: account.rawValue)) {
      XCTAssertTrue($0 is StoredLibraryReader.UnreadableRow)
    }
  }

  func testAReadThatFailsFallsBackToSwiftDataAndIsReported() async throws {
    let events = EventLog()
    let library = try await makeLibrary(seed: 5, diagnostics: events.recorder)
    let otherURL = root.appendingPathComponent("Other/snips.store")
    let other = try SwiftDataSnipLibrary(storeURL: otherURL)
    let otherContainer = await other.container
    await library.setReader(try StoredLibraryReader(container: try XCTUnwrap(otherContainer)))
    try StoreSQL.run(["DROP TABLE \(Self.table)"], on: otherURL)

    let objects = try await objectEntities(library, account)
    let (fallback, uses) = try await observe(library, account)
    XCTAssertEqual(fallback.readyEntities + fallback.deferredEntities,
      objects.filter { !$0.isDeferred } + objects.filter(\.isDeferred))
    XCTAssertEqual(uses, 1)
    XCTAssertEqual(events.all.map(\.operation), ["library.fast_read"])
    XCTAssertEqual(events.all.map(\.outcome), [.failed])

    let (next, nextUses) = try await observe(library, account)
    XCTAssertEqual(next, fallback)
    XCTAssertEqual(nextUses, 0, "The next read must use a new reader")
    XCTAssertEqual(events.all.count, 1)
  }

  func testAStoreThatCannotBeCheckedIsRefused() async throws {
    let events = EventLog()
    let library = try await makeLibrary(seed: 5, diagnostics: events.recorder)
    try StoreSQL.run(["DROP TABLE \(Self.table)"], on: storeURL)
    let read = await result { try await library.cloudFullStorageSnapshot(namespaceKey: self.account) }
    XCTAssertThrowsError(try read.get()) { XCTAssertEqual($0 as? SnipLibraryError, .storeUnavailable) }
    XCTAssertEqual(events.all.map(\.operation), ["library.row_check"])
  }

  func testEveryReadGoesToTheStore() async throws {
    let library = try await makeLibrary(seed: 6)
    let before = try await library.cloudFullStorageSnapshot(namespaceKey: account)
    XCTAssertFalse(before.readyEntities.contains { $0.localRevision == 900 })
    XCTAssertEqual(before.conflicts.count, 5)
    try StoreSQL.run([
      "UPDATE \(Self.table) SET ZLOCALREVISION = 900", "DELETE FROM ZSTOREDCLOUDFULLCONFLICT",
    ], on: storeURL)
    let after = try await library.cloudFullStorageSnapshot(namespaceKey: account)
    XCTAssertEqual(after.readyEntities.count, before.readyEntities.count)
    XCTAssertTrue(after.readyEntities.allSatisfy { $0.localRevision == 900 })
    XCTAssertEqual(after.conflicts, [])
  }

  // MARK: Helpers

  /// The read this change replaced, with its order.
  private func objectEntities(
    _ library: SwiftDataSnipLibrary, _ key: CloudSyncNamespaceKey
  ) async throws -> [CloudAcceptedEntity] {
    let loaded = await library.container
    let context = SwiftDataSnipLibrary.makeContext(container: try XCTUnwrap(loaded))
    return try context.fetch(FetchDescriptor<StoredCloudEntityRecord>())
      .filter { $0.namespaceKey == key.rawValue }
      .map(SwiftDataSnipLibrary.entity(from:))
      .sorted {
        ($0.reference.kind.rawValue, $0.reference.domainID.uuidString)
          < ($1.reference.kind.rawValue, $1.reference.domainID.uuidString)
      }
  }

  /// Reads once. Returns the read and how many object reads it made.
  private func observe(
    _ library: SwiftDataSnipLibrary, _ key: CloudSyncNamespaceKey
  ) async throws -> (CloudFullStorageSnapshot, Int) {
    let uses = Mutex(0)
    let read = try await SnipStoreUse.$observer.withValue({ use in
      if use == .objectRead { uses.withLock { $0 += 1 } }
    }) { try await library.cloudFullStorageSnapshot(namespaceKey: key) }
    return (read, uses.withLock { $0 })
  }

  private func result<Value>(_ work: () async throws -> Value) async -> Result<Value, any Error> {
    do { return .success(try await work()) } catch { return .failure(error) }
  }

  private func event(_ error: any Error) -> AppDiagnosticEvent {
    .failure(operation: "library.fast_read", error: error, visibility: .background)
  }

  /// Fills a store with 60 records of one account and 7 of another, plus five conflicts.
  private func makeLibrary(
    seed: UInt64, diagnostics: AppDiagnosticRecorder = AppDiagnosticRecorder { _ in }
  ) async throws -> SwiftDataSnipLibrary {
    let library = try SwiftDataSnipLibrary(storeURL: storeURL, diagnostics: diagnostics)
    let loaded = await library.container
    let context = SwiftDataSnipLibrary.makeContext(container: try XCTUnwrap(loaded))
    var random = Random(state: seed)
    for index in 0..<67 {
      let key = index < 60 ? account : otherAccount
      let input = entity(index, using: &random)
      context.insert(StoredCloudEntityRecord(
        namespaceKey: key.rawValue, value: input, isDeferred: index % 4 == 1,
        localRevision: index == 7 ? UInt64(Int64.max) : random.next() >> 40,
        deferredMutationData: try deferredChange(index, id: input.reference.domainID)))
      if index < 5 {
        context.insert(StoredCloudFullConflict(namespaceKey: key.rawValue, key: "conflict \(index)",
          reference: input.reference, format: .snipMergeV1, payload: Data([UInt8(index)])))
      }
    }
    try context.save()
    return library
  }

  private func entity(_ index: Int, using random: inout Random) -> CloudAcceptedEntityInput {
    // Nearly equal IDs, so that the order depends on every part of an ID.
    var bytes = [UInt8](repeating: 0x9F, count: 16)
    if index % 3 == 0 {
      for position in bytes.indices { bytes[position] = UInt8.random(in: .min ... .max, using: &random) }
    } else {
      bytes[index % 16] = UInt8(index * 3)
      bytes[(index + 5) % 16] = UInt8.random(in: .min ... .max, using: &random)
    }
    let id = NSUUID(uuidBytes: bytes) as UUID
    func data() -> Data {
      Data((0..<Int.random(in: 1...300, using: &random)).map { _ in
        UInt8.random(in: .min ... .max, using: &random)
      })
    }
    return CloudAcceptedEntityInput(
      reference: CloudEntityReference(kind: index % 5 == 0 ? .list : .snip, domainID: id),
      identity: CloudTextStorageIdentity(
        zoneName: "zone é \(index % 2)", ownerName: "", recordName: "record \(index) 👩🏽‍💻"),
      schemaVersion: index % 4, acceptedData: data(), presenceData: data(), shadowData: data(),
      systemFields: data(), dependencyListID: index % 3 == 1 ? UUID() : nil)
  }

  private func deferredChange(_ index: Int, id: UUID) throws -> Data? {
    let snip = CloudLocalSnipMutation(
      Snip(content: "waiting \(index)", origin: .quickEntry, manualSortKey: .legacy(Int64(index))))
    let change: CloudDeferredLocalMutation
    switch index % 8 {
    case 1: change = .init(precondition: .exactSnip(snip), mutation: .upsertSnip(snip))
    case 2: change = .init(precondition: .none, mutation: .none)
    case 5: change = .init(precondition: .requireMissing, mutation: .none,
      hasUnresolvedLegacyAbsence: true,
      graphRepair: .init(snipID: id, missingListID: UUID(), replacementListID: SnipList.inboxID))
    default: return nil
    }
    return try JSONEncoder().encode(change)
  }
}

private final class EventLog: Sendable {
  private let events = Mutex<[AppDiagnosticEvent]>([])
  var all: [AppDiagnosticEvent] { events.withLock { $0 } }
  var recorder: AppDiagnosticRecorder {
    AppDiagnosticRecorder { event in self.events.withLock { $0.append(event) } }
  }
}

private struct Random: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return state ^ (state >> 32)
  }
}

extension SwiftDataSnipLibrary {
  fileprivate func setReader(_ reader: StoredLibraryReader) { self.reader = reader }
}
