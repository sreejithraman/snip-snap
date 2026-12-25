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
    let readsOnly = ProcessInfo.processInfo.environment["BENCH_READS"] != nil
    let runs = readsOnly ? 41 : count >= 5_000 ? 4 : 7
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
      let line = "BENCH n=\(count) sync=\(sync) action=\(name) loads=\(values.loads) opens=\(values.opens) main_loads=\(values.main) cpu_ms=\(median(cpu)) wall_ms=\(median(wall)) cpu_min=\(String(format: "%.1f", cpu.min()!)) minstr=\(median(work)) runs=\(cpu.count)"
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

    if readsOnly {
      let session = SavedSnipsSession(library: assembly.library, userActions: assembly.userActions,
        userActionsFactory: assembly.userActionsFactory, recoveryScope: assembly.recoveryScope)
      for phase in ["before-writes", "after-writes"] {
        if phase == "after-writes" {
          for snip in snips.prefix(30) {
            _ = try await session.setDone(ids: [snip.id], done: true, sortedBy: .manual)
          }
        }
        for pass in 1...2 {
          try await measure("\(phase)-\(pass)-session") { _ = await session.state(sortedBy: .manual) }
          try await measure("\(phase)-\(pass)-model") { await model.reload() }
        }
      }
      return
    }

    try await measure("reload") { await model.reload() }
    try await measure("panel-open") { try await benchOpenPanel(model, lifecycle) }
    try await measure("reset-check") { _ = try await lifecycle.checkActiveAccount() }
    try await measure("cli-list") {
      _ = try await model.handleCLIRequest(SnipCLIRequest(action: .listSnips(list: nil)))
    }
    try await measure("cli-add") {
      _ = try await model.handleCLIRequest(
        SnipCLIRequest(action: .add(content: "CLI \(UUID())", list: nil, agentContext: nil)))
    }
    try await measure("cli-add-to-list") {
      _ = try await model.handleCLIRequest(
        SnipCLIRequest(action: .add(content: "CLI \(UUID())", list: "Inbox", agentContext: nil)))
    }
    try await measure("add") {
      let added = await model.add(content: "Added \(UUID())", origin: .quickEntry)
      XCTAssertTrue(added)
    }
    try await measure("edit") {
      let edited = await model.update(id: snips[0].id, content: "Edited \(UUID())")
      XCTAssertTrue(edited)
    }
    var next = 1
    try await measure("mark-done") {
      let id = snips[next].id
      next += 1
      await model.setDoneNow(true, ids: [id], to: pasteboard)
      XCTAssertEqual(model.snips.first { $0.id == id }?.isDone, true)
    }
    var undoing = snips[0].id
    try await measure("undo-done", prepare: {
      undoing = snips[next].id
      next += 1
      await model.setDoneNow(true, ids: [undoing], to: pasteboard)
      XCTAssertEqual(try XCTUnwrap(model.toast).action, .undoDone)
    }) {
      let toast = try XCTUnwrap(model.toast)
      await model.performToastActionNow(toast)
      XCTAssertEqual(model.snips.first { $0.id == undoing }?.isDone, false)
    }
    try await measure("undo-delete", prepare: {
      undoing = snips[next].id
      next += 1
      await model.deleteSelectionNow(ids: [undoing])
      XCTAssertEqual(try XCTUnwrap(model.toast).action, .undoDelete)
    }) {
      let toast = try XCTUnwrap(model.toast)
      await model.performToastActionNow(toast)
      XCTAssertTrue(model.snips.contains { $0.id == undoing })
    }
    try await measure("delete") {
      let id = snips[next].id
      next += 1
      await model.deleteSelectionNow(ids: [id])
      XCTAssertFalse(model.snips.contains { $0.id == id })
    }

    // The calls behind the iOS model's load, edit and Done, without a simulator.
    let session = SavedSnipsSession(library: assembly.library, userActions: assembly.userActions,
      userActionsFactory: assembly.userActionsFactory, recoveryScope: assembly.recoveryScope)
    let handler = lifecycle.makeCloudSyncHandler(operationGate: AsyncOperationGate())
    func states() async { _ = try? await handler.syncedAttachmentStates() }
    try await measure("ios-load") {
      _ = await session.state(sortedBy: .manual)
      await states()
    }
    try await measure("ios-edit") {
      _ = try await session.performUserCommandWithResult(.update(id: snips[0].id, content: "iOS \(UUID())",
        attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
      _ = await session.refreshRecovery()
      await states()
    }
    try await measure("ios-mark-done") {
      let id = snips[next].id
      next += 1
      let change = try await session.setDone(ids: [id], done: true, sortedBy: .manual)
      XCTAssertTrue(change.didChange)
      _ = await session.refreshRecovery()
      await states()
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
