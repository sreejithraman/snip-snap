import CloudKit
import Foundation
import SnipSnapCore
import SwiftData
import Synchronization
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// Throwaway W5/W6 benchmark. Works unchanged on the base and on each fix.
final class CloudSyncPlanBenchTests: XCTestCase {
  func testEventTime() async throws {
    for count in [100, 1_000, 5_000] {
      let world = try await BenchWorld(count: count)
      defer { world.remove() }
      let shadows = try await world.library.cloudFullStorageSnapshot(
        namespaceKey: world.namespace.namespaceKey).readyEntities
      let bytes = shadows.reduce(0) { $0 + $1.shadowData.count }
      report("BENCH step=setup n=\(count) entities=\(shadows.count) shadow_bytes_avg=\(bytes / shadows.count)")

      for kind in ["state-update", "empty-fetch", "follow-up-wake"] {
        var cpu: [Double] = [], wall: [Double] = []
        for index in 0..<7 {
          try await world.prepare(kind, index)
          let start = Tick.now()
          let outcome = try await world.coordinator.processAutomaticChanges()
          let used = Tick.now() - start
          XCTAssertTrue(outcome.settled, kind)
          if index > 0 { cpu.append(used.cpu); wall.append(used.wall) }
        }
        report("BENCH step=\(kind) n=\(count) cpu_ms=\(median(cpu)) cpu_min=\(f(cpu.min()!)) wall_ms=\(median(wall)) runs=\(cpu.count)")
      }
      try await world.printParts(count, shadows)
    }
  }

  /// Runs apart from the timings, because the counter wraps CKRecord's coding methods.
  func testEventCounts() async throws {
    for count in [100, 1_000, 5_000] {
      let world = try await BenchWorld(count: count)
      defer { world.remove() }
      for kind in ["state-update", "empty-fetch", "follow-up-wake"] {
        for index in 0..<2 {
          try await world.prepare(kind, 100 + index)
          CloudRecordArchiveCounter.start(zoneName: world.data.name)
          world.probe.reset()
          _ = try await world.coordinator.processAutomaticChanges()
          let counts = CloudRecordArchiveCounter.counts(zoneName: world.data.name)
          report("BENCH step=count-\(kind) n=\(count) pass=\(index) unarchives=\(counts.decodes) archives=\(counts.encodes) system_archives=\(counts.systemFieldEncodes) plans=\(world.probe.plans)")
        }
      }
      // One local edit, planned and scheduled.
      try await world.edit("edited \(count)")
      CloudRecordArchiveCounter.start(zoneName: world.data.name)
      world.probe.reset()
      let start = Tick.now()
      _ = try await world.coordinator.prepareAutomaticSync()
      let used = Tick.now() - start
      let counts = CloudRecordArchiveCounter.counts(zoneName: world.data.name)
      report("BENCH step=count-local-edit n=\(count) unarchives=\(counts.decodes) archives=\(counts.encodes) system_archives=\(counts.systemFieldEncodes) plans=\(world.probe.plans) cpu_ms=\(f(used.cpu))")
    }
  }

  /// Does a pass that re-adds pending work cause the next pass?
  func testFeedback() async throws {
    for mode in BenchEngine.Mode.allCases {
      let world = try await BenchWorld(count: 100)
      defer { world.remove() }
      let turns = Turns()
      let coordinator = world.coordinator, transport = world.transport
      await transport.configureAutomaticSync(
        workAvailableHandler: {
          turns.add()
          _ = try? await coordinator.processAutomaticChanges()
        }, recordSendGate: {})
      world.engine.start(mode, transport: transport, limit: 100)
      world.probe.reset()
      try await world.edit("pending edit")
      _ = try await coordinator.prepareAutomaticSync()
      var last = -1, quiet = 0
      while quiet < 10 {
        try await Task.sleep(for: .milliseconds(200))
        let current = world.probe.plans + world.engine.emitted
        quiet = current == last ? quiet + 1 : 0
        last = current
      }
      let pending = try await world.persistence.pendingChanges().operations.count
      report("BENCH step=feedback mode=\(mode) limit=100 engine_events=\(world.engine.emitted) add_calls=\(world.engine.addCalls) handler_passes=\(turns.value) plans=\(world.probe.plans) supplied=\(world.engine.supplied) still_pending=\(pending)")
    }
  }

  /// For W6: opening a library compared with one load on an open one.
  func testOpenAgainstLoad() async throws {
    for count in [100, 1_000, 5_000] {
      let url: URL
      let root: URL
      do {
        let world = try await BenchWorld(count: count)
        url = world.url
        root = world.root
      }
      defer { try? FileManager.default.removeItem(at: root) }
      for heldOpen in [false, true] {
        let held = try heldOpen ? SwiftDataSnipLibrary(storeURL: url, diagnostics: .none) : nil
        var open = Samples(), first = Samples(), second = Samples()
        for _ in 0..<8 {
          var start = Tick.now()
          let library = try SwiftDataSnipLibrary(storeURL: url, diagnostics: .none)
          open.add(Tick.now() - start)
          start = Tick.now()
          let snapshot = try await library.checkedSnapshot(sortedBy: .manual)
          first.add(Tick.now() - start)
          XCTAssertEqual(snapshot.snips.count, count)
          start = Tick.now()
          _ = try await library.checkedSnapshot(sortedBy: .manual)
          second.add(Tick.now() - start)
        }
        let label = "n=\(count) other_open=\(heldOpen)"
        report("BENCH step=open-including-its-load \(label) \(open.text)")
        report("BENCH step=first-load-after-open \(label) \(first.text)")
        report("BENCH step=load-on-open-library \(label) \(second.text)")
        if let held { _ = try await held.checkedSnapshot(sortedBy: .manual) }
      }
    }
  }
}

private func report(_ line: String) {
  FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

private func f(_ value: Double) -> String { String(format: "%.3f", value) }
private func median(_ values: [Double]) -> String { f(values.sorted()[values.count / 2]) }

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

/// Drops the first, cold sample and reports it apart.
private struct Samples {
  var values: [Tick] = []
  mutating func add(_ value: Tick) { values.append(value) }
  var text: String {
    let warm = values.dropFirst()
    return "cpu_ms=\(median(warm.map(\.cpu))) wall_ms=\(median(warm.map(\.wall))) first_cpu_ms=\(f(values[0].cpu)) first_wall_ms=\(f(values[0].wall)) runs=\(warm.count)"
  }
}

private final class Turns: Sendable {
  private let count = Mutex(0)
  func add() { count.withLock { $0 += 1 } }
  var value: Int { count.withLock { $0 } }
}

private extension AppDiagnosticRecorder {
  static var none: AppDiagnosticRecorder { AppDiagnosticRecorder(record: { _ in }) }
}

/// Every finished plan records one snapshot of the records scope.
private final class PlanProbe: Sendable {
  private let count = Mutex(0)
  var recorder: AppDiagnosticRecorder {
    AppDiagnosticRecorder(record: { [self] event in
      if event.syncScope == .records { count.withLock { $0 += 1 } }
    })
  }
  var plans: Int { count.withLock { $0 } }
  func reset() { count.withLock { $0 = 0 } }
}

private final class BenchEngine: CloudKitRecordEngine, @unchecked Sendable {
  enum Mode: CaseIterable {
    /// A state update for every add, even when nothing new was added.
    case updateOnEveryAdd
    /// A state update only when an add changed the pending work.
    case updateOnChangedAdd
    /// Each changed add starts a send that fails over quota and drops the change.
    case quotaSend
    /// Each changed add starts a send that fails offline and keeps the change.
    case offlineSend
  }

  private let lock = NSLock()
  private var records: [CKSyncEngine.PendingRecordZoneChange] = []
  private var zones: [CKSyncEngine.PendingDatabaseChange] = []
  private var mode: Mode?
  private var limit = 0
  private var events = 0
  private var adds = 0
  private var suppliedCount = 0
  private weak var transport: CloudKitRecordTransport?

  var emitted: Int { lock.withLock { events } }
  var addCalls: Int { lock.withLock { adds } }
  var supplied: Int { lock.withLock { suppliedCount } }

  func start(_ mode: Mode, transport: CloudKitRecordTransport, limit: Int) {
    lock.withLock { self.mode = mode; self.transport = transport; self.limit = limit }
  }

  func fetchChanges(_ options: CKSyncEngine.FetchChangesOptions) async throws {}
  func sendChanges(_ options: CKSyncEngine.SendChangesOptions) async throws {}
  var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] { lock.withLock { records } }
  var pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] { lock.withLock { zones } }

  func add(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
    let work = lock.withLock { () -> (Mode, CloudKitRecordTransport, Int)? in
      adds += 1
      let new = changes.filter { !records.contains($0) }
      records += new
      guard let mode, let transport, events < limit else { return nil }
      guard mode == .updateOnEveryAdd || !new.isEmpty else { return nil }
      events += 1
      return (mode, transport, events)
    }
    guard let (mode, transport, index) = work else { return }
    Task { await self.respond(mode, transport, index) }
  }

  private func respond(_ mode: Mode, _ transport: CloudKitRecordTransport, _ index: Int) async {
    let state = CloudKitRecordEngineEvent.stateUpdate(Data("feedback \(index)".utf8))
    guard mode == .quotaSend || mode == .offlineSend else {
      await transport.handle(state, from: self)
      return
    }
    await transport.handle(.willSendChanges, from: self)
    let batch = await transport.nextRecordZoneChangeBatch(scope: .all, from: self)
    let ids = batch?.recordsToSave.map(\.recordID) ?? []
    lock.withLock { suppliedCount += ids.count }
    let code: CKError.Code = mode == .quotaSend ? .quotaExceeded : .networkUnavailable
    let error = CKError(_nsError: NSError(domain: CKErrorDomain, code: code.rawValue))
    if mode == .quotaSend { remove(pendingRecordZoneChanges: ids.map { .saveRecord($0) }) }
    await transport.handle(.sentRecordZoneChanges(savedRecords: [], deletedRecordIDs: [],
      failedRecordSaves: ids.map { (recordID: $0, error: error) }, failedRecordDeletes: []), from: self)
    await transport.handle(.didSendChanges, from: self)
    await transport.handle(state, from: self)
  }

  func remove(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
    lock.withLock { records.removeAll { changes.contains($0) } }
  }
  func add(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
    lock.withLock { zones += changes.filter { !zones.contains($0) } }
  }
  func remove(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
    lock.withLock { zones.removeAll { changes.contains($0) } }
  }
}

/// A settled library with `count` synced snips behind the real transport and coordinator.
private struct BenchWorld {
  let root: URL
  let url: URL
  let data: CloudZoneID
  let namespace: CloudSyncNamespace
  let library: SwiftDataSnipLibrary
  let persistence: CloudFullSyncPersistence
  let engine: BenchEngine
  let transport: CloudKitRecordTransport
  let coordinator: CloudFullSyncCoordinator
  let probe = PlanProbe()
  let firstSnipID: UUID

  init(count: Int) async throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("SyncPlanBench-\(UUID())")
    url = root.appendingPathComponent("store")
    let data = CloudZoneID(name: "bench-\(UUID().uuidString)", ownerName: "owner")
    let payload = CloudZoneID(name: "payload", ownerName: "owner")
    let namespace = CloudSyncNamespace(cloudScope: "private", accountLineage: "account",
      generation: UUID(), zones: [data, payload])
    let engine = BenchEngine()
    library = try SwiftDataSnipLibrary(storeURL: url, diagnostics: .none)
    persistence = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: data,
      payloadZone: payload, diagnostics: probe.recorder)
    transport = CloudKitRecordTransport(namespace: namespace, automaticallyFetchedZones: [data],
      diagnostics: .none, readRecords: { _, _ in [:] }, makeEngine: { _, _, _ in engine })
    coordinator = CloudFullSyncCoordinator(store: persistence, transport: transport,
      diagnostics: .none)
    self.data = data
    self.namespace = namespace
    self.engine = engine

    let first = Self.snip(0)
    firstSnipID = first.id
    _ = try await coordinator.prepareAutomaticSync()
    let seeds = [
      try CloudKitRecordMapper.record(for:
        CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: data)),
      try CloudKitRecordMapper.record(for: CloudFullRecordCodec.snipDraft(first, in: data)),
    ]
    await transport.handle(.willFetchChanges, from: engine)
    await transport.handle(.stateUpdate(Data("seed".utf8)), from: engine)
    await transport.handle(.fetchedRecordZoneChanges(modifications: seeds, deletions: []), from: engine)
    await transport.handle(.didFetchRecordZoneChanges(
      zoneID: CloudKitRecordMapper.zoneID(for: data), error: nil), from: engine)
    await transport.handle(.didFetchChanges, from: engine)
    _ = try await coordinator.processAutomaticChanges()
    try Self.insert(count: count, url: url, namespace: namespace, zone: data)
    let outcome = try await coordinator.prepareAutomaticSync()
    let pending = try await persistence.pendingChanges()
    guard outcome.settled, pending.operations.isEmpty else {
      report("BENCH setup-failed n=\(count) result=\(outcome.result) pending=\(pending.operations.count)")
      throw CloudTransportError.invalidRecord
    }
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  static func snip(_ index: Int) -> Snip {
    Snip(createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
      content: "Synthetic snip \(index). " + String(repeating: "Some saved text to sync. ", count: 8),
      origin: .quickEntry, manualPosition: Int64(index), manualSortKey: .legacy(Int64(index)))
  }

  /// Direct rows: applying this many fetched records is quadratic and is not measured here.
  static func insert(count: Int, url: URL, namespace: CloudSyncNamespace, zone: CloudZoneID) throws {
    let schema = Schema(versionedSchema: SnipSnapSchemaV10.self)
    let container = try ModelContainer(for: schema,
      migrationPlan: SnipSnapSchemaMigrationPlan.self, configurations: [
        ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
      ])
    for lower in stride(from: 1, to: count, by: 500) {
      let context = ModelContext(container)
      context.autosaveEnabled = false
      for index in lower..<min(lower + 500, count) {
        let snip = Self.snip(index)
        let snapshot = try CloudKitRecordMapper.snapshot(
          CloudKitRecordMapper.record(for: CloudFullRecordCodec.snipDraft(snip, in: zone)))
        let accepted = try CloudFullBatchPlanner.acceptedInput(
          CloudFullRecordCodec.snip(from: snapshot), snapshot: snapshot)
        context.insert(StoredSnipRecord(snip))
        context.insert(StoredRequestRecord(id: snip.requestID))
        context.insert(StoredLibraryMetadataRecord(
          kind: .snip, domainID: snip.id, orderKey: snip.manualSortKey))
        context.insert(StoredCloudEntityRecord(
          namespaceKey: namespace.namespaceKey.rawValue, value: accepted, isDeferred: false))
      }
      try context.save()
    }
  }

  func prepare(_ kind: String, _ index: Int) async throws {
    switch kind {
    case "state-update":
      await transport.handle(.stateUpdate(Data("state \(index)".utf8)), from: engine)
    case "empty-fetch":
      await transport.handle(.willFetchChanges, from: engine)
      await transport.handle(.didFetchRecordZoneChanges(
        zoneID: CloudKitRecordMapper.zoneID(for: data), error: nil), from: engine)
      await transport.handle(.didFetchChanges, from: engine)
    default: break
    }
  }

  func edit(_ text: String) async throws {
    _ = try await library.perform(.update(id: firstSnipID, content: text, attachmentURLs: nil,
      expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
  }

  /// Splits one plan's cost into its reads and its record work.
  func printParts(_ count: Int, _ entities: [CloudAcceptedEntity]) async throws {
    let key = namespace.namespaceKey
    var stored = Samples(), local = Samples(), decode = Samples(), convert = Samples(), plan = Samples()
    for _ in 0..<5 {
      var start = Tick.now()
      _ = try await library.cloudFullStorageSnapshot(namespaceKey: key)
      stored.add(Tick.now() - start)
      start = Tick.now()
      _ = try await library.checkedSnapshot(sortedBy: .manual)
      local.add(Tick.now() - start)
      start = Tick.now()
      for entity in entities {
        _ = try CloudRecordShadow(data: entity.shadowData, systemFields: entity.systemFields)
      }
      decode.add(Tick.now() - start)
      start = Tick.now()
      for entity in entities where entity.reference.kind == .snip {
        _ = try CloudFullSyncPersistence.snipRecord(entity)
      }
      convert.add(Tick.now() - start)
      start = Tick.now()
      _ = try await persistence.pendingChanges()
      plan.add(Tick.now() - start)
    }
    report("BENCH step=part-read-accepted-rows n=\(count) \(stored.text)")
    report("BENCH step=part-read-local-library n=\(count) \(local.text)")
    report("BENCH step=part-unarchive-each-once n=\(count) \(decode.text)")
    report("BENCH step=part-convert-each-once n=\(count) \(convert.text)")
    report("BENCH step=part-one-plan n=\(count) \(plan.text)")
  }
}
