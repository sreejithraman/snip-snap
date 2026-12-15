import AppKit
import SnipSnapCore
import XCTest
@testable import SnipSnap
@testable import SnipSnapCloud

extension ClipboardHistoryTests {
    func testFirstPollAfterAnAccountChangeWhileQuitUploadsNothing() async throws {
        try await assertFirstPollUploadsNothingUnderAnotherAccount(historyBoundToAccountA: true)
    }

    func testFirstPollAfterAnAccountChangeWhileQuitUploadsNothingFromUnboundHistory() async throws {
        try await assertFirstPollUploadsNothingUnderAnotherAccount(historyBoundToAccountA: false)
    }

    func testAppCompositionChecksTheAccount() throws {
        let context = try makeContext()
        // As SnipSnapApp wires it, with no service factory.
        context.history.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: context.storeURL.deletingLastPathComponent()
                .appendingPathComponent("SyncMode", isDirectory: true),
            mainEnabled: { false },
            generation: { nil }
        )

        XCTAssertTrue(context.history.cloudChecksAccount)
    }

    func testAccountResetWithoutAClipboardBindingKeepsAnEditMadeDuringIt() async throws {
        let kept = clipboardEntry("kept")
        let deleted = clipboardEntry("deleted")
        let context = try makeContext(persistedEntries: [kept, deleted])
        let history = context.history
        let syncRoot = context.storeURL.deletingLastPathComponent()
            .appendingPathComponent("SyncMode", isDirectory: true)
        let service = ClipboardCloudSyncService(
            store: history.sharedStore, syncRootURL: syncRoot,
            makeTransport: { _ in ClipboardHeldUploadCloud(holdsFirstUpload: false) }
        )
        history.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: syncRoot,
            mainEnabled: { true },
            generation: { nil },
            makeCloudService: { _, _, _ in service }
        )
        await history.flushPersistence()
        XCTAssertEqual(Set(history.entries.map(\.id)), [kept.id, deleted.id])

        // The reset suspends before its turn in the history queue, so the delete lands first.
        let reset = Task.immediate { await history.resetCloudAccount() }
        history.delete(id: deleted.id)
        await reset.value
        await history.flushPersistence()

        XCTAssertEqual(history.entries.map(\.id), [kept.id])
        let stored = try await history.sharedStore.load()
        XCTAssertEqual(stored.entries.map(\.id), [kept.id])
        XCTAssertNotNil(stored.tombstones[deleted.id])
        XCTAssertNil(history.syncError)
    }

    func testAccountResetSetsAsideUnboundHistoryWhileClipboardSyncIsOn() async throws {
        let older = clipboardEntry("never synced")
        let unbound = try await makeUnboundHistory(holding: [older], clipboardSync: true)
        let history = unbound.history

        await history.resetCloudAccount()
        unbound.generationSource.current = clipboardSyncGeneration(account: "account-B")
        history.stopSync()
        await history.syncNow()

        let uploaded = await unbound.cloud.uploadedEntryIDs
        let uploadedTombstones = await unbound.cloud.uploadedTombstoneIDs
        XCTAssertEqual(uploaded, [])
        XCTAssertEqual(uploadedTombstones, [])
        XCTAssertEqual(history.entries.map(\.id), [])
        let setAside = try await setAsideHistories(in: unbound.historyDirectory)
        XCTAssertEqual(setAside.map { $0.entries.map(\.id) }, [[older.id]])
        XCTAssertNil(history.syncError)
    }

    func testFailedAccountResetKeepsUnboundHistoryOutOfTheNextAccount() async throws {
        let older = clipboardEntry("never synced")
        let unbound = try await makeUnboundHistory(holding: [older], clipboardSync: true)
        let history = unbound.history
        // The pre-save merge then fails reading the store, which isn't a decoding failure.
        try failSaves(at: history.sharedStore.url)

        await history.resetCloudAccount()
        let resetError = try XCTUnwrap(history.syncError)
        XCTAssertTrue(resetError.hasPrefix("Couldn’t update clipboard history for this account."))

        // The fixture's main sync is always on.
        unbound.generationSource.current = clipboardSyncGeneration(account: "account-B")
        history.stopSync()
        await history.syncNow()

        let uploadedWhileSavesFail = await unbound.cloud.uploadedEntryIDs
        let uploadedTombstonesWhileSavesFail = await unbound.cloud.uploadedTombstoneIDs
        XCTAssertEqual(uploadedWhileSavesFail, [])
        XCTAssertEqual(uploadedTombstonesWhileSavesFail, [])
        XCTAssertEqual(try Data(contentsOf: unbound.bindingURL), try JSONEncoder().encode("clipboard-reset-pending"))
        XCTAssertNotNil(history.syncError)

        try restoreSaves(at: history.sharedStore.url)
        history.stopSync()
        await history.syncNow()

        let uploaded = await unbound.cloud.uploadedEntryIDs
        let uploadedTombstones = await unbound.cloud.uploadedTombstoneIDs
        XCTAssertEqual(uploaded, [])
        XCTAssertEqual(uploadedTombstones, [])
        XCTAssertEqual(history.entries.map(\.id), [])
        let setAside = try await setAsideHistories(in: unbound.historyDirectory)
        XCTAssertTrue(setAside.contains { $0.entries.contains { $0.id == older.id } })
        XCTAssertNil(history.syncError)
    }

    func testFailedAccountResetKeepsUnboundHistoryOutOfTheNextAccountAfterARelaunch() async throws {
        let older = clipboardEntry("never synced")
        let unbound = try await makeUnboundHistory(holding: [older], clipboardSync: true)
        let storeURL = unbound.history.sharedStore.url
        // The pre-save merge then fails reading the store, which isn't a decoding failure.
        try failSaves(at: storeURL)
        await unbound.history.resetCloudAccount()
        XCTAssertNotNil(unbound.history.syncError)

        let accountB = clipboardSyncGeneration(account: "account-B")
        let bindingB = try JSONEncoder().encode(accountB)
        let source = unbound.generationSource
        let cloud = unbound.cloud
        source.current = accountB
        let relaunched = ClipboardHistory(
            pasteboard: unbound.pasteboard, defaults: unbound.defaults, storeURL: storeURL
        )
        relaunched.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: unbound.bindingURL.deletingLastPathComponent(),
            mainEnabled: { true },
            generation: { await source.generation() },
            makeCloudService: { store, _, syncRoot in
                ClipboardCloudSyncService(store: store, syncRootURL: syncRoot, makeTransport: { _ in cloud })
            }
        )
        await relaunched.waitForInitialLoad()
        relaunched.stopSync()
        await relaunched.syncNow()

        let uploadedWhileSavesFail = await cloud.uploadedEntryIDs
        XCTAssertEqual(uploadedWhileSavesFail, [])
        XCTAssertNotEqual(try? Data(contentsOf: unbound.bindingURL), bindingB)

        try restoreSaves(at: storeURL)
        relaunched.stopSync()
        await relaunched.syncNow()

        let uploaded = await cloud.uploadedEntryIDs
        let uploadedTombstones = await cloud.uploadedTombstoneIDs
        XCTAssertEqual(uploaded, [])
        XCTAssertEqual(uploadedTombstones, [])
        XCTAssertEqual(relaunched.entries.map(\.id), [])
        let setAside = try await setAsideHistories(in: unbound.historyDirectory)
        XCTAssertTrue(setAside.contains { $0.entries.contains { $0.id == older.id } })
        XCTAssertEqual(try Data(contentsOf: unbound.bindingURL), bindingB)
        XCTAssertNil(relaunched.syncError)
    }

    func testAccountResetSetsAsideACopyMadeAfterASetAsideLeftHistoryUnbound() async throws {
        let gate = ClipboardBindingResetGate(holding: .bindingRemoved)
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(
            syncing: [clipboardEntry("first generation")], resetStep: { try await gate.reach($0) }
        )
        let history = fixture.history
        let run = Task { await history.syncNow() }
        let held = await gate.stepHeld()
        XCTAssertTrue(held, "The set-aside never removed the binding")
        // With main sync off, the retry after the set-aside loads local history and binds nothing.
        fixture.mainSync.isOn = false
        gate.release()
        await run.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.bindingURL.path))

        let copy = try await capture("copied while unbound", in: fixture)
        await history.resetCloudAccount()
        fixture.mainSync.isOn = true
        // The fixture sends every generation but the first to secondCloud.
        fixture.generationSource.current = clipboardSyncGeneration(account: "account-B")
        history.stopSync()
        await history.syncNow()

        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertFalse(uploaded.contains(copy.id))
        XCTAssertFalse(history.entries.contains { $0.id == copy.id })
        let setAside = try await setAsideHistories(in: fixture)
        XCTAssertTrue(setAside.contains { $0.entries.contains { $0.id == copy.id } })
        XCTAssertNil(history.syncError)
    }

    func testAccountResetKeepsUnboundHistoryWhileSyncIsOffUntilTheUserTurnsSyncOn() async throws {
        let kept = clipboardEntry("kept while sync is off")
        let unbound = try await makeUnboundHistory(holding: [kept], clipboardSync: false)
        let history = unbound.history

        await history.resetCloudAccount()
        XCTAssertEqual(history.entries.map(\.id), [kept.id])
        let setAside = try await setAsideHistories(in: unbound.historyDirectory)
        XCTAssertEqual(setAside.count, 0)

        unbound.generationSource.current = clipboardSyncGeneration(account: "account-B")
        await history.syncNow()
        let uploadedWhileOff = await unbound.cloud.uploadedEntryIDs
        XCTAssertEqual(uploadedWhileOff, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: unbound.bindingURL.path))

        // The toggle in SnipSnap/SyncedContentSettingsView.swift opens the "Sync clipboard history?"
        // confirmation first; its button calls setSyncEnabled(true).
        history.setSyncEnabled(true)
        history.stopSync()
        await history.syncNow()

        let uploaded = await unbound.cloud.uploadedEntryIDs
        XCTAssertEqual(uploaded, [kept.id])
        XCTAssertEqual(history.entries.map(\.id), [kept.id])
        XCTAssertNil(history.syncError)
    }

    func testAccountResetAfterAFailedSaveSetsAsideTheCopyOnlyInMemory() async throws {
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(syncing: [clipboardEntry("account A")])
        let history = fixture.history
        let copy = try await captureWhileSavesFail("copied while saves fail", in: fixture)
        try restoreSaves(at: history.sharedStore.url)

        await history.resetCloudAccount()
        // The fixture sends every generation but the first to secondCloud.
        fixture.generationSource.current = clipboardSyncGeneration(account: "account-B")
        history.stopSync()
        await history.syncNow()

        let setAside = try await setAsideHistories(in: fixture)
        XCTAssertTrue(setAside.contains { $0.entries.contains { $0.id == copy.id } })
        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertFalse(uploaded.contains(copy.id))
        XCTAssertNil(history.syncError)
    }

    func testFailedArchiveKeepsTheShortcutUntilTheResetCommits() async throws {
        var pin = clipboardEntry("pinned")
        pin.pinnedAt = .now
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(syncing: [pin])
        let history = fixture.history
        history.assignShortcut(4, to: pin.id)
        let directory = fixture.historyDirectory.path
        let files = FileManager.default
        // The existing store stays readable, but the reset cannot create its archive beside it.
        let permissions = try XCTUnwrap(files.attributesOfItem(atPath: directory)[.posixPermissions])
        do {
            try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
            defer { try? files.setAttributes([.posixPermissions: permissions], ofItemAtPath: directory) }
            await history.resetCloudAccount()
            XCTAssertNotNil(history.syncError)
            XCTAssertTrue(history.entry(id: pin.id)?.isPinned == true)
            XCTAssertEqual(history.pinSettings.assignments, [4: pin.id])
        }

        await history.resetCloudAccount()
        XCTAssertNil(history.syncError)
        XCTAssertTrue(history.entries.isEmpty)
        XCTAssertTrue(history.pinSettings.assignments.isEmpty)
    }

    func testAccountResetWhileSavesStillFailKeepsTheHistoryAndTheBinding() async throws {
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(syncing: [clipboardEntry("account A")])
        let history = fixture.history
        let copy = try await captureWhileSavesFail("copied while saves fail", in: fixture)

        await history.resetCloudAccount()

        XCTAssertTrue(history.entries.contains { $0.id == copy.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.bindingURL.path))
        let resetError = try XCTUnwrap(history.syncError)
        XCTAssertTrue(resetError.hasPrefix("Couldn’t update clipboard history for this account."))

        // The fixture sends every generation but the first to secondCloud.
        fixture.generationSource.current = clipboardSyncGeneration(account: "account-B")
        history.stopSync()
        await history.syncNow()

        let uploaded = await fixture.secondCloud.uploadedEntryIDs
        XCTAssertEqual(uploaded, [])
        XCTAssertTrue(history.entries.contains { $0.id == copy.id })
    }

    func testAccountResetDropsCopiesStillWaitingForASetAside() async throws {
        for setAsideFails in [false, true] {
            let older = clipboardEntry("first generation")
            let copiedText = "copied before the account reset"
            let variant = setAsideFails ? "failed set-aside" : "successful set-aside"
            let gate = ClipboardBindingResetGate(
                holding: .historyCleared, failingOnce: setAsideFails ? .historyCleared : nil
            )
            let (fixture, run) = try await syncHeldAtHistoryCleared(syncing: [older], gate: gate)
            let history = fixture.history

            writeText(copiedText, to: fixture.pasteboard)
            history.poll()
            XCTAssertTrue(history.isSyncing)
            let reset = Task { await history.resetCloudAccount() }
            // The account reset stops the sync run, then queues its set-aside in the same turn.
            try await waitUntil { !history.isSyncing }
            gate.release()
            await run.value
            await reset.value
            await history.flushPersistence()
            history.stopSync()

            XCTAssertFalse(history.entries.contains { $0.text == copiedText }, variant)
            let stored = try await history.sharedStore.load()
            XCTAssertFalse(stored.entries.contains { $0.text == copiedText }, variant)
            let setAside = try await setAsideHistories(in: fixture)
            XCTAssertFalse(setAside.contains { $0.entries.contains { $0.text == copiedText } }, variant)

            fixture.generationSource.current = clipboardSyncGeneration(account: "account-B")
            await history.syncNow()
            history.stopSync()

            XCTAssertEqual(history.entries, [], variant)
            let uploaded = await fixture.secondCloud.uploadedEntryIDs
            let uploadedTombstones = await fixture.secondCloud.uploadedTombstoneIDs
            XCTAssertEqual(uploaded, [], variant)
            XCTAssertEqual(uploadedTombstones, [], variant)
        }
    }

    func testAccountResetStillDropsACopyMadeDuringIt() async throws {
        let older = clipboardEntry("first generation")
        let copiedText = "copied during the account reset"
        let gate = ClipboardBindingResetGate(holding: .historyCleared)
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(
            syncing: [older], resetStep: { try await gate.reach($0) }
        )
        let history = fixture.history
        let reset = Task { await history.resetCloudAccount() }
        let held = await gate.stepHeld()
        XCTAssertTrue(held, "The account reset never cleared the stored history")

        writeText(copiedText, to: fixture.pasteboard)
        history.poll()
        gate.release()
        await reset.value
        history.poll()
        await history.flushPersistence()

        XCTAssertFalse(history.entries.contains { $0.text == copiedText })
    }

    /// Relaunches on history copied under account A while the device is now on account B, and
    /// lets the first poll's sync run to its end.
    private func assertFirstPollUploadsNothingUnderAnotherAccount(historyBoundToAccountA bound: Bool) async throws {
        let quit = try makeContext(persistedEntries: [clipboardEntry("copied under account A")])
        let accountA = clipboardSyncGeneration(account: "account-A")
        let syncRoot = quit.storeURL.deletingLastPathComponent()
            .appendingPathComponent("SyncMode", isDirectory: true)
        let bindingURL = syncRoot.appendingPathComponent("clipboard-account-binding.json")
        if bound {
            try FileManager.default.createDirectory(at: syncRoot, withIntermediateDirectories: true)
            try JSONEncoder().encode(accountA).write(to: bindingURL)
        }
        quit.defaults.set(true, forKey: "clipboardSyncEnabled")
        let cloud = ClipboardHeldUploadCloud(holdsFirstUpload: false)
        let source = ClipboardSyncGenerationSource(accountA)
        let history = ClipboardHistory(pasteboard: quit.pasteboard, defaults: quit.defaults, storeURL: quit.storeURL)
        history.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: syncRoot,
            mainEnabled: { true },
            generation: { await source.generation() },
            makeCloudService: { store, _, syncRoot in
                ClipboardCloudSyncService(
                    store: store, syncRootURL: syncRoot, makeTransport: { _ in cloud },
                    accountState: FixedICloudAccountStateSource(state: .available(accountLineage: "account-B"))
                )
            }
        )
        await history.waitForInitialLoad()

        // The first poll after launch asks for a sync at once.
        history.poll()
        try await waitUntil { source.requestCount > 0 && !history.isSyncing }

        let uploaded = await cloud.uploadedEntryIDs
        let uploadedTombstones = await cloud.uploadedTombstoneIDs
        XCTAssertEqual(uploaded, [])
        XCTAssertEqual(uploadedTombstones, [])
        XCTAssertNotNil(history.syncError)
        if bound {
            XCTAssertEqual(try Data(contentsOf: bindingURL), try JSONEncoder().encode(accountA))
        } else {
            XCTAssertFalse(FileManager.default.fileExists(atPath: bindingURL.path))
        }
    }

    /// Sets up history holding `entries` with no clipboard binding, and clipboard sync on or off.
    private func makeUnboundHistory(
        holding entries: [ClipboardEntry], clipboardSync: Bool
    ) async throws -> ClipboardUnboundFixture {
        let cloud = ClipboardHeldUploadCloud(holdsFirstUpload: false)
        let context = try makeContext(persistedEntries: entries)
        let history = context.history
        let historyDirectory = context.storeURL.deletingLastPathComponent()
        let syncRoot = historyDirectory.appendingPathComponent("SyncMode", isDirectory: true)
        let service = ClipboardCloudSyncService(
            store: history.sharedStore, syncRootURL: syncRoot, makeTransport: { _ in cloud }
        )
        let source = ClipboardSyncGenerationSource(clipboardSyncGeneration())
        history.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: syncRoot,
            mainEnabled: { true },
            generation: { await source.generation() },
            makeCloudService: { _, _, _ in service }
        )
        await history.flushPersistence()
        if clipboardSync {
            history.setSyncEnabled(true)
            // Drops the debounced request, so nothing binds before the test syncs.
            history.stopSync()
        }
        XCTAssertEqual(Set(history.entries.map(\.id)), Set(entries.map(\.id)))
        return ClipboardUnboundFixture(
            history: history,
            pasteboard: context.pasteboard,
            defaults: context.defaults,
            historyDirectory: historyDirectory,
            bindingURL: syncRoot.appendingPathComponent("clipboard-account-binding.json"),
            cloud: cloud,
            generationSource: source
        )
    }
}

/// A history whose entries never synced, so it has no clipboard binding. Every sync generation
/// uploads to `cloud`.
private struct ClipboardUnboundFixture {
    let history: ClipboardHistory
    let pasteboard: NSPasteboard
    let defaults: UserDefaults
    let historyDirectory: URL
    let bindingURL: URL
    let cloud: ClipboardHeldUploadCloud
    let generationSource: ClipboardSyncGenerationSource
}
