import CloudKit
import Darwin
import Foundation
import SnipSnapCloud
import SnipSnapCore
import SnipSnapPersistence
import Synchronization

// Throwaway harness: idle clipboard sync passes through the real service, store and CloudKit
// transport codec. Only the CloudKit network calls are faked, with records backed by files.

final class FakeDatabase: Sendable {
    private struct Contents { var assets: [String: URL] = [:]; var reads = 0; var writes = 0 }
    private let contents = Mutex(Contents())
    let directory: URL
    init(directory: URL) { self.directory = directory }
    var counts: (reads: Int, writes: Int) { contents.withLock { ($0.reads, $0.writes) } }

    var calls: CloudKitDatabaseCalls {
        CloudKitDatabaseCalls(
            record: { [self] id, _ in
                let url = contents.withLock { $0.reads += 1; return $0.assets[id.recordName] }
                guard let url else { throw CKError(.unknownItem) }
                let record = id.recordName == "manifest"
                    ? ClipboardCloudRecordCodec.manifestRecord(id: id) : ClipboardCloudRecordCodec.payloadRecord(id: id)
                ClipboardCloudRecordCodec.setPayload(url, on: record)
                return record
            },
            modifyRecords: { [self] saving, deleting, _, _, _ in
                var results: CloudKitDatabaseCalls.RecordResults = ([:], [:])
                for record in saving {
                    guard let source = (record["payload"] as? CKAsset)?.fileURL else { throw CKError(.assetFileNotFound) }
                    let copy = directory.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.copyItem(at: source, to: copy)
                    contents.withLock { $0.assets[record.recordID.recordName] = copy; $0.writes += 1 }
                    results.saveResults[record.recordID] = .success(record)
                }
                for id in deleting {
                    contents.withLock { $0.assets[id.recordName] = nil }
                    results.deleteResults[id] = .success(())
                }
                return results
            },
            modifyRecordZones: { _, _, _ in ([:], [:]) },
            saveZone: { zone, _ in zone }
        )
    }
}

func cpuSeconds() -> Double {
    var time = timespec()
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
    return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
}

func footprint() -> UInt64 {
    var info = rusage_info_v4()
    withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    return info.ri_phys_footprint
}

final class PeakSampler: Sendable {
    private let state = Mutex((peak: UInt64(0), done: false))
    private let ended = DispatchSemaphore(value: 0)
    func start() {
        Thread.detachNewThread { [self] in
            while !state.withLock({ $0.done }) {
                let now = footprint()
                state.withLock { $0.peak = max($0.peak, now) }
                usleep(500)
            }
            ended.signal()
        }
    }
    func stop() -> UInt64 { state.withLock { $0.done = true }; ended.wait(); return state.withLock { $0.peak } }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func history(size: String) -> ClipboardHistoryState {
    var random = SeededGenerator(state: 42)
    func blob(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { bytes in
            let words = bytes.bindMemory(to: UInt64.self)
            for index in words.indices { words[index] = random.next() }
        }
        return data
    }
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    func text(_ index: Int) -> ClipboardEntry {
        ClipboardEntry(capturedAt: now.addingTimeInterval(Double(-index)), sourceApplication: "Bench", items: [
            .init(representations: [.init(type: "public.utf8-plain-text",
                                          data: Data("entry \(index) ".utf8) + Data(String(repeating: "word ", count: 40).utf8))])
        ])
    }
    func image(_ index: Int, bytes: Int) -> ClipboardEntry {
        ClipboardEntry(capturedAt: now.addingTimeInterval(Double(-index)), sourceApplication: "Bench", items: [
            .init(representations: [.init(type: "public.png", data: blob(bytes))])
        ])
    }
    switch size {
    case "small": return ClipboardHistoryState(entries: (0..<20).map(text))
    case "20MB": return ClipboardHistoryState(entries: (0..<60).map(text) + (60..<100).map { image($0, bytes: 376 * 1_024) })
    // The whole 96 MB unpinned budget; base64 makes the file a third larger.
    case "max": return ClipboardHistoryState(entries: (0..<8).map { image($0, bytes: 12 * 1_024 * 1_024) })
    default: fatalError("unknown size \(size)")
    }
}

@MainActor func run(size: String, label: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("clipbench-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("cloud"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("clipboard.json")
    let store = ClipboardHistoryStore(url: url)
    let database = FakeDatabase(directory: root.appendingPathComponent("cloud"))
    let service = ClipboardCloudSyncService(store: store, syncRootURL: root, makeTransport: { scope in
        CloudKitClipboardTransport(generation: scope, bound: .standard, calls: database.calls)
    })
    try await store.save(history(size: size))
    // The Mac model's own copy, merged after each pass as ClipboardHistory.mergeCommittedHistory does.
    var state = try await store.load()
    let entryCount = state.entries.count
    func pass() async throws {
        #if FIX
        if case .updated(let updated) = try await service.synchronizeChanges(generation: "bench", isEnabled: { true }) {
            state.merge(updated)
            _ = state.limitUnpinned(to: ClipboardHistoryState.limit)
        }
        #else
        let updated = try await service.synchronize(generation: "bench", isEnabled: { true })
        state.merge(updated)
        _ = state.limitUnpinned(to: ClipboardHistoryState.limit)
        #endif
    }
    for _ in 0..<3 { try await pass() }
    let fileBytes = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! Int
    let before = database.counts
    let passes = size == "small" ? 200 : 10
    BenchCounter.reset()
    var cpu: [Double] = []
    for _ in 0..<passes {
        let start = cpuSeconds()
        try await pass()
        cpu.append(cpuSeconds() - start)
    }
    let (loads, bytes) = BenchCounter.totals
    let after = database.counts
    precondition(after.writes == before.writes, "an idle pass wrote to iCloud")
    precondition(state.entries.count == entryCount, "history changed")
    let resident = footprint()
    let sampler = PeakSampler()
    sampler.start()
    for _ in 0..<5 { try await pass() }
    let peak = sampler.stop()
    cpu.sort()
    func ms(_ value: Double) -> String { String(format: "%.3f", value * 1_000) }
    func mb(_ value: UInt64) -> String { String(format: "%.1f", Double(value) / 1_048_576) }
    print("RESULT \(label) size=\(size) entries=\(entryCount) fileBytes=\(fileBytes) passes=\(passes) "
        + "loadsPerPass=\(Double(loads) / Double(passes)) bytesPerPass=\(bytes / passes) "
        + "manifestReadsPerPass=\(Double(after.reads - before.reads) / Double(passes)) "
        + "cpuMs(min/median/max)=\(ms(cpu.first!))/\(ms(cpu[cpu.count / 2]))/\(ms(cpu.last!)) "
        + "footprintMB(resting/idlePeak)=\(mb(resident))/\(mb(peak))")
}

try await run(size: CommandLine.arguments[1], label: CommandLine.arguments[2])
