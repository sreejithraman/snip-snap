import Darwin
import Foundation
import SnipSnapCore
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// Throwaway W13 benchmark: the library calls behind each user action, run unchanged on every side.
final class ActionBench: XCTestCase {
  func testActions() async throws {
    let environment = ProcessInfo.processInfo.environment
    for count in (environment["BENCH_SIZES"] ?? "100").split(separator: ",").compactMap({ Int($0) }) {
      for sync in [true, false] { try await run(count, sync: sync) }
    }
  }

  private func run(_ count: Int, sync: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ActionBench-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let modeRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
    let localURL = root.appendingPathComponent("Local/snips.store")
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let snips = (0..<count).map { index in
      Snip(createdAt: base.addingTimeInterval(Double(index)),
        content: "Synthetic snip \(index). " + String(repeating: "Some saved text. ", count: 12),
        origin: .quickEntry, isDone: index % 10 == 9, doneAt: index % 10 == 9 ? base : nil,
        pinnedAt: index % 100 == 55 ? base.addingTimeInterval(Double(index)) : nil,
        manualSortKey: .legacy(Int64(index)))
    }
    if sync {
      let seeded = try SwiftDataSyncModePersistence(rootURL: modeRoot)
      try await seeded.seedEmptyActiveStore(namespace: CloudCollectionDescriptor.fresh(ownerName: "owner")
        .namespace(cloudScope: "private", accountLineage: "account").binding)
    }
    func assemble() throws -> SnipLibraryAssembly {
      SnipLibraryAssembly(library: try SwiftDataSnipLibrary(storeURL: localURL), syncModeRootURL: modeRoot)
    }
    do {
      let assembly = try assemble()
      _ = try await assembly.library.perform(.restore(snips: snips), sortedBy: .manual)
    }
    let session = makeSession(try assemble())

    var samples: [String: [Double]] = [:], order: [String] = []
    func time(_ name: String, _ index: Int, _ body: () async throws -> Void) async throws {
      let start = cpu()
      try await body()
      let used = cpu() - start
      if index == 0 { order.append(name) } else { samples[name, default: []].append(used) }
    }
    for index in 0..<(count >= 5_000 ? 6 : 9) {
      let target = snips[10 + index * 10].id
      try await time("open-after-a-change", index) {
        let state = await session.state(sortedBy: .manual)
        XCTAssertGreaterThanOrEqual(state.snapshot.snips.count, count - 20)
      }
      try await time("open-again", index) {
        let state = await session.state(sortedBy: .manual)
        XCTAssertGreaterThanOrEqual(state.snapshot.snips.count, count - 20)
      }
      try await time("edit", index) {
        let result = try await session.performUserCommandWithResult(.update(id: target, content: "Edited \(UUID())",
          attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
        XCTAssertTrue(result.didChange)
      }
      try await time("add", index) {
        let result = try await session.performUserCommandWithResult(.add(content: "Added \(UUID())", origin: .quickEntry,
          source: nil, listID: SnipList.inboxID, attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
        XCTAssertTrue(result.didChange)
      }
      var token: UUID?
      try await time("done", index) {
        let change = try await session.setDone(ids: [target], done: true, sortedBy: .manual)
        XCTAssertTrue(change.didChange)
        token = change.undo?.id
      }
      let undo = try XCTUnwrap(token)
      try await time("undo-done", index) {
        let undone = try await session.restoreDone(token: undo, sortedBy: .manual)
        XCTAssertNotNil(undone)
      }
      try await time("move", index) {
        let result = try await session.performUserCommandWithResult(
          .place(ids: [target], in: SnipList.inboxID, before: snips[17 + index * 10].id, basedOn: .manual), sortedBy: .manual)
        XCTAssertTrue(result.didChange)
      }
      let deletion = UUID()
      try await time("delete", index) {
        _ = try await session.delete(ids: [target], token: deletion, sortedBy: .manual)
      }
      try await time("undo-delete", index) {
        let restored = try await session.restoreDeletion(token: deletion, sortedBy: .manual)
        XCTAssertNotNil(restored)
      }
      try await time("launch-and-first-read", index) {
        let state = await makeSession(try assemble()).state(sortedBy: .manual)
        XCTAssertGreaterThanOrEqual(state.snapshot.snips.count, count - 20)
      }
    }
    for name in order {
      let values = samples[name]!.sorted()
      report("BENCH n=\(count) sync=\(sync) action=\(name) cpu_ms=\(f(values[values.count / 2])) min=\(f(values[0])) runs=\(values.count)")
    }
  }

  private func makeSession(_ assembly: SnipLibraryAssembly) -> SavedSnipsSession {
    SavedSnipsSession(library: assembly.library, userActions: assembly.userActions,
      userActionsFactory: assembly.userActionsFactory, recoveryScope: assembly.recoveryScope)
  }

  /// A settled sync event on a library whose records are all synced.
  func testSyncEvent() async throws {
    let count = Int(ProcessInfo.processInfo.environment["BENCH_SYNCED"] ?? "50")!
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("EventBench-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let data = CloudZoneID(name: "data", ownerName: "owner"), payload = CloudZoneID(name: "payload", ownerName: "owner")
    let namespace = CloudSyncNamespace(cloudScope: "private", accountLineage: "account", generation: UUID(), zones: [data, payload])
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let server = FakeCloudServer()
    let writer = FakeCloudRecordTransport(server: server, namespace: namespace)
    try await writer.start(state: nil)
    let list = try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: data)
    let drafts = try (0..<count).map {
      try CloudFullRecordCodec.snipDraft(Snip(content: "Synced \($0)", origin: .quickEntry), in: data)
    }
    let seeded = try await writer.send(CloudOutboundBatch(
      operations: [.save(list)] + drafts.map { .save($0) }, zonesToSave: [data, payload]))
    try await writer.confirmApplied(seeded.id)
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: data, payloadZone: payload)
    try await CloudFullSyncCoordinator(store: store,
      transport: FakeCloudRecordTransport(server: server, namespace: namespace)).fetchRemote()
    let transport = AutomaticSyncTransportProbe()
    let coordinator = CloudFullSyncCoordinator(store: store, transport: transport)
    _ = try await coordinator.prepareAutomaticSync()
    var samples: [Double] = []
    for index in 0..<8 {
      await transport.enqueue(.checkpoint(UUID(), CloudEngineStateEnvelope(
        namespace: namespace, serialization: Data("next\(index)".utf8), requiresInitialFetch: false)))
      let start = cpu()
      let outcome = try await coordinator.processAutomaticChanges()
      samples.append(cpu() - start)
      XCTAssertTrue(outcome.settled)
    }
    let snapshot = try await library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(snapshot.snips.count, count)
    let values = samples.dropFirst().sorted()
    report("BENCH n=\(count) sync=true action=settled-sync-event cpu_ms=\(f(values[values.count / 2])) min=\(f(values[0])) runs=\(values.count)")
  }
}

private func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6 }
private func f(_ value: Double) -> String { String(format: "%.1f", value) }
private func report(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
