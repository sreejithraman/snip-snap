import SnipSnapCore
import XCTest
@testable import SnipSnap
@testable import SnipSnapCloud

extension ClipboardHistoryTests {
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
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(
            syncing: [older], resetStep: { try await gate.reach($0) }
        )
        let history = fixture.history
        let run = Task { await history.syncNow() }
        let held = await gate.stepHeld()
        XCTAssertTrue(held, "The set-aside never cleared the stored history")

        writeText(copiedText, to: fixture.pasteboard)
        history.poll()
        gate.release()
        await run.value
        history.poll()
        await history.flushPersistence()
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

    func testCopyOfASetAsideEntryDuringTheSetAsideIsNotRecapturedIntoTheNewHistory() async throws {
        let olderText = "first generation"
        let older = clipboardEntry(olderText)
        let gate = ClipboardBindingResetGate(holding: .historyCleared)
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(
            syncing: [older], resetStep: { try await gate.reach($0) }
        )
        let history = fixture.history
        let run = Task { await history.syncNow() }
        let held = await gate.stepHeld()
        XCTAssertTrue(held, "The set-aside never cleared the stored history")

        XCTAssertTrue(history.restore(older))
        history.poll()
        gate.release()
        await run.value
        history.poll()
        await history.flushPersistence()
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
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(
            syncing: [older], resetStep: { try await gate.reach($0) }
        )
        let history = fixture.history
        let run = Task { await history.syncNow() }
        let held = await gate.stepHeld()
        XCTAssertTrue(held, "The set-aside never cleared the stored history")

        writeText(copiedText, to: fixture.pasteboard)
        history.poll()
        history.clear()
        gate.release()
        await run.value
        history.poll()
        await history.flushPersistence()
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
            gate.release()
            await run.value
            history.poll()
            await history.flushPersistence()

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
}
