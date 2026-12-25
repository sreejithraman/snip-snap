import CloudKit
import Foundation
import Synchronization
import Testing
import SnipSnapCore
import SnipSnapPersistence
@testable import SnipSnapCloud

/// Clipboard records in files, behind the calls the real transport makes. It counts what moves.
private final class ClipboardRecordDatabase: Sendable {
    private struct State {
        var assets: [String: URL] = [:]
        var payloadReads: [String] = []
        /// Payload reads that succeed before the connection drops.
        var readsBeforeDrop = Int.max
        var holdsNextPayloadRead = false
        var heldRead: CheckedContinuation<Void, Never>?
        var saveRefusal: CKError.Code?
        var saveTries = 0
        /// Saves that succeed before `saveRefusal` applies.
        var savesBeforeRefusal = 0
        var payloadsStored = 0
        var losesNextResponse = false
    }
    private let state = Mutex(State())
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ClipboardRecords-\(UUID().uuidString)", isDirectory: true)

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func removeFiles() { try? FileManager.default.removeItem(at: directory) }

    /// The payload records read since the last call.
    func takePayloadReads() -> [String] {
        state.withLock { state in
            defer { state.payloadReads = [] }
            return state.payloadReads
        }
    }
    func dropConnection(afterPayloadReads count: Int) { state.withLock { $0.readsBeforeDrop = count } }
    func restoreConnection() { state.withLock { $0.readsBeforeDrop = .max } }
    var saveTries: Int { state.withLock { $0.saveTries } }
    func refuseSaves(_ code: CKError.Code, after count: Int = 0) {
        state.withLock { $0.saveRefusal = code; $0.savesBeforeRefusal = count }
    }
    /// Stores the next record, but reports a dropped connection.
    func loseNextSaveResponse() { state.withLock { $0.losesNextResponse = true } }
    var payloadsStored: Int { state.withLock { $0.payloadsStored } }
    var payloadRecordCount: Int { state.withLock { $0.assets.keys.filter { $0 != "manifest" }.count } }
    /// Empties iCloud between two passes, as if another device made the zone again.
    func removeAllRecords() { state.withLock { $0.assets = [:] } }
    func acceptSaves() { state.withLock { $0.saveRefusal = nil } }
    func holdNextPayloadRead() { state.withLock { $0.holdsNextPayloadRead = true } }
    func payloadReadHeld(within timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while state.withLock({ $0.heldRead == nil }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return state.withLock { state in
            state.holdsNextPayloadRead = false
            return state.heldRead != nil
        }
    }
    func releasePayloadRead() {
        state.withLock { state in
            defer { state.heldRead = nil }
            return state.heldRead
        }?.resume()
    }
    /// Damages every payload, as a bad transfer would, and returns what restores them.
    func corruptPayloads() throws -> () throws -> Void {
        let payloads = state.withLock { $0.assets.filter { $0.key != "manifest" }.map(\.value) }
        let originals = try payloads.map { ($0, try Data(contentsOf: $0)) }
        for (url, data) in originals { try (data + Data(" ".utf8)).write(to: url) }
        return { for (url, data) in originals { try data.write(to: url) } }
    }

    var calls: CloudKitDatabaseCalls {
        CloudKitDatabaseCalls(
            record: { [self] id, _ in try await read(id) },
            modifyRecords: { [self] saving, deleting, _, _, _ in try write(saving, deleting: deleting) },
            modifyRecordZones: { _, _, _ in ([:], [:]) },
            saveZone: { zone, _ in zone }
        )
    }

    private func read(_ id: CKRecord.ID) async throws -> CKRecord {
        let isManifest = id.recordName == "manifest"
        if !isManifest {
            let holds = state.withLock { state in
                defer { state.holdsNextPayloadRead = false }
                return state.holdsNextPayloadRead
            }
            if holds { await withCheckedContinuation { read in state.withLock { $0.heldRead = read } } }
        }
        let asset = try state.withLock { state in
            guard state.readsBeforeDrop > 0 else { throw CKError(.networkFailure) }
            if !isManifest {
                state.readsBeforeDrop -= 1
                state.payloadReads.append(id.recordName)
            }
            return state.assets[id.recordName]
        }
        guard let asset else { throw CKError(.unknownItem) }
        let record = isManifest
            ? ClipboardCloudRecordCodec.manifestRecord(id: id) : ClipboardCloudRecordCodec.payloadRecord(id: id)
        ClipboardCloudRecordCodec.setPayload(asset, on: record)
        return record
    }

    private func write(_ saving: [CKRecord], deleting: [CKRecord.ID]) throws -> CloudKitDatabaseCalls.RecordResults {
        let refusal = state.withLock { state in
            state.saveTries += 1
            if state.saveRefusal != nil, state.savesBeforeRefusal > 0 {
                state.savesBeforeRefusal -= 1
                return CKError.Code?.none
            }
            return state.saveRefusal
        }
        if let refusal { throw CKError(refusal) }
        var results: CloudKitDatabaseCalls.RecordResults = ([:], [:])
        for record in saving {
            let source = try #require((record["payload"] as? CKAsset)?.fileURL)
            let asset = directory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: source, to: asset)
            state.withLock { state in
                state.assets[record.recordID.recordName] = asset
                if record.recordID.recordName != "manifest" { state.payloadsStored += 1 }
            }
            results.saveResults[record.recordID] = .success(record)
        }
        for id in deleting {
            state.withLock { $0.assets[id.recordName] = nil }
            results.deleteResults[id] = .success(())
        }
        let losesResponse = state.withLock { state in
            defer { state.losesNextResponse = false }
            return state.losesNextResponse
        }
        if losesResponse { throw CKError(.serverResponseLost) }
        return results
    }
}

/// One device: its disk, and a service and transport that live until it relaunches.
@MainActor private struct ClipboardTransferDevice {
    let database: ClipboardRecordDatabase
    let root: URL
    let store: ClipboardHistoryStore
    let sync: ClipboardCloudSyncService
    let clock = RetryClock()

    init(_ database: ClipboardRecordDatabase) {
        self.init(database, root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }
    private init(_ database: ClipboardRecordDatabase, root: URL) {
        self.database = database
        self.root = root
        store = ClipboardHistoryStore(url: root.appendingPathComponent("clipboard.json"))
        let clock = self.clock
        sync = ClipboardCloudSyncService(
            store: store, syncRootURL: root,
            makeTransport: { CloudKitClipboardTransport(generation: $0, bound: .standard, calls: database.calls) },
            retry: CloudKitOperationRetry(now: { clock.now }, sleep: { clock.advance($0) },
                                          diagnostics: AppDiagnosticRecorder(record: { _ in })),
            now: { clock.now }
        )
    }
    /// The app after a relaunch: what's on disk survives and what's in memory doesn't.
    func relaunched() -> ClipboardTransferDevice { ClipboardTransferDevice(database, root: root) }
    func removeFiles() { try? FileManager.default.removeItem(at: root) }

    @discardableResult func run() async throws -> ClipboardHistoryState {
        try await sync.synchronize(generation: "transfer-test", isEnabled: { true })
    }
    func insert(_ texts: [String]) async throws {
        for text in texts {
            try await store.insert(ClipboardEntry(items: [
                .init(representations: [.init(type: "public.utf8-plain-text", data: Data(text.utf8))])
            ]))
        }
    }
    func pinFiles(_ texts: [String]) async throws {
        let folder = root.appendingPathComponent("source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let clip = ClipboardEntry(items: try texts.enumerated().map { index, text in
            let source = folder.appendingPathComponent("\(index).txt")
            try Data(text.utf8).write(to: source)
            return ClipboardPayloadItem(representations: [
                ClipboardRepresentation(type: "public.file-url", data: Data(source.absoluteString.utf8))
            ])
        })
        try await store.insert(clip)
        try await store.setPinned(true, id: clip.id)
    }
    func texts() async throws -> Set<String> { Set(try await store.load().entries.map(\.plainText)) }
}

@Suite @MainActor struct ClipboardCloudTransferTests {
    private let texts = (0..<20).map { "clip \($0)" }

    @Test func aRelaunchDownloadsNothingItAlreadyHas() async throws {
        let database = try ClipboardRecordDatabase()
        let sender = ClipboardTransferDevice(database), receiver = ClipboardTransferDevice(database)
        defer { database.removeFiles(); sender.removeFiles(); receiver.removeFiles() }
        try await sender.insert(texts)
        try await sender.pinFiles(["one", "two", "three"])
        try await sender.run(); try await receiver.run()
        #expect(database.takePayloadReads().count == 21, "A new device downloads everything")

        for device in [sender, receiver] {
            let history = try await device.store.load()
            #expect(try await device.relaunched().run().entries.map(\.id) == history.entries.map(\.id))
            #expect(database.takePayloadReads().isEmpty)
        }
    }

    @Test func aRelaunchDownloadsWhatChangedWhileTheAppWasClosed() async throws {
        let database = try ClipboardRecordDatabase()
        let sender = ClipboardTransferDevice(database), receiver = ClipboardTransferDevice(database)
        defer { database.removeFiles(); sender.removeFiles(); receiver.removeFiles() }
        try await sender.insert(texts)
        try await sender.run(); try await receiver.run()
        _ = database.takePayloadReads()

        let edited = try #require(try await sender.store.load().entries.first)
        try await sender.store.setPinned(true, id: edited.id)
        try await sender.insert(["new clip"])
        try await sender.run()

        let history = try await receiver.relaunched().run()
        #expect(database.takePayloadReads().count == 2)
        #expect(history.entries.first { $0.id == edited.id }?.isPinned == true)
        #expect(history.entries.contains { $0.plainText == "new clip" })
    }

    @Test func aRelaunchDownloadsAnEntryWhoseFileIsMissing() async throws {
        let database = try ClipboardRecordDatabase()
        let sender = ClipboardTransferDevice(database), receiver = ClipboardTransferDevice(database)
        defer { database.removeFiles(); sender.removeFiles(); receiver.removeFiles() }
        try await sender.insert(texts)
        try await sender.pinFiles(["kept", "lost"])
        try await sender.run()
        let received = try await receiver.run()
        _ = database.takePayloadReads()
        let file = try #require(received.entries.flatMap(\.ownedFiles).last)
        let copy = try receiver.store.files.url(for: file)
        try FileManager.default.removeItem(at: copy)

        try await receiver.relaunched().run()
        #expect(database.takePayloadReads().count == 1)
        #expect(try String(contentsOf: copy, encoding: .utf8) == "lost")
    }

    /// The unpin has to go out with the good file from iCloud, not the damaged one it was found with.
    @Test(arguments: ["shared", "SHARED BYTES"])
    func aFileDamagedWhileTheAppWasClosedNeverReplacesTheOneInICloud(damage: String) async throws {
        let database = try ClipboardRecordDatabase()
        let sender = ClipboardTransferDevice(database), receiver = ClipboardTransferDevice(database)
        let fresh = ClipboardTransferDevice(database)
        defer { database.removeFiles(); sender.removeFiles(); receiver.removeFiles(); fresh.removeFiles() }
        try await sender.pinFiles(["shared bytes"])
        try await sender.run()
        let entry = try #require(try await receiver.run().entries.first)
        try await receiver.store.setPinned(false, id: entry.id)
        let copy = try receiver.store.files.url(for: try #require(entry.ownedFiles.first))
        try Data(damage.utf8).write(to: copy)

        let relaunched = receiver.relaunched()
        try await relaunched.run(); try await relaunched.run()
        try await sender.run()
        for device in [relaunched, sender, fresh] {
            let received = try #require(try await device.run().entries.first)
            let file = try device.store.files.url(for: try #require(received.ownedFiles.first))
            #expect(try String(contentsOf: file, encoding: .utf8) == "shared bytes")
            #expect(!received.isPinned)
        }
    }

    @Test func aDamagedDownloadIsRefusedAndFetchedAgain() async throws {
        let database = try ClipboardRecordDatabase()
        let sender = ClipboardTransferDevice(database), receiver = ClipboardTransferDevice(database)
        defer { database.removeFiles(); sender.removeFiles(); receiver.removeFiles() }
        try await sender.insert(texts)
        try await sender.run()
        let restore = try database.corruptPayloads()
        await #expect(throws: ClipboardCloudError.invalidPayload) { try await receiver.run() }
        #expect(try await receiver.texts().isEmpty)
        try restore()
        try await receiver.run()
        #expect(try await receiver.texts() == Set(texts))
    }

    @Test func aDroppedConnectionKeepsWhatArrivedAndARelaunchKeepsWhatWasSaved() async throws {
        let database = try ClipboardRecordDatabase()
        let sender = ClipboardTransferDevice(database), receiver = ClipboardTransferDevice(database)
        defer { database.removeFiles(); sender.removeFiles(); receiver.removeFiles() }
        try await sender.insert(texts)
        try await sender.run(); try await receiver.run()
        let more = (0..<6).map { "later clip \($0)" }
        try await sender.insert(more)
        try await sender.run()
        _ = database.takePayloadReads()

        let interrupted = receiver.relaunched()
        database.dropConnection(afterPayloadReads: 2)
        await #expect(throws: CKError.self) { try await interrupted.run() }
        #expect(database.takePayloadReads().count == 2)
        database.dropConnection(afterPayloadReads: 1)
        await #expect(throws: CKError.self) { try await interrupted.run() }
        #expect(database.takePayloadReads().count == 1)
        #expect(try await receiver.texts() == Set(texts), "Nothing is saved until every payload is here")

        database.restoreConnection()
        try await interrupted.relaunched().run()
        #expect(database.takePayloadReads().count == 6, "Only the clips that never reached the disk")
        #expect(try await receiver.texts() == Set(texts + more))
    }

    @Test func stoppingDuringASlowDownloadSavesNothingAndTheNextRunFinishes() async throws {
        let database = try ClipboardRecordDatabase()
        let sender = ClipboardTransferDevice(database), receiver = ClipboardTransferDevice(database)
        defer { database.removeFiles(); sender.removeFiles(); receiver.removeFiles() }
        try await sender.insert(texts)
        try await sender.run()
        database.holdNextPayloadRead()
        let run = Task { try await receiver.run() }
        let held = await database.payloadReadHeld()
        receiver.sync.stop()
        database.releasePayloadRead()
        await #expect(throws: CancellationError.self) { try await run.value }
        try #require(held, "The download never started")
        #expect(try await receiver.texts().isEmpty)
        try await receiver.run()
        #expect(try await receiver.texts() == Set(texts))
    }

    @Test func aRefusedUploadIsTriedLessAndLessAndRecoversByItself() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles() }
        try await device.insert(["too much for iCloud"])
        database.refuseSaves(.quotaExceeded)
        for _ in 0..<240 {
            await #expect(throws: CKError.self) { try await device.run() }
            device.clock.advance(.seconds(15))
        }
        #expect(database.saveTries == 15, "An hour of 15 s passes")

        database.acceptSaves()
        var wait = 0
        while (try? await device.run()) == nil, wait < 100 { device.clock.advance(.seconds(15)); wait += 1 }
        #expect(wait <= 20, "At most five minutes")

        // The next refusal starts over.
        try await device.insert(["another"])
        database.refuseSaves(.quotaExceeded)
        await #expect(throws: CKError.self) { try await device.run() }
        let tries = database.saveTries
        device.clock.advance(.seconds(30))
        await #expect(throws: CKError.self) { try await device.run() }
        #expect(database.saveTries == tries + 1)
    }

    @Test func anythingNewToUploadSkipsTheDelay() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles() }
        database.refuseSaves(.quotaExceeded)
        func expectTries(_ count: Int) async {
            for _ in 0..<2 { await #expect(throws: CKError.self) { try await device.run() } }
            #expect(database.saveTries == count)
        }
        try await device.insert(["first"])
        await expectTries(1)
        try await device.insert(["copied during the delay"])
        await expectTries(2)
        let first = try #require(try await device.store.load().entries.last)
        try await device.store.delete(id: first.id)
        await expectTries(3)
        device.sync.endUploadDelay()
        await expectTries(4)
        device.sync.stop()
        await expectTries(5)
    }

    @Test func aRefusalIsForgottenOnceNothingIsLeftToUpload() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(["kept", "removed elsewhere"])
        try await device.run(); try await other.run()
        let removed = try #require(try await device.store.load().entries.first)
        try await device.store.setPinned(true, id: removed.id)
        database.refuseSaves(.quotaExceeded)
        for _ in 0..<5 {
            await #expect(throws: CKError.self) { try await device.run() }
            device.clock.advance(.seconds(300))
        }
        database.acceptSaves()
        try await other.store.delete(id: removed.id)
        try await other.run()
        try await device.run()

        try await device.insert(["refused later"])
        database.refuseSaves(.quotaExceeded)
        await #expect(throws: CKError.self) { try await device.run() }
        let tries = database.saveTries
        device.clock.advance(.seconds(30))
        await #expect(throws: CKError.self) { try await device.run() }
        #expect(database.saveTries == tries + 1, "The first refusal waits 30 seconds, not five minutes")
    }

    @Test func aRefusedUploadDoesNotHoldBackDownloads() async throws {
        let database = try ClipboardRecordDatabase()
        let full = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); full.removeFiles(); other.removeFiles() }
        try await full.insert(["refused"])
        database.refuseSaves(.quotaExceeded)
        await #expect(throws: CKError.self) { try await full.run() }
        database.acceptSaves()
        try await other.insert(["from another device"])
        try await other.run()
        database.refuseSaves(.quotaExceeded)
        await #expect(throws: CKError.self) { try await full.run() }
        #expect(try await full.texts() == ["refused", "from another device"])
    }

    @Test func anUploadThatPartlyFailedResumesWithWhatItStored() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(texts)
        database.refuseSaves(.quotaExceeded, after: 5)
        for _ in 0..<3 {
            await #expect(throws: CKError.self) { try await device.run() }
            device.sync.endUploadDelay()
        }
        #expect(database.payloadsStored == 5)
        database.acceptSaves()
        try await device.run()
        #expect(database.payloadsStored == texts.count)
        #expect(database.payloadRecordCount == texts.count)
        try await other.run()
        #expect(try await other.texts() == Set(texts))
    }

    @Test func aPayloadStoredForAnEntryDeletedSinceIsRemoved() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles() }
        try await device.insert(texts)
        database.refuseSaves(.quotaExceeded, after: texts.count)
        await #expect(throws: CKError.self) { try await device.run() }
        #expect(database.payloadRecordCount == texts.count, "Only the manifest was refused")
        let deleted = try #require(try await device.store.load().entries.first)
        try await device.store.delete(id: deleted.id)
        database.acceptSaves()
        try await device.run()
        #expect(database.payloadsStored == texts.count)
        #expect(database.payloadRecordCount == texts.count - 1)
    }

    @Test func aPayloadWhoseResponseWasLostIsNotStoredTwice() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles() }
        try await device.insert(texts)
        database.loseNextSaveResponse()
        try await device.run()
        #expect(database.payloadRecordCount == texts.count)
    }

    /// A manifest that listed the vanished payloads would stop sync on every device.
    @Test func storedPayloadsThatVanishedAreStoredAgain() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(texts)
        database.refuseSaves(.quotaExceeded, after: 5)
        await #expect(throws: CKError.self) { try await device.run() }
        database.removeAllRecords()
        database.acceptSaves()
        device.sync.endUploadDelay()
        try await device.run()
        try await other.run()
        #expect(try await other.texts() == Set(texts))
    }

    @Test func aDroppedUploadKeepsItsOwnShortRetries() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles() }
        try await device.insert(["offline"])
        database.refuseSaves(.networkFailure)
        for run in 1...2 {
            await #expect(throws: CKError.self) { try await device.run() }
            #expect(database.saveTries == run * 3)
        }
        database.acceptSaves()
        try await device.run()
    }
}
