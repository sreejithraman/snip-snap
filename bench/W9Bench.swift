import CloudKit
import Foundation
import Synchronization
import Testing
import SnipSnapCore
import SnipSnapPersistence
@testable import SnipSnapCloud

// Throwaway: counts what clipboard sync moves, through the real service, store and transport.
// Only the CloudKit calls and the clock are faked.

private final class CountingDatabase: Sendable {
    struct Counts { var payloadReads = 0, manifestReads = 0, bytesRead = 0, payloadWrites = 0, manifestWrites = 0, bytesWritten = 0, metadataRequests = 0, metadataRecords = 0, tries = 0 }
    private struct Contents {
        var assets: [String: URL] = [:]
        var counts = Counts()
        var saveAllowance = Int.max
        var readAllowance = Int.max
    }
    private let contents = Mutex(Contents())
    let directory: URL
    init(directory: URL) { self.directory = directory }
    var counts: Counts { contents.withLock { $0.counts } }
    var payloadRecords: Int { contents.withLock { $0.assets.keys.filter { $0 != "manifest" }.count } }
    func resetCounts() { contents.withLock { $0.counts = Counts() } }
    func failSaves(after count: Int) { contents.withLock { $0.saveAllowance = count } }
    func dropReads(after count: Int) { contents.withLock { $0.readAllowance = count } }

    var calls: CloudKitDatabaseCalls {
        CloudKitDatabaseCalls(
            record: { [self] id, _ in
                let url: URL? = try contents.withLock { contents in
                    guard contents.readAllowance > 0 else { throw CKError(.networkFailure) }
                    guard let url = contents.assets[id.recordName] else { return nil }
                    if id.recordName == "manifest" { contents.counts.manifestReads += 1 } else {
                        contents.readAllowance -= 1
                        contents.counts.payloadReads += 1
                    }
                    contents.counts.bytesRead += size(url)
                    return url
                }
                guard let url else { throw CKError(.unknownItem) }
                let record = id.recordName == "manifest"
                    ? ClipboardCloudRecordCodec.manifestRecord(id: id) : ClipboardCloudRecordCodec.payloadRecord(id: id)
                ClipboardCloudRecordCodec.setPayload(url, on: record)
                return record
            },
            recordMetadata: { [self] ids, _ in
                contents.withLock { contents in
                    contents.counts.metadataRequests += 1; contents.counts.metadataRecords += ids.count
                    var found: [CKRecord.ID: Result<CKRecord, any Error>] = [:]
                    for id in ids {
                        found[id] = contents.assets[id.recordName] == nil ? .failure(CKError(.unknownItem))
                            : .success(ClipboardCloudRecordCodec.payloadRecord(id: id))
                    }
                    return found
                }
            },
            modifyRecords: { [self] saving, deleting, _, _, _ in
                var results: CloudKitDatabaseCalls.RecordResults = ([:], [:])
                for record in saving {
                    guard let source = (record["payload"] as? CKAsset)?.fileURL else { throw CKError(.assetFileNotFound) }
                    let copy = directory.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.copyItem(at: source, to: copy)
                    let name = record.recordID.recordName
                    try contents.withLock { contents in
                        contents.counts.tries += 1
                        guard contents.saveAllowance > 0 else { throw CKError(.quotaExceeded) }
                        contents.saveAllowance -= 1
                        contents.assets[name] = copy
                        if name == "manifest" { contents.counts.manifestWrites += 1 } else { contents.counts.payloadWrites += 1 }
                        contents.counts.bytesWritten += size(copy)
                    }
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
    private func size(_ url: URL) -> Int { (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
}

private final class BenchClock: Sendable {
    private let origin = ContinuousClock.now
    private let elapsed = Mutex<Duration>(.zero)
    var now: ContinuousClock.Instant { origin.advanced(by: elapsed.withLock { $0 }) }
    func advance(_ duration: Duration) { elapsed.withLock { $0 += duration } }
}

@MainActor private struct BenchDevice {
    let root: URL
    let store: ClipboardHistoryStore
    let sync: ClipboardCloudSyncService
    let clock: BenchClock
    init(_ database: CountingDatabase, root: URL? = nil, clock: BenchClock = BenchClock()) throws {
        let root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("w9-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.root = root
        self.clock = clock
        store = ClipboardHistoryStore(url: root.appendingPathComponent("clipboard.json"),
                                      fileStore: ClipboardFileStore(rootURL: root.appendingPathComponent("ClipboardFiles")))
        let retry = CloudKitOperationRetry(now: { clock.now }, sleep: { clock.advance($0) },
                                           diagnostics: AppDiagnosticRecorder(record: { _ in }))
        let makeTransport: @Sendable (String) -> any ClipboardCloudTransport = { scope in
            CloudKitClipboardTransport(generation: scope, bound: .standard, calls: database.calls)
        }
        #if W9_FIX
        sync = ClipboardCloudSyncService(store: store, syncRootURL: root, makeTransport: makeTransport, retry: retry, now: { clock.now })
        #else
        sync = ClipboardCloudSyncService(store: store, syncRootURL: root, makeTransport: makeTransport, retry: retry)
        #endif
    }
    func pass() async throws { _ = try await sync.synchronizeChanges(generation: "bench", isEnabled: { true }) }
    /// The same device after the app relaunches: the disk survives, memory does not.
    func relaunched(_ database: CountingDatabase) throws -> BenchDevice { try BenchDevice(database, root: root) }
    func pinFiles(_ count: Int, bytes: Int) async throws {
        let sources = try (0..<count).map { index in
            let url = root.appendingPathComponent("source-\(index).bin")
            try Data(repeating: UInt8(index + 1), count: bytes).write(to: url)
            return url
        }
        let clip = ClipboardEntry(items: sources.map {
            .init(representations: [.init(type: "public.file-url", data: Data($0.absoluteString.utf8))])
        })
        try await store.insert(clip)
        try await store.setPinned(true, id: clip.id)
    }
}

private func makeDatabase() throws -> CountingDatabase {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("w9-cloud-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return CountingDatabase(directory: directory)
}

private func clip(_ index: Int, imageBytes: Int = 0) -> ClipboardEntry {
    let date = Date(timeIntervalSinceReferenceDate: 800_000_000 - Double(index) * 1.37)
    let text = ClipboardRepresentation(type: "public.utf8-plain-text", data: Data("entry \(index) of the bench history".utf8))
    let image = ClipboardRepresentation(type: "public.png", data: Data("\(index)".utf8) + Data(repeating: UInt8(index % 251), count: imageBytes))
    return ClipboardEntry(capturedAt: date, sourceApplication: "Bench", items: [.init(representations: imageBytes > 0 ? [image] : [text])])
}

private func result(_ text: String) { print("RESULT \(text)") }

@Suite(.serialized) @MainActor struct W9Bench {
    /// Lead 3: two devices, one cloud, 20 passes each after both have the clip.
    @Test func lead3() async throws {
        for files in [1, 2, 3, 4] {
            var looping = 0, uploads = 0, manifests = 0, bytes = 0
            let trials = 10
            for _ in 0..<trials {
                let database = try makeDatabase()
                let a = try BenchDevice(database), b = try BenchDevice(database)
                try await a.pinFiles(files, bytes: 100_000)
                try await a.pass(); try await b.pass()
                database.resetCounts()
                var lastFive = 0
                for pass in 0..<20 {
                    if pass == 15 { lastFive = database.counts.payloadWrites }
                    try await a.pass(); try await b.pass()
                }
                let counts = database.counts
                if counts.payloadWrites > lastFive { looping += 1 }
                uploads += counts.payloadWrites; manifests += counts.manifestWrites; bytes += counts.bytesWritten
            }
            result("lead3 files=\(files) trials=\(trials) stillUploadingAfter15Passes=\(looping) payloadUploads=\(uploads) manifestUploads=\(manifests) bytesUploaded=\(bytes)")
        }
    }

    /// Lead 2: a new service over a store that already holds everything in iCloud.
    @Test func lead2() async throws {
        let sizes: [(String, [ClipboardEntry])] = [
            ("10", (0..<10).map { clip($0) }),
            ("100", (0..<60).map { clip($0) } + (60..<100).map { clip($0, imageBytes: 376 * 1_024) }),
            ("max", (0..<8).map { clip($0, imageBytes: 12 * 1_024 * 1_024 - 64) }),
        ]
        for (name, entries) in sizes {
            let database = try makeDatabase()
            let a = try BenchDevice(database), b = try BenchDevice(database)
            try await a.store.save(ClipboardHistoryState(entries: entries))
            for _ in 0..<2 { try await a.pass(); try await b.pass() }
            #expect(try await b.store.load().entries.count == entries.count)
            for (role, device) in [("sender", a), ("receiver", b)] {
                database.resetCounts()
                let fresh = try device.relaunched(database)
                try await fresh.pass()
                let counts = database.counts
                result("lead2 history=\(name) device=\(role) entries=\(entries.count) requests=\(counts.payloadReads + counts.manifestReads) payloadRequests=\(counts.payloadReads) bytesDownloaded=\(counts.bytesRead) uploads=\(counts.tries)")
            }
            // One new clip arrives while the app is closed.
            try await a.store.insert(clip(9_999)); try await a.pass()
            database.resetCounts()
            try await b.relaunched(database).pass()
            result("lead2 history=\(name) device=receiver oneNewClip payloadRequests=\(database.counts.payloadReads) bytesDownloaded=\(database.counts.bytesRead)")
            // A first download that loses the connection halfway, then the app relaunches.
            let c = try BenchDevice(database)
            database.resetCounts(); database.dropReads(after: entries.count / 2)
            do { try await c.pass(); result("lead2 history=\(name) UNEXPECTED success while offline") } catch {}
            database.dropReads(after: .max)
            try await c.relaunched(database).pass()
            result("lead2 history=\(name) device=new firstDownloadCutHalfwayThenRelaunch payloadRequests=\(database.counts.payloadReads)")
            for url in [a.root, b.root, c.root, database.directory] { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Lead 5: the app's 15 s timer for an hour while iCloud storage is full.
    @Test func lead5() async throws {
        for (name, clips, allowance) in [("oneClip", 1, 0), ("tenClipsRoomForFive", 10, 0), ("tenClipsRoomForFivePerTry", 10, 5)] {
            let database = try makeDatabase()
            let device = try BenchDevice(database)
            for index in 0..<clips { try await device.store.insert(clip(index, imageBytes: 100_000)) }
            var failures = 0
            for _ in 0..<240 {
                // Per-try room models small clips fitting where a large one doesn't.
                database.failSaves(after: allowance)
                do { try await device.pass() } catch { failures += 1 }
                device.clock.advance(.seconds(15))
            }
            let counts = database.counts
            result("lead5 \(name) passes=240 failedPasses=\(failures) uploadTries=\(counts.tries) payloadsStored=\(counts.payloadWrites) orphanedRecords=\(database.payloadRecords) bytesStored=\(counts.bytesWritten) metadataRequests=\(counts.metadataRequests) metadataRecords=\(counts.metadataRecords) payloadDownloads=\(counts.payloadReads)")
        }
    }
}
