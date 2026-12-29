import CloudKit
import Foundation
import Synchronization
import Testing
import SnipSnapCore
import SnipSnapPersistence
@testable import SnipSnapCloud

/// A step of a sync pass that another device can act after.
enum ClipboardSyncStep: Sendable { case manifestRead, check, store }

/// Clipboard records in files, behind the calls the real transport makes. It counts what moves.
/// Like CloudKit, it replaces the manifest only over the revision that was read, and applies a write
/// in full or not at all.
private final class ClipboardRecordDatabase: Sendable {
    enum Write { case payload, manifest }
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
        var losesNextResponseTo: Write?
        var zoneExists = false
        /// Nil while there is no manifest.
        var manifestRevision: Int?
        var revisions = 0
        var deletesZoneAfterManifestRead = false
        var remakesZoneAfter: ClipboardSyncStep?
        var emptiesZoneAfterNextStore = false
        var emptiesZoneAfterNextCheck = false
        var dropsNextCheck = false

        /// Versions start over in a zone made again, so one from the old zone can match a new record.
        /// The live CloudKit check saw CloudKit accept such a version.
        mutating func dropRecords() { assets = [:]; manifestRevision = nil; revisions = 0 }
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
    /// Applies the next write of that kind, but reports a dropped connection.
    func loseNextResponse(to write: Write) { state.withLock { $0.losesNextResponseTo = write } }
    var payloadsStored: Int { state.withLock { $0.payloadsStored } }
    var payloadNames: Set<String> { state.withLock { Set($0.assets.keys).subtracting(["manifest"]) } }
    var payloadRecordCount: Int { payloadNames.count }
    /// Empties iCloud between two passes, as if another device made the zone again.
    func removeAllRecords() { state.withLock { $0.dropRecords() } }
    /// Deletes the zone between the next fetch and the save after it.
    func deleteZoneAfterNextManifestRead() { state.withLock { $0.deletesZoneAfterManifestRead = true } }
    /// After the next step of that kind, another device makes the zone again and publishes there.
    func remakeZone(after step: ClipboardSyncStep) { state.withLock { $0.remakesZoneAfter = step } }
    private func remakeZoneIfNeeded(after step: ClipboardSyncStep) throws {
        guard state.withLock({ state in
            guard state.remakesZoneAfter == step else { return false }
            state.remakesZoneAfter = nil
            return true
        }) else { return }
        let theirs = directory.appendingPathComponent(UUID().uuidString)
        try Data(#"{"entries":[],"tombstones":[]}"#.utf8).write(to: theirs)
        state.withLock { state in
            state.dropRecords()
            state.assets = ["manifest": theirs]
            state.revisions += 1
            state.manifestRevision = state.revisions
        }
    }
    /// Once the next payload is stored, another device makes the zone again and publishes nothing.
    func emptyZoneAfterNextStore() { state.withLock { $0.emptiesZoneAfterNextStore = true } }
    /// The same, once the next check of stored payloads is answered.
    func emptyZoneAfterNextCheck() { state.withLock { $0.emptiesZoneAfterNextCheck = true } }
    /// The next check of stored payloads loses its connection at one that is there.
    func dropConnectionDuringNextCheck() { state.withLock { $0.dropsNextCheck = true } }
    /// Whether another device still has to make the zone again.
    var isZoneRemakePending: Bool { state.withLock { $0.remakesZoneAfter != nil } }
    func removeLargestPayload() throws {
        let sizes = try state.withLock { $0.assets.filter { $0.key != "manifest" } }
            .mapValues { try Data(contentsOf: $0).count }
        let largest = try #require(sizes.max { $0.value < $1.value })
        state.withLock { $0.assets[largest.key] = nil }
    }
    /// Checks that every payload the manifest lists is whole, and how many others are left over.
    /// Returns the names it lists.
    @discardableResult func expectOnlyWhatTheManifestLists(
        leftovers: Int = 0, sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> Set<String> {
        struct Manifest: Decodable { let entries: [UUID: ClipboardCloudPayloadReference] }
        let assets = state.withLock { $0.assets }
        let manifest = try JSONDecoder().decode(
            Manifest.self, from: Data(contentsOf: try #require(assets["manifest"], sourceLocation: sourceLocation)))
        let listed = Set(manifest.entries.values.map(\.recordName))
        #expect(Set(assets.keys).subtracting(listed).count == leftovers + 1, sourceLocation: sourceLocation)
        for reference in manifest.entries.values {
            let asset = try #require(assets[reference.recordName], sourceLocation: sourceLocation)
            #expect(ClipboardCloudPayloadReference(data: try Data(contentsOf: asset)).digest == reference.digest,
                    sourceLocation: sourceLocation)
        }
        return listed
    }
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
            recordMetadata: { [self] ids, _ in
                guard ids.count <= 400 else { throw CKError(.limitExceeded) }
                let (zoneExists, assets) = state.withLock { state in
                    let found = (state.zoneExists, state.assets)
                    if state.emptiesZoneAfterNextCheck {
                        state.emptiesZoneAfterNextCheck = false
                        state.dropRecords()
                    }
                    return found
                }
                try remakeZoneIfNeeded(after: .check)
                guard zoneExists else { throw CKError(.zoneNotFound) }
                var results: [CKRecord.ID: Result<CKRecord, any Error>] = [:]
                for id in ids {
                    results[id] = assets[id.recordName] == nil ? .failure(CKError(.unknownItem))
                        : .success(ClipboardCloudRecordCodec.payloadRecord(id: id))
                }
                let drops = state.withLock { state in
                    defer { state.dropsNextCheck = false }
                    return state.dropsNextCheck
                }
                if drops, let stored = ids.first(where: { assets[$0.recordName] != nil }) {
                    results[stored] = .failure(CKError(.networkFailure))
                }
                return results
            },
            modifyRecords: { [self] saving, deleting, policy, atomically, _ in
                try write(saving, deleting: deleting, policy: policy, atomically: atomically)
            },
            modifyRecordZones: { _, _, _ in ([:], [:]) },
            saveZone: { [self] zone, _ in state.withLock { $0.zoneExists = true }; return zone }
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
        let (asset, revision) = try state.withLock { state in
            guard state.readsBeforeDrop > 0 else { throw CKError(.networkFailure) }
            guard state.zoneExists else { throw CKError(.zoneNotFound) }
            if !isManifest {
                state.readsBeforeDrop -= 1
                state.payloadReads.append(id.recordName)
            }
            let found = (state.assets[id.recordName], state.manifestRevision)
            if isManifest, state.deletesZoneAfterManifestRead {
                state.deletesZoneAfterManifestRead = false
                state.zoneExists = false; state.dropRecords()
            }
            return found
        }
        if isManifest { try remakeZoneIfNeeded(after: .manifestRead) }
        guard let asset else { throw CKError(.unknownItem) }
        let record = isManifest
            ? ClipboardCloudRecordCodec.manifestRecord(id: id) : ClipboardCloudRecordCodec.payloadRecord(id: id)
        ClipboardCloudRecordCodec.setPayload(asset, on: record)
        if isManifest { record["revision"] = revision }
        return record
    }

    private func write(
        _ saving: [CKRecord], deleting: [CKRecord.ID],
        policy: CKModifyRecordsOperation.RecordSavePolicy, atomically: Bool
    ) throws -> CloudKitDatabaseCalls.RecordResults {
        let refusal = state.withLock { state in
            state.saveTries += 1
            if state.saveRefusal != nil, state.savesBeforeRefusal > 0 {
                state.savesBeforeRefusal -= 1
                return CKError.Code?.none
            }
            return state.saveRefusal
        }
        if let refusal { throw CKError(refusal) }
        guard saving.count + deleting.count <= 400 else { throw CKError(.limitExceeded) }
        // A record saved over its version with no new payload keeps the one it has.
        let kept = Set(saving.filter { policy == .ifServerRecordUnchanged && $0["payload"] == nil }.map(\.recordID.recordName))
        let changing = saving.filter { !kept.contains($0.recordID.recordName) }
        let assets = try changing.map { record in
            let asset = directory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: try #require((record["payload"] as? CKAsset)?.fileURL), to: asset)
            return asset
        }
        let manifest = saving.first { $0.recordID.recordName == "manifest" }
        let kind = manifest == nil ? Write.payload : .manifest
        let results: CloudKitDatabaseCalls.RecordResults = state.withLock { state in
            var results: CloudKitDatabaseCalls.RecordResults = ([:], [:])
            var rejection: CKError.Code?
            if !state.zoneExists {
                rejection = .zoneNotFound
            } else if let manifest, policy == .ifServerRecordUnchanged,
                      manifest["revision"] as? Int != state.manifestRevision {
                rejection = .serverRecordChanged
            } else if atomically {
                for id in deleting where state.assets[id.recordName] == nil {
                    results.deleteResults[id] = .failure(CKError(.unknownItem))
                    rejection = .batchRequestFailed
                }
            }
            let gone = kept.filter { state.assets[$0] == nil }
            for record in saving where kept.contains(record.recordID.recordName) {
                results.saveResults[record.recordID] = if gone.contains(record.recordID.recordName) {
                    .failure(CKError(.unknownItem))
                } else if rejection != nil { .failure(CKError(.batchRequestFailed)) } else { .success(record) }
            }
            if rejection == nil, atomically, !gone.isEmpty { rejection = .batchRequestFailed }
            for (record, asset) in zip(changing, assets) {
                if let rejection {
                    results.saveResults[record.recordID] = .failure(CKError(rejection))
                    continue
                }
                state.assets[record.recordID.recordName] = asset
                if record.recordID.recordName != "manifest" { state.payloadsStored += 1 } else {
                    state.revisions += 1
                    state.manifestRevision = state.revisions
                }
                results.saveResults[record.recordID] = .success(record)
            }
            // A refused save takes its deletes with it only when the request is atomic.
            for id in deleting where rejection == nil || !atomically {
                state.assets[id.recordName] = nil
                results.deleteResults[id] = .success(())
            }
            return results
        }
        if manifest == nil { try remakeZoneIfNeeded(after: .store) }
        if manifest == nil {
            state.withLock { state in
                guard state.emptiesZoneAfterNextStore else { return }
                state.emptiesZoneAfterNextStore = false
                state.dropRecords()
            }
        }
        let losesResponse = state.withLock { [kind] state in
            guard state.losesNextResponseTo == kind else { return false }
            state.losesNextResponseTo = nil
            return true
        }
        if losesResponse { throw CKError(.serverResponseLost) }
        return results
    }
}

/// Runs once, while a device waits to retry a request.
private final class RetryWaitHook: Sendable {
    private let action = Mutex<(@Sendable () async throws -> Void)?>(nil)
    func set(_ action: @escaping @Sendable () async throws -> Void) { self.action.withLock { $0 = action } }
    func run() async throws {
        let next = action.withLock { action in
            defer { action = nil }
            return action
        }
        try await next?()
    }
}

/// One device: its disk, and a service and transport that live until it relaunches.
@MainActor private struct ClipboardTransferDevice {
    let database: ClipboardRecordDatabase
    let root: URL
    let store: ClipboardHistoryStore
    let sync: ClipboardCloudSyncService
    let clock = RetryClock()
    let retryWait = RetryWaitHook()

    init(_ database: ClipboardRecordDatabase) {
        self.init(database, root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }
    private init(_ database: ClipboardRecordDatabase, root: URL) {
        self.database = database
        self.root = root
        store = ClipboardHistoryStore(url: root.appendingPathComponent("clipboard.json"))
        let clock = self.clock, retryWait = self.retryWait
        sync = ClipboardCloudSyncService(
            store: store, syncRootURL: root,
            makeTransport: { CloudKitClipboardTransport(generation: $0, bound: .standard, calls: database.calls) },
            retry: CloudKitOperationRetry(now: { clock.now }, sleep: { clock.advance($0); try await retryWait.run() },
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
        #expect(database.takePayloadReads().isEmpty, "Checking stored payloads downloads none")
        try database.expectOnlyWhatTheManifestLists()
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
        #expect(database.takePayloadReads().isEmpty, "A payload about to be deleted is not downloaded")
        try database.expectOnlyWhatTheManifestLists()
    }

    @Test func aPayloadWhoseResponseWasLostIsNotStoredTwice() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles() }
        try await device.insert(texts)
        database.loseNextResponse(to: .payload)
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

    @Test func oneStoredPayloadThatVanishedIsStoredAgain() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        let clips = ["small", String(repeating: "large ", count: 100)]
        try await device.insert(clips)
        database.refuseSaves(.quotaExceeded, after: clips.count)
        await #expect(throws: CKError.self) { try await device.run() }
        try database.removeLargestPayload()
        database.acceptSaves()
        device.sync.endUploadDelay()
        try await device.run()
        #expect(database.payloadsStored == clips.count + 1, "Only the missing payload is stored again")
        try database.expectOnlyWhatTheManifestLists()
        try await other.run()
        #expect(try await other.texts() == Set(clips))
    }

    @Test func manyStoredPayloadsStayWithinTheRequestLimit() async throws {
        let database = try ClipboardRecordDatabase()
        defer { database.removeFiles() }
        let transport = CloudKitClipboardTransport(generation: "limit-test", bound: .standard, calls: database.calls)
        let snapshot = ClipboardCloudSnapshot(
            entries: Dictionary(uniqueKeysWithValues: (0..<450).map { (UUID(), Data("payload \($0)".utf8)) }))
        database.refuseSaves(.quotaExceeded, after: snapshot.entries.count)
        await #expect(throws: CKError.self) {
            try await transport.save(snapshot, cancellation: ClipboardCloudCancellation())
        }
        database.acceptSaves()
        try await transport.save(snapshot, cancellation: ClipboardCloudCancellation())
        #expect(database.payloadsStored == snapshot.entries.count)
        try database.expectOnlyWhatTheManifestLists()

        for leftovers in [51, 0] {
            var emptied = try await transport.fetch()
            emptied.entries = [:]
            try await transport.save(emptied, cancellation: ClipboardCloudCancellation())
            try database.expectOnlyWhatTheManifestLists(leftovers: leftovers)
        }
    }

    @Test func deletedClipsLeaveICloudBeforeLeftoversOfFailedUploads() async throws {
        let database = try ClipboardRecordDatabase()
        defer { database.removeFiles() }
        let transport = CloudKitClipboardTransport(generation: "order-test", bound: .standard, calls: database.calls)
        func save(_ range: Range<Int>) async throws {
            var snapshot = try await transport.fetch()
            snapshot.entries = Dictionary(uniqueKeysWithValues: range.map { (UUID(), Data("payload \($0)".utf8)) })
            try await transport.save(snapshot, cancellation: ClipboardCloudCancellation())
        }
        try await save(0..<300)
        let published = try database.expectOnlyWhatTheManifestLists()
        database.refuseSaves(.quotaExceeded, after: 200)
        await #expect(throws: CKError.self) { try await save(300..<500) }
        database.acceptSaves()
        try await save(0..<0)
        #expect(database.payloadNames.isDisjoint(with: published))
        #expect(database.payloadRecordCount == 101)
    }

    @Test func aMissingZoneIsFoundInsideAPartialFailure() {
        let id = CKRecord.ID(recordName: "payload")
        func partial(_ code: CKError.Code) -> CKError {
            CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [id: CKError(code)]])
        }
        #expect(CloudKitClipboardTransport.isMissingZone(partial(.zoneNotFound)))
        #expect(CloudKitClipboardTransport.isMissingZone(partial(.userDeletedZone)))
        #expect(!CloudKitClipboardTransport.isMissingZone(partial(.quotaExceeded)))
    }

    @Test func aManifestRefusedForAnotherRecordIsFoundInsideAPartialFailure() {
        let manifest = CKRecord.ID(recordName: "manifest"), payload = CKRecord.ID(recordName: "payload")
        func refused(_ codes: [CKRecord.ID: CKError.Code]) -> Bool {
            CloudKitClipboardTransport.isRefusedForAnotherRecord(
                CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: codes.mapValues { CKError($0) }]), recordID: manifest)
        }
        #expect(refused([manifest: .batchRequestFailed, payload: .unknownItem]))
        #expect(refused([manifest: .batchRequestFailed, payload: .serverRecordChanged]))
        #expect(refused([payload: .unknownItem]))
        #expect(!refused([manifest: .quotaExceeded, payload: .batchRequestFailed]))
    }

    @Test func aZoneMadeAgainDuringAnUploadLosesNoClip() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(texts)
        database.remakeZone(after: .store)
        try await device.run()
        try database.expectOnlyWhatTheManifestLists()
        try await other.run()
        #expect(try await other.texts() == Set(texts))
    }

    @Test func aZoneEmptiedDuringTheFirstPublicationLosesNoClip() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(texts)
        database.emptyZoneAfterNextStore()
        try await device.run()
        try database.expectOnlyWhatTheManifestLists()
        try await other.run()
        #expect(try await other.texts() == Set(texts))
    }

    @Test func aFirstPublicationConflictsWhenItsZoneWasEmptied() async throws {
        let database = try ClipboardRecordDatabase()
        defer { database.removeFiles() }
        let transport = CloudKitClipboardTransport(generation: "reset-test", bound: .standard, calls: database.calls)
        var snapshot = try await transport.fetch()
        snapshot.entries = [UUID(): Data("clip".utf8)]
        database.emptyZoneAfterNextStore()
        await #expect(throws: ClipboardCloudError.conflict) {
            try await transport.save(snapshot, cancellation: ClipboardCloudCancellation())
        }
        snapshot.version = try await transport.fetch().version
        try await transport.save(snapshot, cancellation: ClipboardCloudCancellation())
        try database.expectOnlyWhatTheManifestLists()
        let other = CloudKitClipboardTransport(generation: "reset-test", bound: .standard, calls: database.calls)
        #expect(try await other.fetch().entries == snapshot.entries)
    }

    @Test func aZoneEmptiedAfterALostFirstManifestResponseLosesNoClip() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(texts)
        database.loseNextResponse(to: .manifest)
        device.retryWait.set { database.removeAllRecords() }
        try await device.run()
        try database.expectOnlyWhatTheManifestLists()
        try await other.run()
        #expect(try await other.texts() == Set(texts))
    }

    /// The new zone's manifest has the version this device read in the old one, so iCloud accepts the save.
    @Test(arguments: [ClipboardSyncStep.manifestRead, .check, .store])
    func aZoneMadeAgainDuringALaterUploadLosesNoClip(after step: ClipboardSyncStep) async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(["first"])
        try await device.run()
        try await device.insert(["second"])
        database.remakeZone(after: step)
        try await device.run()
        #expect(!database.isZoneRemakePending)
        try database.expectOnlyWhatTheManifestLists()
        try await other.run()
        #expect(try await other.texts() == ["first", "second"])
    }

    /// Such a manifest stops sync on every other device, so the one that has the payload puts it back.
    @Test func anUploadRestoresAPayloadThatTheManifestListsButICloudLost() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(["first"])
        try await device.run()
        try database.removeLargestPayload()
        try await device.insert(["second"])
        try await device.run()
        try database.expectOnlyWhatTheManifestLists()
        try await other.run()
        #expect(try await other.texts() == ["first", "second"])
    }

    /// The other device puts its payload back in the new zone, so that payload can't show it's a new one.
    @Test func aPayloadRestoredInANewZoneHidesNoMissingClip() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(["first"])
        try await device.run()
        let restorer = CloudKitClipboardTransport(generation: "transfer-test", bound: .standard, calls: database.calls)
        let old = try await restorer.fetch()
        try await device.insert(["second"])
        database.loseNextResponse(to: .manifest)
        device.retryWait.set {
            let cancellation = ClipboardCloudCancellation()
            database.removeAllRecords()
            await #expect(throws: ClipboardCloudError.self) { try await restorer.save(old, cancellation: cancellation) }
            var new = try await restorer.fetch()
            new.entries = old.entries
            try await restorer.save(new, cancellation: cancellation)
        }
        try await device.run()
        try database.expectOnlyWhatTheManifestLists()
        try await other.run()
        #expect(try await other.texts() == ["first", "second"])
    }

    @Test func deletingTheLastClipKeepsWhatAnotherDeviceStoredInANewZone() async throws {
        let database = try ClipboardRecordDatabase()
        defer { database.removeFiles() }
        let device = CloudKitClipboardTransport(generation: "delete-test", bound: .standard, calls: database.calls)
        let other = CloudKitClipboardTransport(generation: "delete-test", bound: .standard, calls: database.calls)
        let cancellation = ClipboardCloudCancellation()
        try await device.save(ClipboardCloudSnapshot(entries: [UUID(): Data("old".utf8)]), cancellation: cancellation)
        var emptied = try await device.fetch()
        emptied.entries = [:]
        database.removeAllRecords()
        let theirs = ClipboardCloudSnapshot(entries: [UUID(): Data("new".utf8)])
        try await other.save(theirs, cancellation: cancellation)
        await #expect(throws: ClipboardCloudError.conflict) { try await device.save(emptied, cancellation: cancellation) }
        #expect(try await device.fetch().entries == theirs.entries)
    }

    @Test func aClipAnotherDeviceJustDeletedIsNotStoredAgain() async throws {
        let database = try ClipboardRecordDatabase()
        defer { database.removeFiles() }
        let device = CloudKitClipboardTransport(generation: "delete-test", bound: .standard, calls: database.calls)
        let other = CloudKitClipboardTransport(generation: "delete-test", bound: .standard, calls: database.calls)
        let cancellation = ClipboardCloudCancellation()
        let kept = UUID(), deleted = UUID()
        try await device.save(ClipboardCloudSnapshot(entries: [kept: Data("kept".utf8), deleted: Data("deleted".utf8)]),
                              cancellation: cancellation)
        var mine = try await device.fetch(), theirs = try await other.fetch()
        mine.entries[deleted] = nil
        theirs.entries = [:]
        try await other.save(theirs, cancellation: cancellation)
        await #expect(throws: ClipboardCloudError.conflict) { try await device.save(mine, cancellation: cancellation) }
        #expect(database.payloadRecordCount == 0)
    }

    /// The retry uses the same snapshot, so it still has to notice that the manifest was replaced.
    @Test func clipsAnotherDeviceDeletedAreNotStoredAgainAfterADroppedCheck() async throws {
        let database = try ClipboardRecordDatabase()
        defer { database.removeFiles() }
        let device = CloudKitClipboardTransport(generation: "delete-test", bound: .standard, calls: database.calls)
        let other = CloudKitClipboardTransport(generation: "delete-test", bound: .standard, calls: database.calls)
        let cancellation = ClipboardCloudCancellation()
        // Many are missing, so in any order some are checked before the one that fails.
        let clips = Dictionary(uniqueKeysWithValues: texts.map { (UUID(), Data($0.utf8)) })
        try await device.save(ClipboardCloudSnapshot(entries: clips), cancellation: cancellation)
        let mine = try await device.fetch()
        var theirs = try await other.fetch()
        theirs.entries = Dictionary(uniqueKeysWithValues: theirs.entries.prefix(1).map { ($0.key, $0.value) })
        try await other.save(theirs, cancellation: cancellation)
        database.dropConnectionDuringNextCheck()
        await #expect(throws: CKError.self) { try await device.save(mine, cancellation: cancellation) }
        await #expect(throws: ClipboardCloudError.conflict) { try await device.save(mine, cancellation: cancellation) }
        #expect(database.payloadRecordCount == 1)
    }

    @Test func aZoneMadeAgainBeforeADeletionIsSentLosesNoOtherClip() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(["kept", "deleted"])
        try await device.run()
        let deleted = try #require(try await device.store.load().entries.first { $0.plainText == "deleted" })
        try await device.store.delete(id: deleted.id)
        database.remakeZone(after: .manifestRead)
        try await device.run()
        try database.expectOnlyWhatTheManifestLists()
        try await other.run()
        #expect(try await other.texts() == ["kept"])
    }

    @Test func aZoneMadeAgainAfterAnEmptyManifestLosesNoClip() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        let transport = CloudKitClipboardTransport(generation: "transfer-test", bound: .standard, calls: database.calls)
        try await transport.save(ClipboardCloudSnapshot(), cancellation: ClipboardCloudCancellation())
        try await device.insert(["one", "two"])
        database.remakeZone(after: .store)
        try await device.run()
        try database.expectOnlyWhatTheManifestLists()
        try await other.run()
        #expect(try await other.texts() == ["one", "two"])
    }

    @Test func theFakeAcceptsAVersionFromADeletedZoneLikeCloudKit() async throws {
        let database = try ClipboardRecordDatabase()
        defer { database.removeFiles() }
        func transport() -> CloudKitClipboardTransport {
            CloudKitClipboardTransport(generation: "version-test", bound: .standard, calls: database.calls)
        }
        let first = transport(), cancellation = ClipboardCloudCancellation()
        let clip = ClipboardCloudSnapshot(entries: [UUID(): Data("clip".utf8)])
        try await first.save(clip, cancellation: cancellation)
        var old = try await first.fetch()
        database.removeAllRecords()
        try await transport().save(clip, cancellation: cancellation)
        old.entries = [:]
        // Only the version is under test: this manifest lists nothing, so it breaks no reader.
        try await transport().save(old, cancellation: cancellation)
    }

    @Test func aZoneEmptiedBeforeAnOldPayloadIsDeletedLosesNoClip() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(["edited"])
        database.refuseSaves(.quotaExceeded, after: 1)
        await #expect(throws: CKError.self) { try await device.run() }
        database.acceptSaves()
        let clip = try #require(try await device.store.load().entries.first)
        try await device.store.setPinned(true, id: clip.id)
        // The old payload is found, and gone by the time the manifest save deletes it.
        database.emptyZoneAfterNextCheck()
        try await device.run()
        try database.expectOnlyWhatTheManifestLists()
        #expect(try await other.run().entries.map(\.isPinned) == [true])
    }

    @Test func aZoneEmptiedBeforeAFirstDeletionIsSentStillDeliversIt() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles() }
        try await device.insert(["deleted"])
        database.refuseSaves(.quotaExceeded, after: 1)
        await #expect(throws: CKError.self) { try await device.run() }
        database.acceptSaves()
        let clip = try #require(try await device.store.load().entries.first)
        try await device.store.delete(id: clip.id)
        database.emptyZoneAfterNextCheck()
        try await device.run()
        #expect(try database.expectOnlyWhatTheManifestLists().isEmpty)
        let reader = CloudKitClipboardTransport(generation: "transfer-test", bound: .standard, calls: database.calls)
        #expect(try await reader.fetch().tombstones.keys.contains(clip.id))
    }

    @Test func aClipWhosePayloadIsMissingCanStillBeDeleted() async throws {
        let database = try ClipboardRecordDatabase()
        defer { database.removeFiles() }
        let transport = CloudKitClipboardTransport(generation: "delete-test", bound: .standard, calls: database.calls)
        let cancellation = ClipboardCloudCancellation()
        try await transport.save(ClipboardCloudSnapshot(entries: [UUID(): Data("clip".utf8)]), cancellation: cancellation)
        var emptied = try await transport.fetch()
        emptied.entries = [:]
        try database.removeLargestPayload()
        await #expect(throws: ClipboardCloudError.conflict) { try await transport.save(emptied, cancellation: cancellation) }
        emptied = try await transport.fetch()
        emptied.entries = [:]
        try await transport.save(emptied, cancellation: cancellation)
        #expect(try database.expectOnlyWhatTheManifestLists().isEmpty)
    }

    @Test func twoDevicesPublishingFirstAtOnceLeaveOneWholeManifest() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        let fresh = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles(); fresh.removeFiles() }
        try await device.insert(["one", "two"])
        try await other.insert(["three"])
        // The other device publishes while this one is between its first payload and its manifest.
        database.loseNextResponse(to: .payload)
        device.retryWait.set { try await other.run() }
        try await device.run()
        try database.expectOnlyWhatTheManifestLists()
        try await other.run(); try await fresh.run()
        for current in [device, other, fresh] {
            #expect(try await current.texts() == ["one", "two", "three"])
        }
    }

    @Test func aWitnessAnotherDeviceDeletedCausesOneOrdinaryRetry() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(["deleted"])
        let deleted = try #require(try await device.store.load().entries.first)
        database.loseNextResponse(to: .manifest)
        let triesByOther = Mutex(0)
        device.retryWait.set {
            try await other.run()
            try await other.store.delete(id: deleted.id)
            let tries = database.saveTries
            try await other.run()
            triesByOther.withLock { $0 = database.saveTries - tries }
        }
        try await device.run()
        #expect(database.saveTries - triesByOther.withLock { $0 } == 3, "The payload, the lost manifest, and one refused retry")
        #expect(try await device.texts().isEmpty)
        #expect(try database.expectOnlyWhatTheManifestLists().isEmpty)
    }

    @Test(arguments: [true, false])
    func aZoneDeletedBeforeASaveIsMadeAgainByThatPass(hasStoredPayloads: Bool) async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(["first"])
        try await device.run()
        try await device.insert(["second"])
        if hasStoredPayloads {
            database.refuseSaves(.quotaExceeded, after: 1)
            await #expect(throws: CKError.self) { try await device.run() }
            database.acceptSaves()
            device.sync.endUploadDelay()
        }
        database.deleteZoneAfterNextManifestRead()
        try await device.run()
        try database.expectOnlyWhatTheManifestLists()
        try await other.run()
        #expect(try await other.texts() == ["first", "second"])
    }

    @Test func aManifestWhoseResponseWasLostGivesWayToAnotherDevice() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        let fresh = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles(); fresh.removeFiles() }
        try await device.insert(["kept", "replaced"])
        let replaced = try #require(try await device.store.load().entries.first { $0.plainText == "replaced" })
        database.loseNextResponse(to: .manifest)
        device.retryWait.set {
            try await other.run()
            try await other.store.setPinned(true, id: replaced.id)
            try await other.run()
        }
        for current in [device, other] {
            let history = try await current.run()
            #expect(history.entries.first { $0.id == replaced.id }?.isPinned == true)
            try database.expectOnlyWhatTheManifestLists()
        }
        #expect(database.payloadsStored == 3, "The replaced payload is not stored again")
        try await fresh.run()
        #expect(try await fresh.texts() == ["kept", "replaced"])
    }

    @Test func aClipDeletedAfterALostManifestResponseIsNotStoredAgain() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles() }
        try await device.insert(["kept", "deleted"])
        let deleted = try #require(try await device.store.load().entries.first { $0.plainText == "deleted" })
        database.loseNextResponse(to: .manifest)
        device.retryWait.set {
            try await other.run()
            try await other.store.delete(id: deleted.id)
            try await other.run()
        }
        try await device.run()
        #expect(database.payloadsStored == 2)
        try database.expectOnlyWhatTheManifestLists()
        let relaunched = device.relaunched()
        try await relaunched.run()
        #expect(try await relaunched.texts() == ["kept"])
        try database.expectOnlyWhatTheManifestLists()
    }

    @Test func aManifestThatKeepsFailingShowsTheRealErrorAfterTheUsualWaits() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles() }
        try await device.insert(["clip"])
        database.refuseSaves(.networkFailure, after: 1)
        do {
            try await device.run()
            Issue.record("The manifest was refused")
        } catch { #expect((error as? CKError)?.code == .networkFailure) }
        #expect(database.saveTries == 1 + 3)
        #expect(device.clock.elapsed == .seconds(1 + 2))
    }

    @Test(arguments: [false, true])
    func manyPinsDeletedAtOnceLeaveNothingInICloud(losesResponse: Bool) async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles() }
        let pins = (0..<201).map { index in
            ClipboardEntry(items: [.init(representations: [
                .init(type: "public.utf8-plain-text", data: Data("pin \(index)".utf8))
            ])], pinnedAt: Date())
        }
        try await device.store.save(ClipboardHistoryState(entries: pins))
        try await device.run()
        #expect(try database.expectOnlyWhatTheManifestLists().count == pins.count)

        for pin in pins { try await device.store.delete(id: pin.id) }
        if losesResponse { database.loseNextResponse(to: .manifest) }
        try await device.run(); try await device.run()
        try await device.relaunched().run()
        #expect(try database.expectOnlyWhatTheManifestLists().isEmpty)
    }

    @Test func aRefusedManifestDeletesNoPublishedClip() async throws {
        let database = try ClipboardRecordDatabase()
        defer { database.removeFiles() }
        func transport() -> CloudKitClipboardTransport {
            CloudKitClipboardTransport(generation: "swap-test", bound: .standard, calls: database.calls)
        }
        let first = transport(), second = transport(), cancellation = ClipboardCloudCancellation()
        let x = UUID(), y = UUID(), both = [x: Data("x".utf8), y: Data("y".utf8)]
        try await first.save(ClipboardCloudSnapshot(entries: [x: Data("x".utf8)]), cancellation: cancellation)
        var dropping = try await first.fetch(), adding = try await second.fetch()
        adding.entries = both
        try await second.save(adding, cancellation: cancellation)
        dropping.entries = [:]
        await #expect(throws: ClipboardCloudError.conflict) {
            try await first.save(dropping, cancellation: cancellation)
        }
        #expect(try await transport().fetch().entries == both)
    }

    @Test func theSameClipsStoredByTwoDevicesLeaveOneCopy() async throws {
        let database = try ClipboardRecordDatabase()
        let device = ClipboardTransferDevice(database), other = ClipboardTransferDevice(database)
        let fresh = ClipboardTransferDevice(database)
        defer { database.removeFiles(); device.removeFiles(); other.removeFiles(); fresh.removeFiles() }
        try await device.insert(texts)
        try await device.run(); try await other.run()
        database.removeAllRecords()
        database.refuseSaves(.quotaExceeded, after: texts.count)
        await #expect(throws: CKError.self) { try await device.run() }
        database.acceptSaves()
        try await other.run()
        let published = try database.expectOnlyWhatTheManifestLists(leftovers: texts.count)

        try await device.insert(["new clip"])
        try await device.run()
        #expect(try database.expectOnlyWhatTheManifestLists().isSuperset(of: published), "Published records stay")
        try await fresh.run()
        #expect(try await fresh.texts() == Set(texts + ["new clip"]))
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
