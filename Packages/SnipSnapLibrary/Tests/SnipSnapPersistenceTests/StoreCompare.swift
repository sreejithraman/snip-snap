import Darwin
import Foundation
import SnipSnapCore
import SnipSnapTestSupport
import SwiftData
import XCTest

@testable import SnipSnapPersistence

private struct Seeded: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

private func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

/// Throwaway: PR #554's load and save against the new ones, on copies of the same store.
final class StoreCompare: XCTestCase {
  func testOldAndNewReadAndSaveTheSameStore() async throws {
    let cases = Int(ProcessInfo.processInfo.environment["COMPARE_CASES"] ?? "20")!
    var tally: [String: Int] = [:]
    var different = 0, saved = 0, refused = 0, damagedCases = 0
    for seed in 0..<cases {
      var random = Seeded(state: UInt64(seed))
      let root = FileManager.default.temporaryDirectory.appendingPathComponent("Compare-\(UUID())")
      defer { try? FileManager.default.removeItem(at: root) }
      let base = root.appendingPathComponent("base/snips.store")
      let count = seed % 25 == 24 ? 700 : [0, 1, 5, 30, 60][seed % 5]
      var removed = try await build(base, count: count, random: &random)
      let damage = seed % 2 == 1 ? try harm(base, random: &random, removed: &removed) : []
      if !damage.isEmpty { damagedCases += 1 }
      try StoreSQL.run(["PRAGMA wal_checkpoint(TRUNCATE)"], on: base)
      for side in ["old", "new"] {
        try FileManager.default.copyItem(at: base.deletingLastPathComponent(), to: root.appendingPathComponent(side))
      }
      let oldURL = root.appendingPathComponent("old/snips.store"), newURL = root.appendingPathComponent("new/snips.store")
      let oldContainer = try SwiftDataSnipLibrary.makeContainer(storeURL: oldURL)
      let newContainer = try SwiftDataSnipLibrary.makeContainer(storeURL: newURL)
      let oldContext = SwiftDataSnipLibrary.makeContext(container: oldContainer)
      let oldLoaded = try LegacyStore.load(context: oldContext, seenRequestIDs: [])
      var reader: StoredLibraryReader?
      var fallbacks = 0
      let newLoaded = try SwiftDataSnipLibrary.read(container: newContainer, reader: &reader, seenRequestIDs: [],
        diagnostics: AppDiagnosticRecorder { event in say("DIAGNOSTIC seed=\(seed) \(event.line)") })
      if reader == nil { fallbacks += 1 }
      XCTAssertEqual(fallbacks, 0, "seed \(seed) fell back")
      XCTAssertTrue(same(oldLoaded.state, newLoaded.state), "seed \(seed) read differently after \(damage)")
      // Each side starts from its own read, as the app does.
      for step in 0..<3 {
        let old = step == 0 ? oldLoaded : try LegacyStore.load(context: SwiftDataSnipLibrary.makeContext(container: oldContainer), seenRequestIDs: [])
        // An import reads through SwiftData, then saves the planned library.
        let new: SwiftDataSnipLibrary.LoadedStore
        switch step {
        case 0: new = newLoaded
        case 1: new = try SwiftDataSnipLibrary.read(container: newContainer, reader: &reader, seenRequestIDs: [], diagnostics: AppDiagnosticRecorder { _ in })
        default: new = try SwiftDataSnipLibrary.load(context: SwiftDataSnipLibrary.makeContext(container: newContainer), seenRequestIDs: [])
        }
        var state = old.state
        var commands: [(name: String, command: SnipLibraryCommand)] = []
        if step < 2 {
          for _ in 0..<Int.random(in: 1...3, using: &random) { commands.append(command(for: state, removed: removed, random: &random)) }
        }
        var names = commands.map(\.name)
        do {
          for command in commands {
            _ = try state.perform(command.command, prepareAttachments: { urls, _ in
              urls.map { SnipAttachment(id: UUID(), fileName: $0.lastPathComponent, relativePath: "\(UUID())/\($0.lastPathComponent)", contentType: nil, byteCount: 3) }
            }, pruneAttachments: { _, _ in })
          }
        } catch { refused += 1; names.append("refused") }
        if step == 2 {
          do {
            let plan = try importPlan(into: state, removed: removed, random: &random)
            var requests = state.seenRequestIDs
            for snip in plan.snips { requests.insert(snip.requestID) }
            requests.formUnion(plan.additionalSeenRequestIDs)
            let planned = SnipLibraryState(snips: plan.snips, lists: plan.lists, seenRequestIDs: requests)
            try SwiftDataSnipLibrary.validate(planned)
            state = planned
            names = ["import"]
            tally["importedSnips", default: 0] += plan.snips.count - old.state.snips.count
            tally["importedLists", default: 0] += plan.lists.count - old.state.lists.count
            tally["importedConflicts", default: 0] += plan.result.recoveredSourceSnipIDs.count
          } catch { refused += 1; names = ["importRefused"]; say("IMPORT refused seed=\(seed) \(error) damage=\(damage)") }
        }
        for name in names { tally[name, default: 0] += 1 }
        let oldWrite = SwiftDataSnipLibrary.makeContext(container: oldContainer)
        // The old save needs the objects its own context loaded.
        let oldAgain = try LegacyStore.load(context: oldWrite, seenRequestIDs: [])
        try LegacyStore.applyChanges(from: oldAgain, to: state, context: oldWrite)
        try oldWrite.save()
        let newWrite = SwiftDataSnipLibrary.makeContext(container: newContainer)
        try SwiftDataSnipLibrary.applyChanges(from: new, to: state, context: newWrite)
        try newWrite.save()
        saved += 1
        let oldRows = try StoreDump.lines(oldURL), newRows = try StoreDump.lines(newURL)
        if oldRows != newRows {
          different += 1
          let extra = Set(newRows).subtracting(oldRows).sorted().prefix(3), lost = Set(oldRows).subtracting(newRows).sorted().prefix(3)
          say("DIFFERENT seed=\(seed) step=\(step) commands=\(names) damage=\(damage)\n  new only: \(extra)\n  old only: \(lost)")
        }
      }
    }
    say("COMPARE cases=\(cases) damaged=\(damagedCases) saves=\(saved) different=\(different) refused=\(refused)")
    say("COMPARE commands \(tally.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
    XCTAssertEqual(different, 0)
    XCTAssertGreaterThan(saved, 0)
  }

  /// Plans an import the way the app does: some snips already here, some changed elsewhere, some new.
  private func importPlan(into state: SnipLibraryState, removed: [Snip], random: inout Seeded) throws -> SnipLibraryTransferPlan {
    let here = state.allSnips(sortMode: .manual), lists = state.allLists()
    let ids = Set(here.map(\.id)), listIDs = Set(lists.map(\.id))
    let newList = SnipList(id: UUID(), desiredName: lists.last!.desiredName, resolvedName: lists.last!.resolvedName,
      systemImage: "star", color: .blue, sortKey: .legacy(40))
    var incoming = Array(here.shuffled(using: &random).prefix(6))
    for index in incoming.indices where index % 2 == 0 { incoming[index].content = "Changed elsewhere \(index)" }
    incoming += removed.filter { !ids.contains($0.id) && listIDs.contains($0.listID) }
    let file = SnipAttachment(id: UUID(), fileName: "in", relativePath: "\(UUID())/in", contentType: nil, byteCount: 9)
    for index in 0..<4 {
      let doneAt: Date? = index == 1 ? Date(timeIntervalSince1970: 1_700_000_900) : nil
      let pinnedAt: Date? = index == 2 ? Date(timeIntervalSince1970: 1_700_000_901) : nil
      let listID: UUID = index == 0 ? newList.id : SnipList.inboxID
      let files: [SnipAttachment] = index == 3 ? [file] : []
      incoming.append(Snip(content: "Imported \(index)", origin: .quickEntry, listID: listID,
        isDone: index == 1, doneAt: doneAt, pinnedAt: pinnedAt,
        manualSortKey: .legacy(Int64(index)), attachments: files))
    }
    func snapshot(_ snips: [Snip], _ lists: [SnipList], _ requests: Set<UUID> = []) -> SnipLibraryTransferSnapshot {
      var bytes: [UUID: Data] = [:]
      for snip in snips { for attachment in snip.attachments { bytes[attachment.id] = Data(count: 9) } }
      return SnipLibraryTransferSnapshot(revision: 0, snips: snips, lists: lists,
        attachmentData: bytes, additionalSeenRequestIDs: requests)
    }
    return try SnipLibraryTransferPlanner.plan(source: snapshot(incoming, lists + [newList], [UUID()]),
      target: snapshot(here, lists), transitionID: UUID())
  }

  private func same(_ left: SnipLibraryState, _ right: SnipLibraryState) -> Bool {
    left.allSnips(sortMode: .manual) == right.allSnips(sortMode: .manual)
      && left.allLists() == right.allLists() && left.seenRequestIDs == right.seenRequestIDs
  }

  /// Returns snips that were saved once and then deleted, for later restores.
  private func build(_ url: URL, count: Int, random: inout Seeded) async throws -> [Snip] {
    let library = try SwiftDataSnipLibrary(storeURL: url)
    var lists = [SnipList.inboxID]
    for index in 0..<3 {
      let made = try await library.perform(.createList(name: "List \(index)", systemImage: "tray", color: index == 0 ? .red : nil), sortedBy: .manual)
      if case .listCreated(let list) = made.outcome { lists.append(list.id) }
    }
    let shared = (0..<3).map { SnipAttachment(id: UUID(), fileName: "f\($0)", relativePath: "\(UUID())/f\($0)", contentType: "public.data", byteCount: 9) }
    let snips = (0..<count).map { index in
      let done = Bool.random(using: &random), pinned = !done && Int.random(in: 0..<4, using: &random) == 0
      return Snip(createdAt: Date(timeIntervalSince1970: Double(1_700_000_000 + index)), content: "Snip \(index)",
        origin: index % 3 == 0 ? .agent : .quickEntry,
        source: index % 3 == 0 ? SnipSource(applicationName: "", agentContext: SnipAgentContext(sessionTitle: "T\(index)")) : nil,
        listID: lists.randomElement(using: &random)!, isDone: done,
        doneAt: done && Bool.random(using: &random) ? Date(timeIntervalSince1970: 1_700_000_500) : nil,
        pinnedAt: pinned ? Date(timeIntervalSince1970: Double(1_700_000_100 + index)) : nil,
        manualSortKey: .legacy(Int64(index)),
        attachments: Int.random(in: 0..<5, using: &random) == 0 ? Array(shared.shuffled(using: &random).prefix(2)) : [])
    }
    if !snips.isEmpty { _ = try await library.perform(.restore(snips: snips), sortedBy: .manual) }
    let gone = Array(snips.shuffled(using: &random).prefix(count / 6))
    if !gone.isEmpty { _ = try await library.perform(.delete(ids: Set(gone.map(\.id))), sortedBy: .manual) }
    return gone
  }

  /// Leaves the store as an older build, a partial sync or damage could.
  private func harm(_ url: URL, random: inout Seeded, removed: inout [Snip]) throws -> [String] {
    let snip = "ZSTOREDSNIPRECORD", meta = "ZSTOREDLIBRARYMETADATARECORD"
    let options: [(String, [String])] = [
      ("missing order records", ["DELETE FROM \(meta) WHERE Z_PK % 3 = 0"]),
      ("no order records", ["DELETE FROM \(meta)"]),
      ("changed order records", ["UPDATE \(meta) SET ZORDERKEYDATA = x'4005' WHERE Z_PK % 5 = 0"]),
      ("named snip records", ["UPDATE \(meta) SET ZDESIREDNAME = 'Stray' WHERE Z_PK % 4 = 0"]),
      ("unnamed list records", ["UPDATE \(meta) SET ZDESIREDNAME = NULL WHERE ZKIND = 'list'"]),
      ("orphan side rows", ["DELETE FROM \(snip) WHERE Z_PK % 4 = 0"]),
      ("missing requests", ["DELETE FROM ZSTOREDREQUESTRECORD WHERE Z_PK % 2 = 0"]),
      ("leftover done rows", ["UPDATE \(snip) SET ZISDONE = 0 WHERE Z_PK % 2 = 0"]),
      ("pinned and done", ["UPDATE \(snip) SET ZISDONE = 1"]),
      ("orphan attachments", ["DELETE FROM ZSTOREDSNIPATTACHMENTREFERENCE WHERE Z_PK % 2 = 0"]),
    ]
    let chosen = options.shuffled(using: &random).prefix(Int.random(in: 1...3, using: &random))
    let before = try SwiftDataSnipLibrary.load(context: SwiftDataSnipLibrary.makeContext(container: SwiftDataSnipLibrary.makeContainer(storeURL: url)), seenRequestIDs: []).state
    for (_, sql) in chosen { try StoreSQL.run(sql, on: url) }
    if chosen.contains(where: { $0.0 == "orphan side rows" }) {
      let kept = Set(try StoreSQL.withDatabase(url) { try StoreSQL.strings("SELECT hex(ZID) FROM \(snip)", in: $0) })
      removed += before.snips.filter { !kept.contains($0.id.uuidString.replacingOccurrences(of: "-", with: "")) }
        .map { var snip = $0; snip.pinnedAt = nil; return snip }
    }
    return chosen.map(\.0)
  }

  private func command(for state: SnipLibraryState, removed: [Snip], random: inout Seeded) -> (name: String, command: SnipLibraryCommand) {
    let ids = state.snips.map(\.id), lists = state.lists.map(\.id)
    func some(_ random: inout Seeded) -> Set<UUID> { Set(ids.shuffled(using: &random).prefix(Int.random(in: 1...max(1, Bool.random(using: &random) ? 3 : ids.count), using: &random))) }
    let id = ids.randomElement(using: &random) ?? UUID(), list = lists.randomElement(using: &random) ?? SnipList.inboxID
    let file = URL(fileURLWithPath: "/nowhere/new.txt"), now = Date(timeIntervalSince1970: 1_700_009_999)
    switch Int.random(in: 0..<16, using: &random) {
    case 0: return ("add", .add(content: "Added", origin: .quickEntry, source: nil, listID: list, attachmentURLs: Bool.random(using: &random) ? [file] : [], requestID: UUID(), now: now))
    case 1: return ("createList", .createList(name: "New \(UInt32.random(in: 0...999, using: &random))", systemImage: "star", color: .blue))
    case 2: return ("updateList", .updateList(id: list, name: "Renamed \(UInt32.random(in: 0...999, using: &random))", systemImage: "leaf", color: .set(nil)))
    case 3: return ("deleteList", .deleteList(id: list))
    case 4: return ("moveList", .moveList(id: list, before: lists.randomElement(using: &random)))
    case 5: return ("update", .update(id: id, content: "Edited", attachmentURLs: Bool.random(using: &random) ? nil : [file], expectedUpdatedAt: nil, now: now))
    case 6: return ("removeAttachments", .update(id: id, content: "Edited", attachmentURLs: [], expectedUpdatedAt: nil, now: now))
    case 7: return ("delete", .delete(ids: some(&random)))
    case 8: return ("restore", .restore(snips: removed.filter { !ids.contains($0.id) && lists.contains($0.listID) }))
    case 9: return ("merge", .merge(ids: some(&random), now: now))
    case 10: return ("setPinned", .setPinned(ids: some(&random), pinned: Bool.random(using: &random)))
    case 11: return ("togglePinned", .togglePinned(id: id))
    case 12: return ("setDone", .setDone(ids: some(&random), done: Bool.random(using: &random)))
    case 13: return ("moveChronologically", .moveChronologically(ids: Array(some(&random)), to: list))
    case 14: return ("place", .place(ids: Array(some(&random)), in: list, before: ids.randomElement(using: &random), basedOn: Bool.random(using: &random) ? .manual : .chronological))
    default: return ("batch", .batch([.setDone(ids: some(&random), done: true), .updateList(id: list, name: "Batched", systemImage: "leaf"), .delete(ids: [id])]))
    }
  }
}

/// Throwaway: what the second Core Data stack holds, what a kept read weighs, and sort costs.
final class ReaderProbes: XCTestCase {
  private func seeded(_ count: Int) async throws -> (URL, SwiftDataSnipLibrary) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("Probe-\(UUID())/snips.store")
    let library = try SwiftDataSnipLibrary(storeURL: url)
    _ = try await library.perform(.restore(snips: (0..<count).map { index in
      Snip(createdAt: Date(timeIntervalSince1970: Double(1_700_000_000 + (index * 7919) % count)),
        content: "Synthetic snip \(index). " + String(repeating: "Some saved text. ", count: 12),
        origin: .quickEntry, isDone: index % 10 == 1, pinnedAt: index % 100 == 0 ? Date() : nil, manualSortKey: .legacy(Int64((index * 104_729) % count)))
    }), sortedBy: .manual)
    return (url, library)
  }

  func testLocksHeldWhileIdle() async throws {
    let (url, library) = try await seeded(200)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let held = await library.container
    let container = try XCTUnwrap(held)
    // The library already has its own reader, so start from a store with only SwiftData open.
    let plainURL = url.deletingLastPathComponent().appendingPathComponent("Plain/snips.store")
    try FileManager.default.createDirectory(at: plainURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try StoreSQL.run(["VACUUM INTO '\(plainURL.path)'"], on: url)
    let plain = try SwiftDataSnipLibrary.makeContainer(storeURL: plainURL)
    _ = try SwiftDataSnipLibrary.load(context: SwiftDataSnipLibrary.makeContext(container: plain), seenRequestIDs: [])
    let alone = try locks(plainURL)
    var reader: StoredLibraryReader? = try StoredLibraryReader(container: plain)
    XCTAssertEqual(try reader?.rows().snips.count, 200)
    let both = try locks(plainURL)
    reader = nil
    let after = try locks(plainURL)
    say("LOCKS swiftdata alone: \(alone)\nLOCKS with idle reader: \(both)\nLOCKS reader closed: \(after)")
    XCTAssertEqual(alone, both)
    withExtendedLifetime((container, plain)) {}
  }

  /// fcntl locks are invisible to the process that holds them, so ask from another one.
  private func locks(_ url: URL) throws -> String {
    let script = """
      import fcntl, struct, sys
      for name, start, count in (("", 0x40000000, 512), ("-shm", 120, 9)):
          with open(sys.argv[1] + name, "r+b") as f:
              held = []
              for offset in ([0x40000000, 0x40000001] + [0x40000002]) if name == "" else range(start, start + count):
                  length = 510 if offset == 0x40000002 else 1
                  q = struct.pack("qqihh", offset, length, 0, fcntl.F_WRLCK, 0)
                  r = struct.unpack("qqihh", fcntl.fcntl(f, fcntl.F_GETLK, q))
                  if r[3] != fcntl.F_UNLCK: held.append((offset, "read" if r[3] == fcntl.F_RDLCK else "write"))
              print(name or "main", held, end=" ")
      """
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I", "-c", script, url.path]
    process.standardOutput = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
    return String(decoding: output, as: UTF8.self)
  }

  func testMemoryOfAKeptRead() async throws {
    for count in [1_000, 5_000] {
      let (url, seedLibrary) = try await seeded(count)
      _ = seedLibrary
      for keepsSnapshot in [false, true] {
        var cache: LibraryReadCache? = LibraryReadCache()
        var snapshot: SnipLibrarySnapshot?
        do {
          let library = try SwiftDataSnipLibrary(storeURL: url, readsOnOpen: false, readCache: try XCTUnwrap(cache))
          snapshot = try await library.checkedSnapshot(sortedBy: .manual)
          snapshot = try await library.checkedSnapshot(sortedBy: .manual)
        }
        XCTAssertEqual(snapshot?.snips.count, count)
        if !keepsSnapshot { snapshot = nil }
        try await Task.sleep(for: .milliseconds(200))
        let with = inUse()
        cache = nil
        let without = inUse()
        say("MEMORY n=\(count) app_holds_snapshot=\(keepsSnapshot) kept_read_bytes=\(with - without)")
        withExtendedLifetime(snapshot) {}
      }
      try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
  }
  private func inUse() -> Int {
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil, &stats)
    return Int(stats.size_in_use)
  }

  func testOldAndNewSortsAgree() throws {
    var random = Seeded(state: 7), compared = 0
    for round in 0..<300 {
      let base = Date(timeIntervalSince1970: 1_700_000_000)
      // Few distinct values, so ties at every level are common.
      var snips: [Snip] = []
      for index in 0..<Int.random(in: 0...80, using: &random) {
        let created = Double(Int.random(in: 0..<6, using: &random))
        let pinned = Double(Int.random(in: 0..<3, using: &random))
        let isPinned = Int.random(in: 0..<3, using: &random) == 0
        let pinnedAt: Date? = isPinned ? base.addingTimeInterval(pinned) : nil
        let key = Int64.random(in: 0..<6, using: &random)
        snips.append(Snip(createdAt: base.addingTimeInterval(created), content: "\(round) \(index)",
          origin: .quickEntry, isDone: Bool.random(using: &random), pinnedAt: pinnedAt, manualSortKey: .legacy(key)))
      }
      for mode in [SnipSortMode.manual, .chronological, .oldestFirst] {
        XCTAssertTrue(oldSorted(snips, by: mode) == Snip.sorted(snips, by: mode), "\(mode)")
        compared += 1
      }
    }
    say("SORT compared=\(compared)")
  }
  private func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6 }

    private func oldSorted(_ snips: [Snip], by mode: SnipSortMode) -> [Snip] {
        snips.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            if let left = lhs.pinnedAt, let right = rhs.pinnedAt, left != right {
                return left > right
            }
            switch mode {
            case .chronological, .oldestFirst:
                if lhs.isDone != rhs.isDone {
                    return !lhs.isDone
                }
                if lhs.createdAt != rhs.createdAt {
                    return mode == .oldestFirst && !lhs.isPinned
                        ? lhs.createdAt < rhs.createdAt : lhs.createdAt > rhs.createdAt
                }
            case .manual:
                if lhs.isDone != rhs.isDone {
                    return !lhs.isDone
                }
                if lhs.manualSortKey != rhs.manualSortKey {
                    return lhs.manualSortKey < rhs.manualSortKey
                }
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}
