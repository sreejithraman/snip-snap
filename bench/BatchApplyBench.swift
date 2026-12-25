import CloudKit
import CoreData
import Foundation
import ObjectiveC
import SnipSnapCore
import SwiftData
import Synchronization
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// Throwaway W7 benchmark. The real transport and coordinator run against a scripted engine.
/// `BenchCounters` is added to the sources by bench/inject.py.
final class BatchApplyBench: XCTestCase {
  /// BENCH_PLAN is a comma-separated list of scenario:n:m:runs. A step is skipped, and says so,
  /// when a quadratic guess from the last size exceeds BENCH_LIMIT_S.
  func testPlan() async throws {
    let environment = ProcessInfo.processInfo.environment
    let limit = Double(environment["BENCH_LIMIT_S"] ?? "600")!
    var last: [String: (n: Double, seconds: Double)] = [:]
    for step in (environment["BENCH_PLAN"] ?? "receive:100:0:1").split(separator: ",") {
      let parts = step.split(separator: ":").map(String.init)
      let kind = parts[0], n = Int(parts[1])!, m = Int(parts[2])!, runs = Int(parts[3])!
      let family = "\(kind)-\(m == n ? "all" : String(m))"
      if let prior = last[family] {
        let growth = kind == "update" && m != n ? Double(n) / prior.n : pow(Double(n) / prior.n, 2)
        if prior.seconds * growth > limit {
          report("BENCH scenario=\(kind) n=\(n) m=\(m) skipped predicted_s=\(f(prior.seconds * growth))")
          continue
        }
      }
      var totals: [Double] = [], commits: [Double] = []
      for run in 0..<runs {
        let result = try await measure(kind, n: n, m: m, run: run)
        totals.append(result.total)
        commits.append(result.commit)
      }
      last[family] = (Double(n), median(totals) / 1_000)
      report("BENCH scenario=\(kind) n=\(n) m=\(m) MEDIAN total_cpu_ms=\(f(median(totals))) commit_cpu_ms=\(f(median(commits))) share=\(f(median(commits) / median(totals))) runs=\(runs)")
    }
  }

  private func measure(_ kind: String, n: Int, m: Int, run: Int) async throws -> (total: Double, commit: Double) {
    let world = try await BenchWorld(kind: kind, count: n)
    defer { world.remove() }
    var sizes: [Int] = []
    var changed: [Snip] = []
    if kind == "update" {
      let snips = try await world.library.checkedSnapshot(sortedBy: .manual).snips
      XCTAssertEqual(snips.count, n)
      // Spread the changes over the whole table.
      let step = max(1, n / m)
      changed = stride(from: 0, to: n, by: step).prefix(m).map { index in
        var snip = snips[index]
        snip.content += " changed elsewhere"
        snip.updatedAt = snip.updatedAt.addingTimeInterval(60)
        return snip
      }
      XCTAssertEqual(changed.count, m)
    }
    // CloudKit builds these, not the app.
    var records: [CKRecord] = []
    if kind == "receive" {
      records.append(try CloudKitRecordMapper.record(for:
        CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: world.data)))
      for index in 0..<n {
        records.append(try CloudKitRecordMapper.record(for:
          CloudFullRecordCodec.snipDraft(BenchWorld.snip(index), in: world.data)))
      }
    } else if kind == "update" {
      for snip in changed {
        records.append(try CloudKitRecordMapper.record(for:
          CloudFullRecordCodec.snipDraft(snip, in: world.data)))
      }
    }
    world.store.reset()
    _ = BenchCounters.take()
    let start = Tick.now()
    var planned = Tick(cpu: 0, wall: 0)
    if kind == "confirm" {
      _ = try await world.coordinator.prepareAutomaticSync()
      planned = Tick.now() - start
      sizes = await world.send()
    } else {
      sizes = await world.fetch(records)
    }
    let delivered = Tick.now() - start
    let outcome = try await world.coordinator.processAutomaticChanges()
    let total = Tick.now() - start
    let counters = BenchCounters.take()
    let phases = world.store.text

    // The step must have done its work.
    let after = try await world.library.checkedSnapshot(sortedBy: .manual)
    let stored = try await world.library.cloudFullStorageSnapshot(namespaceKey: world.namespace.namespaceKey)
    let pending = try await world.persistence.pendingChanges()
    XCTAssertEqual(counters.commits.count, 1)
    XCTAssertEqual(after.snips.count, n)
    XCTAssertEqual(stored.readyEntities.filter { $0.reference.kind == .snip }.count, n)
    XCTAssertTrue(pending.operations.isEmpty)
    if kind == "update" {
      XCTAssertEqual(after.snips.filter { $0.content.hasSuffix("changed elsewhere") }.count, m)
    }
    guard let commit = counters.commits.first else { throw CloudTransportError.invalidRecord }
    let label = "BENCH scenario=\(kind) n=\(n) m=\(m) run=\(run)"
    report("\(label) batches=\(world.store.batchSizes) engine_pages=\(sizes.count) page_max=\(sizes.max() ?? 0) page_min=\(sizes.min() ?? 0) settled=\(outcome.settled)")
    report("\(label) commit rows=\(commit.rows) fetches=\(commit.fetches) cpu_ms=\(f(commit.cpu)) wall_ms=\(f(commit.wall)) all_rows=\(counters.rows) all_fetches=\(counters.fetches)")
    report("\(label) commit_tables \(commit.tables)")
    report("\(label) total cpu_ms=\(f(total.cpu)) wall_ms=\(f(total.wall)) first_plan_ms=\(f(planned.cpu)) delivery_ms=\(f(delivered.cpu - planned.cpu)) \(phases)")
    return (total.cpu, commit.cpu)
  }

  /// Can a test see the fetches without a hook in the sources?
  func testFetchProbe() async throws {
    FetchProbe.install()
    for n in [20, 40] {
      let world = try await BenchWorld(kind: "update", count: n)
      defer { world.remove() }
      let snips = try await world.library.checkedSnapshot(sortedBy: .manual).snips
      let records = try snips.map { snip in
        var snip = snip
        snip.content += " changed elsewhere"
        return try CloudKitRecordMapper.record(for: CloudFullRecordCodec.snipDraft(snip, in: world.data))
      }
      _ = await world.fetch(records)
      guard case .batch(let pending)? = await world.transport.pendingEvent() else {
        return XCTFail("Expected a batch")
      }
      try await world.persistence.stage(pending.batch, outbound: nil)
      _ = BenchCounters.take()
      FetchProbe.reset()
      try await world.persistence.applyStaged(pending.batch.id)
      let commit = BenchCounters.take()
      report("BENCH probe n=\(n) counter_fetches=\(commit.fetches) counter_rows=\(commit.rows) swizzle=\(FetchProbe.text)")
    }
  }
}

private func report(_ line: String) {
  FileHandle.standardOutput.write(Data((line + "\n").utf8))
}
private func f(_ value: Double) -> String { String(format: "%.3f", value) }
private func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }

private struct Tick {
  var cpu: Double
  var wall: Double
  static func now() -> Tick {
    Tick(cpu: Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6,
      wall: Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6)
  }
  static func - (lhs: Tick, rhs: Tick) -> Tick {
    Tick(cpu: lhs.cpu - rhs.cpu, wall: lhs.wall - rhs.wall)
  }
}

private extension AppDiagnosticRecorder {
  static var none: AppDiagnosticRecorder { AppDiagnosticRecorder(record: { _ in }) }
}

/// Splits a pass into the coordinator's calls.
private final class TimingStore: CloudFullSyncStore {
  private struct State {
    var cpu: [String: Double] = [:]
    var batches: [String] = []
  }
  private let base: CloudFullSyncPersistence
  private let state = Mutex(State())

  init(_ base: CloudFullSyncPersistence) { self.base = base }

  func reset() { state.withLock { $0 = State() } }
  var text: String {
    state.withLock { value in
      value.cpu.sorted { $0.key < $1.key }.map { "\($0.key)_ms=\(f($0.value))" }.joined(separator: " ")
    }
  }
  var batchSizes: String { state.withLock { $0.batches.joined(separator: "+") } }

  private func timed<Value: Sendable>(_ name: String, _ work: () async throws -> Value) async throws -> Value {
    let start = Tick.now()
    let value = try await work()
    let used = Tick.now() - start
    state.withLock { $0.cpu[name, default: 0] += used.cpu }
    return value
  }

  func loadEngineState() async throws -> CloudEngineStateEnvelope? {
    try await timed("other") { try await base.loadEngineState() }
  }
  func saveEngineState(_ value: CloudEngineStateEnvelope) async throws {
    try await timed("other") { try await base.saveEngineState(value) }
  }
  func clearEngineState() async throws { try await timed("other") { try await base.clearEngineState() } }
  func prepareInitialFetch() async throws { try await timed("other") { try await base.prepareInitialFetch() } }
  func stagedBatches() async throws -> [CloudFullBatchCommit] {
    try await timed("other") { try await base.stagedBatches() }
  }
  func stage(_ batch: CloudSyncBatch, outbound: CloudOutboundBatch?) async throws {
    let size = switch batch {
    case .fetched(let fetched): fetched.items.count
    case .sent(let sent): sent.items.count
    }
    state.withLock { $0.batches.append(String(size)) }
    try await timed("stage") { try await base.stage(batch, outbound: outbound) }
  }
  func applyStaged(_ id: UUID) async throws { try await timed("apply") { try await base.applyStaged(id) } }
  func pendingChanges() async throws -> CloudOutboundBatch {
    try await timed("plan_uploads") { try await base.pendingChanges() }
  }
  func outboundAdmission() async throws -> CloudRecordOutboundAdmission {
    try await timed("other") { try await base.outboundAdmission() }
  }
  func syncStatus() async throws -> CloudFullSyncStatus {
    try await timed("status") { try await base.syncStatus() }
  }
  func destructiveResetSignal() async throws -> CloudZoneDeletionReason? {
    try await timed("other") { try await base.destructiveResetSignal() }
  }
  func prepareManualRetry() async throws -> Bool { try await base.prepareManualRetry() }
}

private final class BenchEngine: CloudKitRecordEngine, @unchecked Sendable {
  private let lock = NSLock()
  private var records: [CKSyncEngine.PendingRecordZoneChange] = []
  private var names: Set<String> = []
  private var zones: [CKSyncEngine.PendingDatabaseChange] = []

  private static func name(_ change: CKSyncEngine.PendingRecordZoneChange) -> String {
    switch change {
    case .saveRecord(let id): "save|" + id.recordName
    case .deleteRecord(let id): "delete|" + id.recordName
    @unknown default: "unknown"
    }
  }

  func fetchChanges(_ options: CKSyncEngine.FetchChangesOptions) async throws {}
  func sendChanges(_ options: CKSyncEngine.SendChangesOptions) async throws {}
  var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] { lock.withLock { records } }
  var pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] { lock.withLock { zones } }
  func add(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
    lock.withLock { records += changes.filter { names.insert(Self.name($0)).inserted } }
  }
  func remove(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
    lock.withLock {
      let removed = Set(changes.map(Self.name))
      records.removeAll { removed.contains(Self.name($0)) }
      names.subtract(removed)
    }
  }
  func add(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
    lock.withLock { zones += changes.filter { !zones.contains($0) } }
  }
  func remove(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
    lock.withLock { zones.removeAll { changes.contains($0) } }
  }
}

private struct BenchWorld {
  let root: URL
  let data: CloudZoneID
  let namespace: CloudSyncNamespace
  let library: SwiftDataSnipLibrary
  let persistence: CloudFullSyncPersistence
  let store: TimingStore
  let engine: BenchEngine
  let transport: CloudKitRecordTransport
  let coordinator: CloudFullSyncCoordinator

  /// `receive`: a new device that has fetched nothing.
  /// `confirm`: sync is on and `count` local snips have never been uploaded.
  /// `update`: `count` snips, all synced.
  init(kind: String, count: Int) async throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("BatchApplyBench-\(UUID())")
    let url = root.appendingPathComponent("store")
    let data = CloudZoneID(name: "bench-\(UUID().uuidString)", ownerName: "owner")
    let payload = CloudZoneID(name: "payload", ownerName: "owner")
    let namespace = CloudSyncNamespace(cloudScope: "private", accountLineage: "account",
      generation: UUID(), zones: [data, payload])
    let engine = BenchEngine()
    self.engine = engine
    library = try SwiftDataSnipLibrary(storeURL: url, diagnostics: .none)
    persistence = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: data,
      payloadZone: payload, diagnostics: .none)
    store = TimingStore(persistence)
    transport = CloudKitRecordTransport(namespace: namespace, automaticallyFetchedZones: [data],
      diagnostics: .none, readRecords: { _, _ in [:] }, makeEngine: { _, _, _ in engine })
    coordinator = CloudFullSyncCoordinator(store: store, transport: transport, diagnostics: .none)
    self.data = data
    self.namespace = namespace

    _ = try await coordinator.prepareAutomaticSync()
    guard kind != "receive" else { return }
    let inbox = try CloudKitRecordMapper.record(for:
      CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: data))
    _ = await fetch([inbox])
    _ = try await coordinator.processAutomaticChanges()
    try Self.insert(count: count, synced: kind == "update", url: url, namespace: namespace, zone: data)
    if kind == "update" {
      let outcome = try await coordinator.prepareAutomaticSync()
      guard outcome.settled else {
        report("BENCH setup-failed n=\(count) result=\(outcome.result)")
        throw CloudTransportError.invalidRecord
      }
    }
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  static func snip(_ index: Int) -> Snip {
    Snip(createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
      content: "Synthetic snip \(index). " + String(repeating: "Some saved text to sync. ", count: 8),
      origin: .quickEntry, manualPosition: Int64(index), manualSortKey: .legacy(Int64(index)))
  }

  /// One engine fetch cycle, delivered in pages. Returns the page sizes.
  func fetch(_ records: [CKRecord]) async -> [Int] {
    await transport.handle(.willFetchChanges, from: engine)
    await transport.handle(.stateUpdate(Data("fetch \(UUID())".utf8)), from: engine)
    var sizes: [Int] = []
    for lower in stride(from: 0, to: records.count, by: 200) {
      let page = Array(records[lower..<min(lower + 200, records.count)])
      sizes.append(page.count)
      await transport.handle(.fetchedRecordZoneChanges(modifications: page, deletions: []), from: engine)
    }
    await transport.handle(.didFetchRecordZoneChanges(
      zoneID: CloudKitRecordMapper.zoneID(for: data), error: nil), from: engine)
    await transport.handle(.didFetchChanges, from: engine)
    return sizes
  }

  /// One engine send cycle. Apple's own type decides how many records fit each request.
  func send() async -> [Int] {
    await transport.handle(.willSendChanges, from: engine)
    var sizes: [Int] = []
    while let batch = await transport.nextRecordZoneChangeBatch(scope: .all, from: engine) {
      let saved = batch.recordsToSave
      guard !saved.isEmpty else { break }
      sizes.append(saved.count)
      engine.remove(pendingRecordZoneChanges: saved.map { .saveRecord($0.recordID) })
      await transport.handle(.sentRecordZoneChanges(savedRecords: saved, deletedRecordIDs: [],
        failedRecordSaves: [], failedRecordDeletes: []), from: engine)
    }
    await transport.handle(.stateUpdate(Data("send \(UUID())".utf8)), from: engine)
    await transport.handle(.didSendChanges, from: engine)
    return sizes
  }

  static func insert(count: Int, synced: Bool, url: URL, namespace: CloudSyncNamespace, zone: CloudZoneID) throws {
    let schema = Schema(versionedSchema: SnipSnapSchemaV10.self)
    let container = try ModelContainer(for: schema,
      migrationPlan: SnipSnapSchemaMigrationPlan.self, configurations: [
        ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
      ])
    for lower in stride(from: 0, to: count, by: 500) {
      let context = ModelContext(container)
      context.autosaveEnabled = false
      for index in lower..<min(lower + 500, count) {
        let snip = Self.snip(index)
        context.insert(StoredSnipRecord(snip))
        context.insert(StoredRequestRecord(id: snip.requestID))
        context.insert(StoredLibraryMetadataRecord(
          kind: .snip, domainID: snip.id, orderKey: snip.manualSortKey))
        guard synced else { continue }
        let snapshot = try CloudKitRecordMapper.snapshot(
          CloudKitRecordMapper.record(for: CloudFullRecordCodec.snipDraft(snip, in: zone)))
        let accepted = try CloudFullBatchPlanner.acceptedInput(
          CloudFullRecordCodec.snip(from: snapshot), snapshot: snapshot)
        context.insert(StoredCloudEntityRecord(
          namespaceKey: namespace.namespaceKey.rawValue, value: accepted, isDeferred: false))
      }
      try context.save()
    }
  }
}

/// Counts what Core Data's own entry points see under SwiftData.
private enum FetchProbe {
  private typealias Fetch =
    @convention(c) (UnsafeRawPointer, Selector, UnsafeRawPointer, UnsafeMutableRawPointer?) -> UnsafeRawPointer?
  private typealias Execute = @convention(c) (
    UnsafeRawPointer, Selector, UnsafeRawPointer, UnsafeRawPointer?, UnsafeMutableRawPointer?
  ) -> UnsafeRawPointer?
  private static let counts = Mutex<[String: Int]>([:])

  static func reset() { counts.withLock { $0 = [:] } }
  static var text: String {
    counts.withLock { $0.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") }
  }
  private static func add(_ name: String, _ value: Int) {
    counts.withLock { $0[name, default: 0] += value }
  }

  static func install() {
    let fetch = NSSelectorFromString("executeFetchRequest:error:")
    if let method = class_getInstanceMethod(NSManagedObjectContext.self, fetch) {
      let original = unsafeBitCast(method_getImplementation(method), to: Fetch.self)
      let block: @convention(block) (UnsafeRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer?)
        -> UnsafeRawPointer? = { object, request, error in
        let result = original(object, fetch, request, error)
        add("context_fetches", 1)
        if let result {
          add("context_rows", Unmanaged<NSArray>.fromOpaque(result).takeUnretainedValue().count)
        }
        return result
      }
      method_setImplementation(method, imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self)))
    } else { report("BENCH probe no context selector") }
    let execute = NSSelectorFromString("executeRequest:withContext:error:")
    if let method = class_getInstanceMethod(NSPersistentStoreCoordinator.self, execute) {
      let original = unsafeBitCast(method_getImplementation(method), to: Execute.self)
      let block: @convention(block) (
        UnsafeRawPointer, UnsafeRawPointer, UnsafeRawPointer?, UnsafeMutableRawPointer?
      ) -> UnsafeRawPointer? = { object, request, context, error in
        add("coordinator_requests", 1)
        return original(object, execute, request, context, error)
      }
      method_setImplementation(method, imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self)))
    } else { report("BENCH probe no coordinator selector") }
  }
}
