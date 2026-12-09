import SnipSnapCore
import XCTest
@testable import SnipSnap
@testable import SnipSnapCloud

extension ClipboardHistoryTests {
    func testDisablingSyncDuringASuspendedRunEndsItAtOnce() async throws {
        let gate = ClipboardSyncGenerationGate(holding: [1, 2])
        let history = try makeSyncedHistory(gate)
        history.setSyncEnabled(true)
        let stoppedRun = Task { await history.syncNow() }
        try await waitUntil { gate.isHolding(1) }
        XCTAssertTrue(history.isSyncing)

        history.setSyncEnabled(false)
        XCTAssertFalse(history.isSyncing)

        history.setSyncEnabled(true)
        let nextRun = Task { await history.syncNow() }
        try await waitUntil { gate.isHolding(2) }
        let previewRevision = history.filePreviewRevision
        gate.release(1, throwing: ClipboardSyncTestFailure())
        await stoppedRun.value
        XCTAssertTrue(history.isSyncing)
        XCTAssertNil(history.syncError)
        XCTAssertEqual(history.filePreviewRevision, previewRevision)

        gate.release(2)
        await nextRun.value
        XCTAssertFalse(history.isSyncing)
    }

    func testStoppedSyncRequestDoesNotReleaseTheNewerRequest() async throws {
        let gate = ClipboardSyncGenerationGate(holding: [1, 2])
        let history = try makeSyncedHistory(gate)
        history.setSyncEnabled(true)
        try await waitUntil { gate.isHolding(1) }

        history.stopSync()
        history.requestSync()
        gate.release(1)
        try await waitUntil { gate.isHolding(2) }
        // The newer request is still running, so this one is absorbed rather than scheduled.
        history.requestSync()
        gate.release(2)
        try await waitUntil { !history.isSyncing }

        XCTAssertFalse(history.hasPendingSyncRequest)
        XCTAssertEqual(gate.requestCount, 2)
    }

    func testTurningICloudSyncOffFromTheStaleCopyAlertStopsTheUploadInFlight() async throws {
        let cloud = ClipboardHeldUploadCloud()
        let (disableFinished, finishDisable) = AsyncStream<Void>.makeStream()
        let settings = SyncedContentSettingsModel(
            mode: .iCloudSync,
            initialState: .failed(.iCloudUnavailable),
            disableAction: { _ in for await _ in disableFinished {} }
        )
        let context = try makeContext()
        let history = context.history
        let syncRoot = context.storeURL.deletingLastPathComponent()
            .appendingPathComponent("SyncMode", isDirectory: true)
        let service = ClipboardCloudSyncService(store: history.sharedStore, syncRootURL: syncRoot,
                                                makeTransport: { _ in cloud })
        history.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: syncRoot,
            // As SnipSnapApp wires it.
            mainEnabled: {
                guard settings.mode == .iCloudSync else { return false }
                return settings.state != .disabling
            },
            generation: { "account-generation-A" },
            makeCloudService: { _, _, _ in service }
        )
        try await history.sharedStore.insert(clipboardEntry("stays local"))
        history.setSyncEnabled(true)
        let run = Task { await history.syncNow() }
        let uploadHeld = await cloud.uploadHeld()
        XCTAssertTrue(uploadHeld, "The upload never started")
        XCTAssertFalse(service.pendingEntryIDs.isEmpty)

        // The alert's Turn off sync button.
        let disabling = Task.immediate { await settings.disableICloudSync(.useCurrentCache) }
        try await waitUntil { service.pendingEntryIDs.isEmpty }
        await cloud.resumeUpload()
        await run.value

        let uploaded = await cloud.uploadedEntryIDs
        XCTAssertEqual(uploaded, [])
        XCTAssertNil(history.syncError)
        finishDisable.finish()
        await disabling.value
    }

    func testSyncSetsAsideHistoryAndFollowsANewSyncGeneration() async throws {
        let diagnostics = ClipboardDiagnosticProbe()
        let older = clipboardEntry("first generation")
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(
            syncing: [older], diagnostics: diagnostics.recorder
        )
        let history = fixture.history
        await history.syncNow()

        XCTAssertNil(history.syncError)
        XCTAssertFalse(history.entries.contains { $0.id == older.id })
        let setAside = try await onlySetAsideHistory(in: fixture)
        XCTAssertEqual(setAside.entries.map(\.id), [older.id])

        let newer = try await capture("second generation", in: fixture)
        history.stopSync()
        await history.syncNow()

        let secondUpload = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertEqual(secondUpload, [newer.id])
        XCTAssertNil(history.syncError)
        XCTAssertEqual(diagnostics.events.map(\.operation), [])
    }

    func testWritesDuringTheSetAsideKeepOldHistoryOutOfTheNewSyncGeneration() async throws {
        let copied = clipboardEntry("copied again")
        let deleted = clipboardEntry("deleted")
        let oldIDs: Set<UUID> = [copied.id, deleted.id]
        let gate = ClipboardBindingResetGate(holding: .historyCleared)
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(
            syncing: [copied, deleted], resetStep: { try await gate.reach($0) }
        )
        let history = fixture.history
        let run = Task { await history.syncNow() }
        let held = await gate.stepHeld()
        XCTAssertTrue(held, "The set-aside never cleared the stored history")
        XCTAssertFalse(history.entries.contains { oldIDs.contains($0.id) })

        history.delete(id: deleted.id)
        XCTAssertTrue(history.restore(copied))
        XCTAssertEqual(fixture.pasteboard.string(forType: .string), "copied again")
        let snapshot = Task { try await history.checkedCLISnapshot() }
        // Lets the snapshot request its turn before the reset resumes.
        for _ in 0..<5 { await Task.yield() }
        gate.release()
        await run.value
        let snapshotEntries = try await snapshot.value
        await history.flushPersistence()
        history.stopSync()

        XCTAssertFalse(snapshotEntries.contains { oldIDs.contains($0.id) })
        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        let uploadedTombstones = await fixture.secondCloud.uploadedTombstoneIDs
        XCTAssertTrue(uploaded.isDisjoint(with: oldIDs))
        XCTAssertTrue(uploadedTombstones.isDisjoint(with: oldIDs))
        let stored = try await history.sharedStore.load()
        XCTAssertFalse(stored.entries.contains { oldIDs.contains($0.id) })
        XCTAssertFalse(history.entries.contains { oldIDs.contains($0.id) })
        XCTAssertNil(history.syncError)
    }

    func testSetAsideFailureAfterRemovingTheBindingKeepsOldHistoryOutOfTheNewSyncGeneration() async throws {
        let first = clipboardEntry("first")
        let second = clipboardEntry("second")
        let oldIDs: Set<UUID> = [first.id, second.id]
        let gate = ClipboardBindingResetGate(holding: .bindingRemoved, failingOnce: .bindingRemoved)
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(
            syncing: [first, second], resetStep: { try await gate.reach($0) }
        )
        let history = fixture.history
        let run = Task { await history.syncNow() }
        let held = await gate.stepHeld()
        XCTAssertTrue(held, "The set-aside never removed the binding")
        // An unreadable store also fails the reload after the failed reset.
        let storeURL = history.sharedStore.url
        try FileManager.default.removeItem(at: storeURL)
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: false)
        XCTAssertTrue(history.restore(first))
        gate.release()
        await run.value

        XCTAssertFalse(history.entries.contains { oldIDs.contains($0.id) })
        XCTAssertNotNil(history.syncError)
        try FileManager.default.removeItem(at: storeURL)
        await history.flushPersistence()
        let stored = try await history.sharedStore.load()
        XCTAssertFalse(stored.entries.contains { oldIDs.contains($0.id) })
        let uploadedAfterFailure = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertEqual(uploadedAfterFailure, [])

        let newer = try await capture("second generation", in: fixture)
        history.stopSync()
        await history.syncNow()

        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertEqual(uploaded, [newer.id])
        XCTAssertNil(history.syncError)
    }

    func testSetAsideFailureBeforeRemovingTheBindingSetsAsideAgainOnTheNextSync() async throws {
        let older = clipboardEntry("first generation")
        let gate = ClipboardBindingResetGate(failingOnce: .historyCleared)
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(
            syncing: [older], resetStep: { try await gate.reach($0) }
        )
        let history = fixture.history
        await history.syncNow()

        XCTAssertFalse(history.entries.contains { $0.id == older.id })
        XCTAssertNotNil(history.syncError)
        XCTAssertEqual(try Data(contentsOf: fixture.bindingURL), try JSONEncoder().encode(fixture.firstGeneration))

        history.stopSync()
        await history.syncNow()

        XCTAssertNil(history.syncError)
        XCTAssertEqual(try Data(contentsOf: fixture.bindingURL), try JSONEncoder().encode(fixture.secondGeneration))
        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertEqual(uploaded, [])
    }

    func testWritesAdmittedBeforeTheSetAsideFinishFirstAndStayOutOfTheNewSyncGeneration() async throws {
        let pinned = clipboardEntry("pinned before the set-aside")
        let read = clipboardEntry("read before the set-aside")
        let oldIDs: Set<UUID> = [pinned.id, read.id]
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(syncing: [pinned, read])
        let history = fixture.history

        // Each call takes its turn in the history queue before the next line runs, so the pin and
        // the read are queued and unstarted when the set-aside takes its turn.
        let pin = Task.immediate { await history.togglePinned(id: pinned.id) }
        let snapshot = Task.immediate { try await history.checkedCLISnapshot() }
        let reset = Task.immediate { await history.resetCloudAccount() }
        await pin.value
        let snapshotEntries = try await snapshot.value
        await reset.value

        XCTAssertEqual(Set(snapshotEntries.map(\.id)), oldIDs)
        let setAside = try await onlySetAsideHistory(in: fixture)
        XCTAssertEqual(Set(setAside.entries.map(\.id)), oldIDs)
        XCTAssertEqual(setAside.entries.first { $0.id == pinned.id }?.isPinned, true)
        XCTAssertFalse(history.entries.contains { oldIDs.contains($0.id) })
        XCTAssertNil(history.syncError)
        XCTAssertNil(history.persistenceError)

        history.stopSync()
        await history.syncNow()
        await history.flushPersistence()
        history.stopSync()

        XCTAssertEqual(try Data(contentsOf: fixture.bindingURL), try JSONEncoder().encode(fixture.secondGeneration))
        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        let uploadedTombstones = await fixture.secondCloud.uploadedTombstoneIDs
        XCTAssertTrue(uploaded.isDisjoint(with: oldIDs))
        XCTAssertTrue(uploadedTombstones.isDisjoint(with: oldIDs))
        let stored = try await history.sharedStore.load()
        XCTAssertFalse(stored.entries.contains { oldIDs.contains($0.id) })
        XCTAssertNil(history.syncError)
    }

    private func makeSyncedHistory(_ gate: ClipboardSyncGenerationGate) throws -> ClipboardHistory {
        let context = try makeContext()
        context.history.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: context.storeURL.deletingLastPathComponent()
                .appendingPathComponent("SyncMode", isDirectory: true),
            mainEnabled: { true },
            generation: { try await gate.generation() }
        )
        return context.history
    }
}

@MainActor
private final class ClipboardSyncGenerationGate {
    private(set) var requestCount = 0
    private let heldRequests: Set<Int>
    private var held: [Int: CheckedContinuation<String?, any Error>] = [:]

    init(holding requests: Set<Int>) {
        heldRequests = requests
    }

    func generation() async throws -> String? {
        requestCount += 1
        let request = requestCount
        guard heldRequests.contains(request) else { return nil }
        return try await withCheckedThrowingContinuation { held[request] = $0 }
    }

    func isHolding(_ request: Int) -> Bool {
        held[request] != nil
    }

    func release(_ request: Int, throwing error: (any Error)? = nil) {
        guard let continuation = held.removeValue(forKey: request) else { return }
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume(returning: nil)
        }
    }
}
