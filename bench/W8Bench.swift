import Darwin
import Foundation
import Synchronization
import Testing
import SnipSnapCore
@testable import SnipSnapPersistence
@testable import SnipSnapCloud

// Throwaway: counts what the clipboard history store reads and writes for one action each.
// Synthetic data in a temporary folder. Only iCloud is faked.

private func usage() -> rusage_info_v4 {
    var info = rusage_info_v4()
    withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return info
}
private func mb(_ value: UInt64) -> String { String(format: "%.1f", Double(value) / 1_048_576) }

private final class Peak: Sendable {
    private let state = Mutex((peak: UInt64(0), done: false))
    private let ended = DispatchSemaphore(value: 0)
    init() {
        Thread.detachNewThread { [self] in
            while !state.withLock({ $0.done }) {
                let now = usage().ri_phys_footprint
                state.withLock { $0.peak = max($0.peak, now) }
                usleep(500)
            }
            ended.signal()
        }
    }
    func stop() -> UInt64 { state.withLock { $0.done = true }; ended.wait(); return state.withLock { $0.peak } }
}

private struct Seeded: RandomNumberGenerator {
    var state: UInt64 = 42
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func text(_ value: String, at offset: Double) -> ClipboardEntry {
    ClipboardEntry(capturedAt: now.addingTimeInterval(offset), sourceApplication: "Bench", items: [
        .init(representations: [.init(type: "public.utf8-plain-text", data: Data(value.utf8))])
    ])
}

private func history(_ size: String) -> ClipboardHistoryState {
    var random = Seeded()
    func image(_ index: Int, bytes: Int) -> ClipboardEntry {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt64.self)
            for index in words.indices { words[index] = random.next() }
        }
        return ClipboardEntry(capturedAt: now.addingTimeInterval(Double(-index)), sourceApplication: "Bench",
                              items: [.init(representations: [.init(type: "public.png", data: data)])])
    }
    func line(_ index: Int) -> ClipboardEntry { text("entry \(index) " + String(repeating: "word ", count: 40), at: Double(-index)) }
    switch size {
    case "15KB": return ClipboardHistoryState(entries: (0..<20).map(line))
    case "21MB": return ClipboardHistoryState(entries: (0..<60).map(line) + (60..<100).map { image($0, bytes: 376 * 1_024) })
    // As 21MB after two years of about 27 trimmed entries a day.
    case "21MB-aged":
        return ClipboardHistoryState(entries: history("21MB").entries, retentionTombstones: Dictionary(uniqueKeysWithValues:
            (0..<20_000).map { (UUID(), now.addingTimeInterval(Double(-$0) * 3_000 - 1_000)) }))
    case "136MB": return ClipboardHistoryState(entries: (0..<8).map { image($0, bytes: 12 * 1_024 * 1_024) })
    default: fatalError(size)
    }
}

/// Every regular file below `root` with what identifies one version of it.
private func files(below root: URL) -> [String: (key: String, size: Int)] {
    var found: [String: (key: String, size: Int)] = [:]
    for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! {
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { continue }
        found[url.path] = ("\(status.st_ino)-\(status.st_mtimespec.tv_sec).\(status.st_mtimespec.tv_nsec)", Int(status.st_size))
    }
    return found
}

private actor BenchCloud: ClipboardCloudTransport {
    private var snapshot = ClipboardCloudSnapshot()
    private var serial = 0
    func fetch() -> ClipboardCloudSnapshot { snapshot }
    func save(_ new: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation) {
        serial += 1
        snapshot = ClipboardCloudSnapshot(entries: new.entries, tombstones: new.tombstones, retentionTombstones: new.retentionTombstones,
                                          unpinnedThrough: new.unpinnedThrough, version: Data(String(serial).utf8))
    }
}

@Suite(.serialized) @MainActor struct W8Bench {
    private static let environment = ProcessInfo.processInfo.environment
    private var label: String { Self.environment["W8_LABEL"] ?? "?" }
    private var folder: URL? { Self.environment["W8_FOLDER"].map { URL(fileURLWithPath: $0, isDirectory: true) } }

    @Test func counts() async throws {
        guard let size = Self.environment["W8_COUNTS"] else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("w8-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("clipboard.json")
        try JSONEncoder().encode(history(size)).write(to: url)

        func measure(_ name: String, on store: ClipboardHistoryStore, _ steps: [() async throws -> Void]) async throws {
            var kept = 0, keptFiles = 0, readBytes = 0, readFiles = 0
            #if W8_FIX
            let started = await store.traffic
            #else
            var loads = await store.loadCount
            #endif
            let before = usage(), clock = ContinuousClock.now
            for step in steps {
                let old = files(below: root)
                #if !W8_FIX
                let size = old.first { $0.key.hasSuffix("/clipboard.json") }?.value.size ?? 0
                #endif
                try await step()
                let changed = files(below: root).filter { old[$0.key]?.key != $0.value.key && !$0.key.hasSuffix("binding.json") && !$0.key.hasSuffix(".lock") }
                kept += changed.values.reduce(0) { $0 + $1.size }; keptFiles += changed.count
                #if !W8_FIX
                let after = await store.loadCount
                readBytes += (after - loads) * size; readFiles += after - loads; loads = after
                #endif
            }
            let after = usage(), wall = clock.duration(to: .now) / .milliseconds(1)
            var counted = ""
            #if W8_FIX
            let ended = await store.traffic
            readBytes = ended.bytesRead - started.bytesRead; readFiles = ended.filesRead - started.filesRead
            counted = " storeWroteBytes=\(ended.bytesWritten - started.bytesWritten) storeWroteFiles=\(ended.filesWritten - started.filesWritten) flushes=\(ended.flushes - started.flushes)"
            #endif
            print("RESULT \(label) size=\(size) action=\(name) newFileBytes=\(kept) newFiles=\(keptFiles) kernelLogicalWrites=\(after.ri_logical_writes - before.ri_logical_writes) readBytes=\(readBytes) readFiles=\(readFiles) wallMs=\(String(format: "%.1f", wall))\(counted)")
        }

        // As the Mac app works: it keeps the whole history and merges it into the store.
        var app = ClipboardHistoryState()
        let store = ClipboardHistoryStore(url: url)
        try await measure("launch-old-format", on: store, [{ app = try await store.load() }])
        let first = text("first change " + String(repeating: "x", count: 1_000), at: 5)
        try await measure("first-copy-after-update", on: store, [{ app.insert(first); app.merge(try await store.merge(app)) }])
        let relaunched = ClipboardHistoryStore(url: url)
        try await measure("launch", on: relaunched, [{ app = try await relaunched.load() }])

        let copy = text(String(repeating: "c", count: 1_024), at: 10)
        try await measure("new-1KB-copy", on: relaunched, [{ app.insert(copy); app.merge(try await relaunched.merge(app)) }])
        func recopy(_ offset: Double) -> () async throws -> Void {
            { var again = first; again.capturedAt = now.addingTimeInterval(offset); again.modifiedAt = again.capturedAt
              app.insert(again); app.merge(try await relaunched.merge(app)) }
        }
        try await measure("repeat-copy", on: relaunched, [recopy(20)])
        try await measure("transient-then-restore-marked", on: relaunched, [recopy(30)])
        try await measure("transient-then-restore-unmarked", on: relaunched, [
            { app.insert(text("dictated text", at: 40)); app.merge(try await relaunched.merge(app)) }, recopy(50)
        ])
        let target = app.entries[1].id
        try await measure("pin", on: relaunched, [{ app.merge(try await relaunched.togglePinned(id: target)) }])
        try await measure("unpin", on: relaunched, [{ app.merge(try await relaunched.togglePinned(id: target)) }])
        try await measure("sync-merge-one-clip", on: relaunched, [{
            var shared = app.entries[2]; shared.hasBeenShared = true
            app.merge(try await relaunched.merge(ClipboardHistoryState(entries: [shared])))
        }])
        try await measure("merge-without-change", on: relaunched, [{ _ = try await relaunched.merge(app) }])
        try await measure("delete", on: relaunched, [{ app.delete(id: app.entries[3].id); app.merge(try await relaunched.merge(app)) }])

        let cloud = BenchCloud()
        let sync = ClipboardCloudSyncService(store: relaunched, syncRootURL: root, makeTransport: { _ in cloud })
        func pass() async throws { _ = try await sync.synchronizeChanges(generation: "bench", isEnabled: { true }) }
        for _ in 0..<4 { try await pass() }
        try await measure("copy-with-its-sync-passes", on: relaunched, [
            { app.insert(text(String(repeating: "s", count: 1_024), at: 60)); app.merge(try await relaunched.merge(app)) },
            { try await pass() }, { try await pass() }, { try await pass() }
        ])
        try await measure("clear", on: relaunched, [{ app.clearUnpinned(at: now.addingTimeInterval(100)); app.merge(try await relaunched.merge(app)) }])
    }

    @Test func prepare() async throws {
        guard let size = Self.environment["W8_PREPARE"], let folder else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("clipboard.json")
        try JSONEncoder().encode(history(size)).write(to: url)
        if Self.environment["W8_OLD_FORMAT"] == nil { try await ClipboardHistoryStore(url: url).insert(text("prepared", at: 1)) }
    }

    /// Runs in its own process, so nothing earlier counts towards its memory.
    @Test func memory() async throws {
        guard let size = Self.environment["W8_MEMORY"], let folder else { return }
        let store = ClipboardHistoryStore(url: folder.appendingPathComponent("clipboard.json"))
        let start = usage()
        var peak = Peak()
        var app = try await store.load()
        let launchPeak = peak.stop(), launched = usage()
        peak = Peak()
        app.insert(text(String(repeating: "m", count: 1_024), at: 10))
        app.merge(try await store.merge(app))
        let copyPeak = peak.stop(), copied = usage()
        func ms(_ a: rusage_info_v4, _ b: rusage_info_v4) -> String {
            var base = mach_timebase_info(); mach_timebase_info(&base)
            let ticks = (b.ri_user_time + b.ri_system_time) - (a.ri_user_time + a.ri_system_time)
            return String(format: "%.1f", Double(ticks) * Double(base.numer) / Double(base.denom) / 1e6)
        }
        print("RESULT \(label) memory size=\(size) startMB=\(mb(start.ri_phys_footprint)) launchPeakMB=\(mb(launchPeak)) afterLaunchMB=\(mb(launched.ri_phys_footprint)) copyPeakMB=\(mb(copyPeak)) afterCopyMB=\(mb(copied.ri_phys_footprint)) launchCpuMs=\(ms(start, launched)) copyCpuMs=\(ms(launched, copied)) entries=\(app.entries.count)")
    }
}
