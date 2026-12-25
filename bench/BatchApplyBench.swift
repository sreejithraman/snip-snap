import CloudKit
import Foundation
import SnipSnapCore
import SwiftData
import Synchronization
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// Throwaway W7 benchmark. The real transport and coordinator run against a scripted engine.
/// `BenchCounters` is added to the sources by bench/inject.py.
final class BatchApplyBench: XCTestCase {
  /// BENCH_PLAN is a comma-separated list of n:kind*runs+kind*runs. Every kind but `receive` reuses
  /// one synced library.
  func testPlan() async throws {
    for step in (ProcessInfo.processInfo.environment["BENCH_PLAN"] ?? "100:idle*1").split(separator: ",") {
      let parts = step.split(separator: ":").map(String.init)
      let n = Int(parts[0])!
      var synced: BenchWorld?
      defer { synced?.remove() }
      for item in parts[1].split(separator: "+") {
        let pair = item.split(separator: "*").map(String.init)
        for run in 0..<Int(pair[1])! {
          if pair[0] == "receive" {
            let world = try await BenchWorld(kind: "receive", count: n)
            defer { world.remove() }
            try await measure("receive", world: world, n: n, run: run)
          } else if pair[0] == "coldplan" {
            if synced == nil { synced = try await BenchWorld(kind: "update", count: n) }
            try await measureColdPlan(world: synced!, n: n, run: run)
          } else {
            if synced == nil { synced = try await BenchWorld(kind: "update", count: n) }
            try await measure(pair[0], world: synced!, n: n, run: run)
          }
        }
      }
      if let synced {
        report("BENCH memory n=\(n) \(await benchProofMemory(synced.persistence)) footprint_kb=\(footprint().now / 1024) peak_kb=\(footprint().peak / 1024)")
      }
    }
  }

  /// One plan by a store that has just been made, as after a launch.
  private func measureColdPlan(world: BenchWorld, n: Int, run: Int) async throws {
    let fresh = CloudFullSyncPersistence(library: world.library, namespace: world.namespace,
      dataZone: world.data, payloadZone: world.payload, diagnostics: .none)
    _ = BenchCounters.take()
    let start = Tick.now()
    let batch = try await fresh.pendingChanges()
    let total = Tick.now() - start
    let counters = BenchCounters.take()
    XCTAssertTrue(batch.operations.isEmpty)
    let label = "BENCH scenario=coldplan n=\(n) run=\(run)"
    report("\(label) total cpu_ms=\(f(total.cpu)) wall_ms=\(f(total.wall)) rows=\(counters.rows) fetches=\(counters.fetches)")
    report("\(label) spans \(counters.spanText)")
  }

  /// Runs change passes until stopped, for `sample`.
  func testLoop() async throws {
    let n = Int(ProcessInfo.processInfo.environment["BENCH_LOOP_N"] ?? "5000")!
    let world = try await BenchWorld(kind: "update", count: n)
    defer { world.remove() }
    report("BENCH loop-ready pid=\(getpid())")
    let end = Date().addingTimeInterval(40)
    var run = 0
    while Date() < end {
      try await measure("update", world: world, n: n, run: 1_000 + run)
      run += 1
    }
  }

  private func measure(_ kind: String, world: BenchWorld, n: Int, run: Int) async throws {
    let marker = "\(kind) \(run) \(UUID())"
    var target: Snip?
    var records: [CKRecord] = []
    if kind == "update" || kind == "upload" {
      let snips = try await world.library.checkedSnapshot(sortedBy: .manual).snips
      XCTAssertEqual(snips.count, n)
      var snip = snips[(run * 37 + n / 2) % n]
      snip.content = "Changed \(marker)"
      snip.updatedAt = snip.updatedAt.addingTimeInterval(60)
      target = snip
      if kind == "update" {
        records = [try CloudKitRecordMapper.record(for: CloudFullRecordCodec.snipDraft(snip, in: world.data))]
      } else {
        _ = try await world.library.perform(.update(id: snip.id, content: snip.content, attachmentURLs: nil,
          expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
      }
    } else if kind == "receive" {
      records.append(try CloudKitRecordMapper.record(for:
        CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: world.data)))
      for index in 0..<n {
        records.append(try CloudKitRecordMapper.record(for:
          CloudFullRecordCodec.snipDraft(BenchWorld.snip(index), in: world.data)))
      }
    }
    world.store.reset()
    _ = BenchCounters.take()
    let start = Tick.now()
    var scheduled = Tick(cpu: 0, wall: 0)
    switch kind {
    case "idle":
      await world.transport.handle(.stateUpdate(Data("idle \(marker)".utf8)), from: world.engine)
    case "upload":
      let first = try await world.coordinator.prepareAutomaticSync()
      XCTAssertFalse(first.settled)
      scheduled = Tick.now() - start
      let sizes = await world.send()
      XCTAssertEqual(sizes, [1])
    default:
      _ = await world.fetch(records)
    }
    let outcome = try await world.coordinator.processAutomaticChanges()
    let total = Tick.now() - start
    let counters = BenchCounters.take()
    let phases = world.store.text, plans = world.store.plans

    // The step must have done its work.
    XCTAssertTrue(outcome.settled, kind)
    XCTAssertEqual(plans, kind == "upload" ? 2 : 1)
    XCTAssertEqual(counters.commits.count, kind == "idle" ? 0 : 1)
    let after = try await world.library.checkedSnapshot(sortedBy: .manual)
    let stored = try await world.library.cloudFullStorageSnapshot(namespaceKey: world.namespace.namespaceKey)
    let pending = try await world.persistence.pendingChanges()
    XCTAssertEqual(after.snips.count, n)
    XCTAssertEqual(stored.readyEntities.filter { $0.reference.kind == .snip }.count, n)
    XCTAssertTrue(pending.operations.isEmpty)
    if let target {
      XCTAssertEqual(after.snips.first { $0.id == target.id }?.content, target.content)
      let accepted = try XCTUnwrap(stored.readyEntities.first { $0.reference.domainID == target.id })
      XCTAssertEqual(try CloudFullSyncPersistence.snipRecord(accepted).text, .value(target.content))
    }
    let label = "BENCH scenario=\(kind) n=\(n) run=\(run)"
    report("\(label) total cpu_ms=\(f(total.cpu)) wall_ms=\(f(total.wall)) schedule_ms=\(f(scheduled.cpu)) commit_ms=\(f(counters.commits.first?.cpu ?? 0)) rows=\(counters.rows) fetches=\(counters.fetches) \(phases)")
    report("\(label) spans \(counters.spanText)")
  }
}

private func report(_ line: String) {
  FileHandle.standardOutput.write(Data((line + "\n").utf8))
}
private func f(_ value: Double) -> String { String(format: "%.3f", value) }

private func footprint() -> (now: UInt64, peak: UInt64) {
  var info = rusage_info_v4()
  let status = withUnsafeMutablePointer(to: &info) {
    $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
  }
  precondition(status == 0)
  return (info.ri_phys_footprint, info.ri_lifetime_max_phys_footprint)
}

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
    var plans = 0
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
  var plans: Int { state.withLock { $0.plans } }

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
    try await timed("stage") { try await base.stage(batch, outbound: outbound) }
  }
  func applyStaged(_ id: UUID) async throws { try await timed("apply") { try await base.applyStaged(id) } }
  func pendingChanges() async throws -> CloudOutboundBatch {
    state.withLock { $0.plans += 1 }
    return try await timed("plan_uploads") { try await base.pendingChanges() }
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
  let payload: CloudZoneID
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
    self.payload = payload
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
