import AppKit
import Combine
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

    func testTurningICloudSyncOffDuringAFailingSyncShowsNoClipboardError() async throws {
        var iCloudSyncIsOn = true
        let context = try makeContext()
        let history = context.history
        history.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: context.storeURL.deletingLastPathComponent()
                .appendingPathComponent("SyncMode", isDirectory: true),
            mainEnabled: { iCloudSyncIsOn },
            generation: {
                iCloudSyncIsOn = false
                throw ClipboardSyncTestFailure()
            }
        )
        history.setSyncEnabled(true)
        await history.syncNow()

        XCTAssertFalse(iCloudSyncIsOn, "The sync never reached the failing step")
        XCTAssertFalse(history.isSyncing)
        XCTAssertNil(history.syncError)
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
        let (fixture, run) = try await syncHeldAtHistoryCleared(syncing: [copied, deleted], gate: gate)
        let history = fixture.history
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

    /// Each published change redraws every view that watches the history.
    func testIdleSyncPassesPublishOnlyThatASyncIsRunning() async throws {
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(syncing: [clipboardEntry("one"), clipboardEntry("two")])
        fixture.generationSource.current = fixture.firstGeneration
        let history = fixture.history
        for _ in 0..<3 { await history.syncNow() }
        await history.flushPersistence()

        var publishes = 0
        var entryPublishes = 0
        let previewRevision = history.filePreviewRevision
        let watches = [
            history.objectWillChange.sink { publishes += 1 },
            history.$entries.dropFirst().sink { _ in entryPublishes += 1 }
        ]
        for _ in 0..<5 { await history.syncNow() }
        watches.forEach { $0.cancel() }

        XCTAssertEqual(publishes, 10, "Each pass starts and ends")
        XCTAssertEqual(entryPublishes, 0)
        XCTAssertEqual(history.filePreviewRevision, previewRevision)
        XCTAssertNil(history.syncError)
    }

    func testAnUnchangedPassClearsUploadsMarkedAgain() async throws {
        let entry = clipboardEntry("already uploaded")
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(syncing: [entry])
        fixture.generationSource.current = fixture.firstGeneration
        let history = fixture.history
        for _ in 0..<3 { await history.syncNow() }
        XCTAssertEqual(history.pendingUploadIDs, [])

        // Turning on a switch that is already on marks every entry without changing the history.
        history.setSyncEnabled(true)
        XCTAssertEqual(history.pendingUploadIDs, [entry.id])
        await history.syncNow()

        XCTAssertEqual(history.pendingUploadIDs, [])
    }

    func testAnUnchangedPassClearsAnEarlierSyncError() async throws {
        let context = try makeContext()
        let history = context.history
        let root = context.storeURL.deletingLastPathComponent().appendingPathComponent("SyncMode", isDirectory: true)
        let cloud = ClipboardHeldUploadCloud(holdsFirstUpload: false)
        var failsNextSync = false
        history.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: root,
            mainEnabled: { true },
            generation: {
                if failsNextSync { failsNextSync = false; throw ClipboardSyncTestFailure() }
                return "account-generation-A"
            },
            makeCloudService: { store, _, rootURL in
                ClipboardCloudSyncService(store: store, syncRootURL: rootURL, makeTransport: { _ in cloud })
            }
        )
        try await history.sharedStore.insert(clipboardEntry("synced"))
        history.setSyncEnabled(true)
        history.stopSync()
        for _ in 0..<3 { await history.syncNow() }
        failsNextSync = true
        await history.syncNow()
        XCTAssertNotNil(history.syncError)

        await history.syncNow()

        XCTAssertNil(history.syncError)
        XCTAssertEqual(history.entries.map(\.text), ["synced"])
    }

    func testTheTimerWaitsAfterARefusedUploadAndTryAgainDoesNot() async throws {
        let context = try makeContext()
        let history = context.history
        let root = context.storeURL.deletingLastPathComponent().appendingPathComponent("SyncMode", isDirectory: true)
        let cloud = ClipboardFullCloud()
        let (heldGeneration, releaseGeneration) = AsyncStream<Void>.makeStream()
        var holdsGeneration = false
        let start = ContinuousClock.now
        history.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: root,
            mainEnabled: { true },
            generation: {
                if holdsGeneration { for await _ in heldGeneration {} }
                return "account-generation-A"
            },
            makeCloudService: { store, _, rootURL in
                ClipboardCloudSyncService(store: store, syncRootURL: rootURL, makeTransport: { _ in cloud }, now: { start })
            }
        )
        try await history.sharedStore.insert(clipboardEntry("refused"))
        history.setSyncEnabled(true)
        try await waitUntil { !history.hasPendingSyncRequest }
        history.requestSync()
        try await waitUntil { !history.hasPendingSyncRequest }
        var tries = await cloud.uploadTries
        XCTAssertEqual(tries, 1)
        XCTAssertNotNil(history.syncError)

        await history.syncNow()
        tries = await cloud.uploadTries
        XCTAssertEqual(tries, 2)

        // Try Again joins a timer's sync that is already running.
        holdsGeneration = true
        history.requestSync()
        try await waitUntil { history.isSyncing }
        await history.syncNow()
        releaseGeneration.finish()
        try await waitUntil { !history.hasPendingSyncRequest }
        tries = await cloud.uploadTries
        XCTAssertEqual(tries, 3)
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

    func testSetAsideAfterAFailedSaveSetsAsideTheCopyOnlyInMemory() async throws {
        let older = clipboardEntry("first generation")
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(syncing: [older])
        let history = fixture.history
        let copy = try await captureWhileSavesFail("copied while saves fail", in: fixture)
        try restoreSaves(at: history.sharedStore.url)
        let storedBeforeSetAside = try await history.sharedStore.load()
        XCTAssertFalse(storedBeforeSetAside.entries.contains { $0.id == copy.id })

        await history.syncNow()

        let setAside = try await onlySetAsideHistory(in: fixture)
        XCTAssertEqual(Set(setAside.entries.map(\.id)), [older.id, copy.id])
        XCTAssertFalse(history.entries.contains { $0.id == copy.id })
        let stored = try await history.sharedStore.load()
        XCTAssertFalse(stored.entries.contains { $0.id == copy.id })
        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertFalse(uploaded.contains(copy.id))
        XCTAssertNil(history.syncError)
    }

    func testSetAsideWhileSavesStillFailKeepsTheHistoryAndTheBinding() async throws {
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(syncing: [clipboardEntry("first generation")])
        let history = fixture.history
        let copy = try await captureWhileSavesFail("copied while saves fail", in: fixture)

        await history.syncNow()

        XCTAssertTrue(history.entries.contains { $0.id == copy.id })
        XCTAssertEqual(try Data(contentsOf: fixture.bindingURL), try JSONEncoder().encode(fixture.firstGeneration))
        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertEqual(uploaded, [])
        XCTAssertNotNil(history.syncError)
    }

    func testSetAsideSetsAsideAnUnreadableHistoryFileAsIs() async throws {
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(syncing: [clipboardEntry("first generation")])
        let history = fixture.history
        let unreadable = Data("not clipboard history".utf8)
        try unreadable.write(to: history.sharedStore.url, options: .atomic)
        _ = try await capture("copied while the file is unreadable", in: fixture)
        XCTAssertNotNil(history.persistenceError)

        await history.syncNow()

        let setAsideFiles = try FileManager.default
            .contentsOfDirectory(at: fixture.historyDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("clipboard-quarantine-") }
        XCTAssertEqual(try setAsideFiles.map { try Data(contentsOf: $0) }, [unreadable])
        let stored = try await history.sharedStore.load()
        XCTAssertEqual(stored.entries.map(\.id), [])
        XCTAssertEqual(try Data(contentsOf: fixture.bindingURL), try JSONEncoder().encode(fixture.secondGeneration))
        XCTAssertNil(history.syncError)
    }

    func testSetAsideWaitingForSavesRunsAgainOnlyOnTheNextSync() async throws {
        let diagnostics = ClipboardDiagnosticProbe()
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(
            syncing: [clipboardEntry("first generation")], diagnostics: diagnostics.recorder
        )
        let history = fixture.history
        let copy = try await captureWhileSavesFail("copied while saves fail", in: fixture)
        await history.syncNow()
        let syncError = try XCTUnwrap(history.syncError)
        XCTAssertTrue(syncError.hasPrefix("Couldn’t sync clipboard history."))
        // Normal syncs come from poll()'s 15-second rule and from onChange after a save, never
        // from the failure.
        XCTAssertFalse(history.hasPendingSyncRequest)
        XCTAssertEqual(diagnostics.events.filter { $0.operation == "clipboard.sync" }.count, 1)
        XCTAssertEqual(Set(diagnostics.events.map(\.operation)), ["clipboard.persist", "clipboard.sync"])
        XCTAssertEqual(history.syncError, syncError)
        XCTAssertEqual(history.persistenceError, "Couldn’t save clipboard history. Try again.")

        try restoreSaves(at: history.sharedStore.url)
        // Stands in for the next normal sync.
        history.stopSync()
        await history.syncNow()

        XCTAssertNil(history.syncError)
        XCTAssertEqual(try Data(contentsOf: fixture.bindingURL), try JSONEncoder().encode(fixture.secondGeneration))
        let setAside = try await onlySetAsideHistory(in: fixture)
        XCTAssertTrue(setAside.entries.contains { $0.id == copy.id })
    }

    func testCopyDuringTheSetAsideIsRecordedInTheNewHistory() async throws {
        let older = clipboardEntry("first generation")
        let copiedText = "copied during the set-aside"
        let gate = ClipboardBindingResetGate(holding: .historyCleared)
        let (fixture, run) = try await syncHeldAtHistoryCleared(syncing: [older], gate: gate)
        let history = fixture.history

        writeText(copiedText, to: fixture.pasteboard)
        history.poll()
        await finishHeldSync(run, releasing: gate, history: history)
        history.stopSync()

        let copies = history.entries.filter { $0.text == copiedText }
        XCTAssertEqual(copies.count, 1)
        let copy = try XCTUnwrap(copies.first)
        let stored = try await history.sharedStore.load()
        XCTAssertTrue(stored.entries.contains { $0.id == copy.id })
        let setAside = try await onlySetAsideHistory(in: fixture)
        XCTAssertEqual(setAside.entries.map(\.id), [older.id])
        XCTAssertNil(history.syncError)

        await history.syncNow()
        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertTrue(uploaded.contains(copy.id))
        XCTAssertFalse(uploaded.contains(older.id))
    }

    func testTurningSyncOffDuringTheSetAsideKeepsTheNewCopyWaitingToSync() async throws {
        let copiedText = "copied during the set-aside"
        let gate = ClipboardBindingResetGate(holding: .historyCleared)
        let (fixture, run) = try await syncHeldAtHistoryCleared(
            syncing: [clipboardEntry("first generation")], gate: gate
        )
        let history = fixture.history

        writeText(copiedText, to: fixture.pasteboard)
        history.poll()
        fixture.mainSync.isOn = false
        await finishHeldSync(run, releasing: gate, history: history)

        let copy = try XCTUnwrap(history.entries.first { $0.text == copiedText })
        XCTAssertTrue(history.pendingUploadIDs.contains(copy.id))
        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertEqual(uploaded, [])
    }

    func testTurningSyncOffBeforeTheRunStartsKeepsEntriesWaitingToSync() async throws {
        let context = try makeContext()
        let history = context.history
        // Sync is off only as the run starts, like a turn-off that then fails.
        let mainSync = ClipboardMainSyncSwitch()
        let cloud = ClipboardHeldUploadCloud(holdsFirstUpload: false)
        var turnsOffAsTheRunStarts = true
        history.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: context.storeURL.deletingLastPathComponent()
                .appendingPathComponent("SyncMode", isDirectory: true),
            mainEnabled: {
                defer { mainSync.isOn = true }
                return mainSync.isOn
            },
            generation: {
                if turnsOffAsTheRunStarts { await MainActor.run { mainSync.isOn = false } }
                return "account-generation-A"
            },
            makeCloudService: { store, _, rootURL in
                ClipboardCloudSyncService(store: store, syncRootURL: rootURL, makeTransport: { _ in cloud })
            }
        )
        writeText("not uploaded yet", to: context.pasteboard)
        history.poll()
        await history.flushPersistence()
        history.setSyncEnabled(true)
        history.stopSync()
        let entry = try XCTUnwrap(history.entries.first)
        XCTAssertTrue(history.pendingUploadIDs.contains(entry.id))

        await history.syncNow()

        XCTAssertTrue(history.pendingUploadIDs.contains(entry.id))
        XCTAssertNil(history.syncError)
        let uploadedWhileOff = await cloud.uploadedEntryIDs
        XCTAssertEqual(uploadedWhileOff, [])

        turnsOffAsTheRunStarts = false
        await history.syncNow()

        let uploaded = await cloud.uploadedEntryIDs
        XCTAssertEqual(uploaded, [entry.id])
        XCTAssertFalse(history.pendingUploadIDs.contains(entry.id))
    }

    func testCopyOfASetAsideEntryDuringTheSetAsideIsNotRecapturedIntoTheNewHistory() async throws {
        let olderText = "first generation"
        let older = clipboardEntry(olderText)
        let gate = ClipboardBindingResetGate(holding: .historyCleared)
        let (fixture, run) = try await syncHeldAtHistoryCleared(syncing: [older], gate: gate)
        let history = fixture.history

        XCTAssertTrue(history.restore(older))
        history.poll()
        await finishHeldSync(run, releasing: gate, history: history)
        history.stopSync()

        XCTAssertFalse(history.entries.contains { $0.text == olderText })
        let stored = try await history.sharedStore.load()
        XCTAssertFalse(stored.entries.contains { $0.text == olderText })
        XCTAssertEqual(fixture.pasteboard.string(forType: .string), olderText)

        await history.syncNow()
        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        let uploadedTombstones = await fixture.secondCloud.uploadedTombstoneIDs
        let storedAfterSync = try await history.sharedStore.load()
        XCTAssertTrue(uploaded.allSatisfy { id in
            storedAfterSync.entries.contains { $0.id == id && $0.text != olderText }
        })
        XCTAssertFalse(uploadedTombstones.contains(older.id))
    }

    func testClearDuringTheSetAsideDropsTheCopyWaitingForIt() async throws {
        let older = clipboardEntry("first generation")
        let copiedText = "copied before Clear History"
        let gate = ClipboardBindingResetGate(holding: .historyCleared)
        let (fixture, run) = try await syncHeldAtHistoryCleared(syncing: [older], gate: gate)
        let history = fixture.history

        writeText(copiedText, to: fixture.pasteboard)
        history.poll()
        history.clear()
        await finishHeldSync(run, releasing: gate, history: history)
        history.stopSync()

        XCTAssertFalse(history.entries.contains { $0.text == copiedText })
        let stored = try await history.sharedStore.load()
        XCTAssertFalse(stored.entries.contains { $0.text == copiedText })

        await history.syncNow()
        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertEqual(uploaded, [])
    }

    func testCopyDuringAFailedSetAsideStaysInTheCurrentHistory() async throws {
        for step in [ClipboardBindingResetStep.historyCleared, .bindingRemoved] {
            let older = clipboardEntry("first generation")
            let copiedText = "copied during a failed set-aside"
            let gate = ClipboardBindingResetGate(holding: step, failingOnce: step)
            let fixture = try await makeHistoryAdoptingANewSyncGeneration(
                syncing: [older], resetStep: { try await gate.reach($0) }
            )
            let history = fixture.history
            let run = Task { await history.syncNow() }
            let held = await gate.stepHeld()
            XCTAssertTrue(held, "The set-aside never reached \(step)")

            writeText(copiedText, to: fixture.pasteboard)
            history.poll()
            // The copy's save would schedule a sync; with the old binding kept, it would set the copy aside.
            fixture.mainSync.isOn = false
            await finishHeldSync(run, releasing: gate, history: history)

            let copies = history.entries.filter { $0.text == copiedText }
            XCTAssertEqual(copies.count, 1, "Failing at \(step)")
            let copy = try XCTUnwrap(copies.first, "Failing at \(step)")
            let stored = try await history.sharedStore.load()
            XCTAssertTrue(stored.entries.contains { $0.id == copy.id }, "Failing at \(step)")
            guard step == .bindingRemoved else { continue }

            fixture.mainSync.isOn = true
            await history.syncNow()
            let uploaded = await fixture.secondCloud.uploadedEntryIDs
            XCTAssertTrue(uploaded.contains(copy.id))
            XCTAssertFalse(uploaded.contains(older.id))
        }
    }

    /// Releases the held set-aside, lets its sync run finish, then polls and saves the history.
    private func finishHeldSync(
        _ run: Task<Void, Never>, releasing gate: ClipboardBindingResetGate, history: ClipboardHistory
    ) async {
        gate.release()
        await run.value
        history.poll()
        await history.flushPersistence()
    }
}
