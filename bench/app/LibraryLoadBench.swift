import AppKit
@testable import SnipSnapCore
import XCTest
@testable import SnipSnap
@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// Throwaway W6 benchmark, run unchanged on the base and the fix.
final class LibraryLoadBench: StoreBackedTestCase {
  @MainActor func testActions() async throws {
    let sizes = (ProcessInfo.processInfo.environment["BENCH_SIZES"] ?? "100,1000,5000")
      .split(separator: ",").compactMap { Int($0) }
    for count in sizes {
      let modes = ProcessInfo.processInfo.environment["BENCH_SYNC"].map { [$0 == "true"] } ?? [true, false]
      for sync in modes { try await run(count: count, sync: sync) }
    }
  }

  @MainActor private func run(count: Int, sync: Bool) async throws {
    let root = try storeURL().deletingLastPathComponent()
    let localURL = root.appendingPathComponent("Local/snips.store")
    let modeRoot = root.appendingPathComponent("SyncMode")
    let snips = (0..<count).map { index in
      Snip(createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
        content: "Synthetic snip \(index). " + String(repeating: "Some saved text. ", count: 12),
        origin: .quickEntry, manualSortKey: .legacy(Int64(index)))
    }
    do {
      let local = try SwiftDataSnipLibrary(storeURL: localURL)
      _ = try await local.perform(.restore(snips: snips), sortedBy: .manual)
    }
    let zone = CloudZoneID(name: "meta", ownerName: "owner")
    let payload = CloudZoneID(name: "payload", ownerName: "owner")
    if sync {
      let persistence = try SwiftDataSyncModePersistence(rootURL: modeRoot)
      try await persistence.seedEmptyActiveStore(namespace: CloudSyncNamespace(cloudScope: "private",
        accountLineage: "account", generation: UUID(), zones: [zone, payload]).binding)
      let id = try await persistence.snapshot().activeStore.id
      _ = try await persistence.libraryForTransition(storeID: id)
        .perform(.restore(snips: snips), sortedBy: .manual)
    }
    let runs = 6
    func measure(_ name: String, prepare: () async throws -> Void = {}, _ body: () async throws -> Void) async throws {
      var cpu: [Double] = [], wall: [Double] = [], work: [Double] = [], values = BenchCounters.Values()
      for index in 0..<runs {
        try await prepare()
        _ = BenchCounters.take()
        let start = (clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID), clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        let instructions = retiredInstructions()
        try await body()
        let done = Double(retiredInstructions() - instructions) / 1e6
        let used = (Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start.0) / 1e6,
          Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start.1) / 1e6)
        values = BenchCounters.take()
        if index > 0 { cpu.append(used.0); wall.append(used.1); work.append(done) }
      }
      func median(_ list: [Double]) -> String { String(format: "%.1f", list.sorted()[list.count / 2]) }
      let line = "BENCH n=\(count) sync=\(sync) action=\(name) loads=\(values.loads) opens=\(values.opens) main_loads=\(values.main) cpu_ms=\(median(cpu)) wall_ms=\(median(wall)) cpu_min=\(String(format: "%.1f", cpu.min()!)) minstr=\(median(work)) each=\(cpu.map { String(format: "%.1f", $0) }.joined(separator: "/"))"
      print(line)
      if let path = ProcessInfo.processInfo.environment["BENCH_OUT"], let file = FileHandle(forWritingAtPath: path) {
        file.seekToEndOfFile()
        file.write(Data((line + "\n").utf8))
        try? file.close()
      }
    }

    let settings = defaults()
    try await measure("launch") {
      let opened = MacLocalSnipLibraryBootstrap.open(storeURL: localURL)
      let assembly = SnipLibraryAssembly(library: opened.library, syncModeRootURL: modeRoot)
      let model = AppModel(library: assembly.library, defaults: settings, recoveryScope: assembly.recoveryScope,
        userActions: assembly.userActions, userActionsFactory: assembly.userActionsFactory)
      await model.waitForInitialLoad()
      XCTAssertEqual(model.snips.count, count)
    }

    let source = MacLocalSnipLibraryBootstrap.open(storeURL: localURL).library
    let assembly = SnipLibraryAssembly(library: source, syncModeRootURL: modeRoot)
    let server = FakeCloudServer()
    let lifecycle = SnipSnapICloudSyncLifecycle(rootURL: modeRoot, sourceLibrary: source,
      syncModeStore: assembly.syncModeStore, cloudScope: "private", accountLineage: "account",
      accountStateSource: FixedICloudAccountStateSource(state: .available(accountLineage: "account")),
      ownerName: "owner", controlTransport: FakeCloudControlTransport(server: server),
      makeRecordTransport: { FakeCloudRecordTransport(server: server, namespace: $0.namespace) },
      makeDescriptor: { CloudCollectionDescriptor.fresh(ownerName: "owner") })
    let model = AppModel(library: assembly.library, defaults: settings, recoveryScope: assembly.recoveryScope,
      userActions: assembly.userActions, userActionsFactory: assembly.userActionsFactory)
    await model.waitForInitialLoad()
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    try await measure("panel-open-unchanged") {
      try await benchOpenPanel(model, lifecycle)
      XCTAssertEqual(model.snips.count, count)
    }
    var text = ""
    func edit() async {
      text = "Edited \(UUID())"
      let edited = await model.update(id: snips[0].id, content: text)
      XCTAssertTrue(edited)
    }
    func check() { XCTAssertEqual(model.snips.first { $0.id == snips[0].id }?.content, text) }
    try await measure("panel-open-after-edit", prepare: { await edit() }) {
      try await benchOpenPanel(model, lifecycle)
      check()
    }
    try await measure("edit-after-edit") { await edit(); check() }
    try await measure("edit-after-panel-open", prepare: { try await benchOpenPanel(model, lifecycle) }) {
      await edit()
      check()
    }
  }
}

private func retiredInstructions() -> UInt64 {
  var info = rusage_info_v4()
  let status = withUnsafeMutablePointer(to: &info) { pointer in
    pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
      proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
    }
  }
  return status == 0 ? info.ri_instructions : 0
}
