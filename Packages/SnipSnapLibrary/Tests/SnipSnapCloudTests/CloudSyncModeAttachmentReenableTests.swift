import SnipSnapCore
import SnipSnapTestSupport
import Synchronization
@testable import SnipSnapPersistence
@testable import SnipSnapCloud
import XCTest

extension ICloudSyncModeCoordinatorTests {
    func testOptOutKeepsAttachmentsReadableWhenBackgroundFetchOverlapsPromotion() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        _ = try await addAttachmentOnFirstClient(to: snip, from: fixture.peerURL, fixture: fixture)
        try await fixture.sync(fixture.peer)
        let localBefore = try await fixture.peer.activeLibrary().checkedSnapshot(sortedBy: .manual)
        let original = try XCTUnwrap(localBefore.snips.first(where: { $0.id == snip.id }))
        XCTAssertEqual(original.attachments.count, 2)
        let uncached = try XCTUnwrap(original.attachments.last)
        XCTAssertNil(localBefore.attachmentURLs[uncached.id])
        let lateFile = root.appendingPathComponent("late.txt")
        try Data("arrived after promotion started".utf8).write(to: lateFile)
        let newRecord = try await addAttachmentOnFirstClient(to: snip, from: lateFile, fixture: fixture)

        let transport = AutomaticSyncTransportProbe()
        let automaticSync = CloudFullSyncCoordinator(
            store: try await fixture.cloudStore(for: fixture.peer), transport: transport
        )
        _ = try await automaticSync.prepareAutomaticSync()
        let assetPause = OptOutAssetPause()
        let mode = ICloudSyncModeCoordinator(
            persistence: fixture.peer, namespace: fixture.namespace,
            textZone: fixture.metadataZone, payloadZone: fixture.payloadZone,
            makeTransport: { OptOutAssetTransport(raw: fixture.transport(), pause: assetPause) }
        )
        let executor = OptOutStepExecutor()
        let optOut = Task(executorPreference: executor) {
            try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
        }
        do {
            try await executor.runUntil("opt-out requests uncached bytes") { assetPause.entered.withLock { $0 } }
            let fetched = CloudFetchedBatch(
                id: UUID(), items: [.record(newRecord)],
                zoneEvents: [.fetched(fixture.metadataZone)], engineState: nil
            )
            await transport.setPending(.fetched(fetched))
            let backgroundFinished = Mutex(false)
            let background = Task {
                defer { backgroundFinished.withLock { $0 = true } }
                do {
                    _ = try await automaticSync.processAutomaticChanges()
                    XCTFail("A background fetch entered the source during the mode change")
                } catch {
                    XCTAssertEqual(error as? SyncModePersistenceError, .transitionInProgress)
                }
            }
            defer { background.cancel() }
            try await waitForQueuedMutations(fixture.peer, count: 1) { backgroundFinished.withLock { $0 } }
            guard backgroundFinished.withLock({ $0 }) else {
                XCTFail("The background fetch waited on the paused promotion instead of being rejected")
                throw CancellationError()
            }
            await background.value
            let pending = await (transport as any CloudRecordTransport).pendingEvent()
            XCTAssertEqual(pending?.id, fetched.id)
            executor.resumeAutomatically()
            await assetPause.resume()
            let optedOut = try await optOut.value
            XCTAssertEqual(optedOut.state, .off)
        } catch {
            optOut.cancel()
            executor.resumeAutomatically()
            await assetPause.resume()
            _ = await optOut.result
            throw error
        }

        let stillOnServer = await fixture.server.fullSnapshot(for: newRecord.id)
        XCTAssertNotNil(stillOnServer)
        let localAfter = try await fixture.peer.activeLibrary().checkedSnapshot(sortedBy: .manual)
        let copied = try XCTUnwrap(localAfter.snips.first(where: { $0.id == snip.id }))
        XCTAssertEqual(copied.attachments.map(\.id), original.attachments.map(\.id))
        for attachment in copied.attachments {
            let url = try XCTUnwrap(
                localAfter.attachmentURLs[attachment.id],
                "Opt-out left \(attachment.fileName) visible but unavailable in local-only mode"
            )
            XCTAssertNoThrow(try Data(contentsOf: url))
        }
    }

    func testOptOutCompletesWhenLocalEditRemovesAttachmentDuringDownload() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        _ = try await addAttachmentOnFirstClient(to: snip, from: fixture.peerURL, fixture: fixture)
        try await fixture.sync(fixture.peer)
        let library = try await fixture.peer.activeLibrary()
        let before = try await library.checkedSnapshot(sortedBy: .manual)
        let shared = try XCTUnwrap(before.snips.first(where: { $0.id == snip.id }))
        let kept = try XCTUnwrap(shared.attachments.first)
        let removed = try XCTUnwrap(shared.attachments.last)
        XCTAssertNotEqual(kept.id, removed.id)
        XCTAssertNil(before.attachmentURLs[removed.id])

        let pause = OptOutAssetPause()
        let mode = ICloudSyncModeCoordinator(
            persistence: fixture.peer, namespace: fixture.namespace,
            textZone: fixture.metadataZone, payloadZone: fixture.payloadZone,
            makeTransport: { OptOutAssetTransport(raw: fixture.transport(), pause: pause) }
        )
        let executor = OptOutStepExecutor()
        let optOut = Task(executorPreference: executor) {
            try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
        }
        do {
            try await executor.runUntil("opt-out requests the attachment to be removed") { pause.entered.withLock { $0 } }
            let editFinished = Mutex(false)
            let edit = Task {
                defer { editFinished.withLock { $0 = true } }
                return try await library.perform(.editAttachments(
                    snipID: snip.id, content: shared.content, edits: [.existing(attachmentID: kept.id)],
                    expectedUpdatedAt: shared.updatedAt, now: Date()
                ), sortedBy: .manual)
            }
            defer { edit.cancel() }
            try await waitForQueuedMutations(fixture.peer, count: 1) { editFinished.withLock { $0 } }
            guard editFinished.withLock({ $0 }) else {
                XCTFail("The local edit is waiting on the paused attachment download")
                throw CancellationError()
            }
            _ = try await edit.value
            executor.resumeAutomatically()
            await pause.resume()
            let optedOut = try await optOut.value
            XCTAssertEqual(optedOut.state, .off)
            XCTAssertNil(optedOut.attentionReason)
        } catch {
            optOut.cancel()
            executor.resumeAutomatically()
            await pause.resume()
            _ = await optOut.result
            throw error
        }
        let after = try await library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(after.snips.first(where: { $0.id == snip.id })?.attachments.map(\.id), [kept.id])
        let url = try XCTUnwrap(after.attachmentURLs[kept.id])
        XCTAssertNoThrow(try Data(contentsOf: url))
    }

    func testRetryableOptOutDownloadFailurePreservesSourceAndAttention() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        _ = try await addAttachmentOnFirstClient(to: snip, from: fixture.peerURL, fixture: fixture)
        try await fixture.sync(fixture.peer)
        try await fixture.peer.recordAttention(.terminalFetchFailure)
        let before = try await fixture.peer.snapshot()
        let pause = OptOutAssetPause()
        await pause.resume()
        let mode = ICloudSyncModeCoordinator(
            persistence: fixture.peer, namespace: fixture.namespace,
            textZone: fixture.metadataZone, payloadZone: fixture.payloadZone,
            makeTransport: {
                OptOutAssetTransport(raw: fixture.transport(), pause: pause, failure: .fetchFailed)
            }
        )

        do {
            _ = try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
            XCTFail("Expected the uncached attachment download to fail")
        } catch {
            XCTAssertEqual(error as? CloudTransportError, .fetchFailed)
        }
        let after = try await fixture.peer.snapshot()
        XCTAssertEqual(after.activeStore.id, before.activeStore.id)
        XCTAssertNil(after.transition)
        XCTAssertEqual(after.attentionReason, .terminalFetchFailure)
    }

    /// Sync refuses these stores, so turning it off is the way out.
    func testOptOutKeepsSnipsAndFilesWhenASyncTableRepeatsARow() async throws {
        for table in SyncTable.allCases {
            try await assertOptOutKeepsEverything(repeating: table, rowsDisagree: false)
        }
    }

    func testOptOutKeepsSnipsAndFilesWhenRepeatedRowsDisagree() async throws {
        try await assertOptOutKeepsEverything(repeating: .entity, rowsDisagree: true)
        try await assertOptOutKeepsEverything(repeating: .dormant, rowsDisagree: true)
    }

    func testOptOutKeepsSnipsAndFilesWhenASyncRowMissesAValue() async throws {
        let damages: [(SyncTable, String)] = [
            (.entity, "ZRECORDNAME"), (.entity, "ZACCEPTEDDATA"), (.dormant, "ZRECORDNAME"),
            (.cache, "ZRELATIVEPATH"), (.conflict, "ZKIND"), (.enrollment, "ZNAMESPACEKEY"),
        ]
        for (table, column) in damages {
            try await assertOptOutKeepsEverything("\(table) without \(column)") { snip, fixture in
                let storeURL = try await self.repeatRow(of: table, rowsDisagree: false, for: snip, fixture: fixture)
                try StoreSQL.removeLastRow(of: table.rawValue, on: storeURL)
                try StoreSQL.run([
                    "UPDATE \(table.rawValue) SET \(column) = NULL "
                        + "WHERE Z_PK = (SELECT MIN(Z_PK) FROM \(table.rawValue))"
                ], on: storeURL)
            }
        }
    }

    func testOptOutStopsWhenASnipWouldBeLeftOut() async throws {
        for column in ["ZCONTENT", "ZORIGIN"] {
            let root = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = try AttachmentReenableFixture(root: root)
            _ = try await fixture.publishInitialSnip()
            try await fixture.sync(fixture.peer)
            let before = try await fixture.peer.snapshot()
            let storeURL = await fixture.peer.storeFileURL(before.activeStore)
            try StoreSQL.run(["UPDATE ZSTOREDSNIPRECORD SET \(column) = NULL"], on: storeURL)
            let rows = try StoreDump.lines(storeURL)
            do {
                _ = try await fixture.mode(for: fixture.peer).optOut(.useCurrentCacheAfterStaleDataWarning)
                XCTFail("\(column): the copy would lose the snip")
            } catch {
                XCTAssertEqual(error as? SnipLibraryError, .invalidStore, "\(column): \(error)")
            }
            let after = try await fixture.peer.snapshot()
            XCTAssertEqual(after.activeStore, before.activeStore, column)
            XCTAssertNil(after.transition, column)
            XCTAssertEqual(try StoreDump.lines(storeURL), rows, column)
            print("Opt-out refused: \(column)")
        }
    }

    private func assertOptOutKeepsEverything(repeating table: SyncTable, rowsDisagree: Bool) async throws {
        try await assertOptOutKeepsEverything("\(table), rows disagree: \(rowsDisagree)") { snip, fixture in
            try await self.repeatRow(of: table, rowsDisagree: rowsDisagree, for: snip, fixture: fixture)
        }
    }

    private func assertOptOutKeepsEverything(
        _ name: String, damage: (Snip, AttachmentReenableFixture) async throws -> Void
    ) async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        _ = try await addAttachmentOnFirstClient(to: snip, from: fixture.peerURL, fixture: fixture)
        try await fixture.sync(fixture.peer)
        try await damage(snip, fixture)
        let before = try await fixture.peer.activeLibrary().checkedSnapshot(sortedBy: .manual)
        let attachments = try XCTUnwrap(before.snips.first?.attachments)
        XCTAssertEqual(attachments.count, 2, name)
        XCTAssertNil(before.attachmentURLs[attachments[1].id], "The second file must still need downloading")
        let contents = [try Data(contentsOf: fixture.initialURL), fixture.peerBytes]

        let optedOut = try await fixture.mode(for: fixture.peer).optOut(.useCurrentCacheAfterStaleDataWarning)

        XCTAssertEqual(optedOut.state, .off, name)
        let after = try await fixture.peer.activeLibrary().checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(after.snips.map(\.id), before.snips.map(\.id), name)
        XCTAssertEqual(after.snips.map(\.content), before.snips.map(\.content), name)
        XCTAssertEqual(after.snips.map { $0.attachments.map(\.id) }, before.snips.map { $0.attachments.map(\.id) }, name)
        XCTAssertEqual(after.lists.map(\.id), before.lists.map(\.id), name)
        for (attachment, bytes) in zip(attachments, contents) {
            let file = try XCTUnwrap(after.attachmentURLs[attachment.id], name)
            XCTAssertEqual(try Data(contentsOf: file), bytes, name)
        }
        let deletions = await fixture.server.acceptedDeletionCount()
        XCTAssertEqual(deletions, 0, name)

        // The new store has none of the damage, so sync works again.
        let reenabled = try await fixture.mode(for: fixture.peer).enableOrRetry()
        XCTAssertEqual(reenabled.state, .on, name)
        try await fixture.sync(fixture.peer)
        let synced = try await fixture.peer.activeLibrary().checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(synced.snips.map(\.id), [snip.id], "\(name): an unedited snip needs no extra copy")
        let kept = try XCTUnwrap(synced.snips.first)
        XCTAssertEqual(kept.content, snip.content, name)
        XCTAssertEqual(kept.attachments.count, 2, name)
        for (attachment, bytes) in zip(kept.attachments, contents) {
            let opened = try await fixture.openAttachment(attachment.id, on: fixture.peer)
            XCTAssertEqual(opened, bytes, name)
        }
        print("Opt-out checked: \(name)")
    }

    /// One copy is older and complete, so it must not stand in for the newer one.
    func testARevertedEditSurvivesAnOlderCopyBesideAnIncompleteRow() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        try await fixture.sync(fixture.peer)
        let table = SyncTable.entity.rawValue
        let row = "ZDOMAINID = x'\(snip.id.uuidString.replacingOccurrences(of: "-", with: ""))'"
        let storeURL = await fixture.peer.storeFileURL(try await fixture.peer.snapshot().activeStore)
        let columns = ["ZACCEPTEDDATA", "ZSHADOWDATA", "ZSYSTEMFIELDS"]
        let older = try columns.map { column in
            let value = try XCTUnwrap(StoreDump.strings(
                storeURL, "SELECT quote(\(column)) FROM \(table) WHERE \(row)").first)
            return "\(column) = \(value)"
        }
        try await edit(snip.id, to: "changed", on: fixture.peer)
        try await fixture.sync(fixture.peer)
        try StoreSQL.duplicateFirstRow(of: table, where: row, on: storeURL)
        try StoreSQL.run([
            "UPDATE \(table) SET \(older.joined(separator: ", ")) WHERE Z_PK = (SELECT MAX(Z_PK) FROM \(table))",
            "UPDATE \(table) SET ZLOCALREVISION = NULL "
                + "WHERE Z_PK = (SELECT MIN(Z_PK) FROM \(table) WHERE \(row))",
        ], on: storeURL)

        let mode = fixture.mode(for: fixture.peer)
        let off = try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
        XCTAssertEqual(off.state, .off)
        try await edit(snip.id, to: snip.content, on: fixture.peer)
        _ = try await mode.enableOrRetry()
        let synced = try await fixture.peer.activeLibrary().checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(synced.snips.map(\.content).sorted(), ["changed", snip.content])
    }

    /// Repeats a row in the peer's sync store, and returns the store's file.
    @discardableResult
    private func repeatRow(
        of table: SyncTable, rowsDisagree: Bool, for snip: Snip, fixture: AttachmentReenableFixture
    ) async throws -> URL {
        let source = try await fixture.peer.snapshot().activeStore
        let library = try await fixture.peer.libraryForTransition(storeID: source.id)
        let storeURL = await fixture.peer.storeFileURL(source)
        try await table.addRowIfEmpty(
            to: library, at: storeURL, namespaceKey: fixture.namespace.namespaceKey, snipID: snip.id)
        let domainID = snip.id.uuidString.replacingOccurrences(of: "-", with: "")
        try StoreSQL.duplicateFirstRow(
            of: table.rawValue, where: table == .entity ? "ZDOMAINID = x'\(domainID)'" : "1", on: storeURL)
        if rowsDisagree {
            let column = table == .entity ? "ZACCEPTEDDATA" : "ZPAYLOAD"
            try StoreSQL.run([
                "UPDATE \(table.rawValue) SET \(column) = x'7B' "
                    + "WHERE Z_PK = (SELECT MAX(Z_PK) FROM \(table.rawValue))"
            ], on: storeURL)
        }
        return storeURL
    }

    /// Without a known base, an edited snip can't be merged with the iCloud version, so both stay.
    func testTurningSyncOnAfterRepeatedRowsDisagreeKeepsOneExtraCopyOfAnEditedSnip() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        try await add("not edited", to: fixture.first.activeLibrary())
        try await fixture.sync(fixture.first)
        try await fixture.sync(fixture.peer)
        try await repeatRow(of: .entity, rowsDisagree: true, for: snip, fixture: fixture)
        let mode = fixture.mode(for: fixture.peer)
        let off = try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
        XCTAssertEqual(off.state, .off)
        _ = try await fixture.peer.activeLibrary().perform(.update(
            id: snip.id, content: "edited while off", attachmentURLs: nil,
            expectedUpdatedAt: nil, now: Date()
        ), sortedBy: .manual)

        let expected = ["edited while off", "not edited", "shared snip"]
        var ids: Set<UUID>?
        for round in 1...3 {
            let on = try await mode.enableOrRetry()
            XCTAssertEqual(on.state, .on, "round \(round)")
            try await fixture.sync(fixture.peer)
            let snips = try await fixture.peer.activeLibrary().checkedSnapshot(sortedBy: .manual).snips
            XCTAssertEqual(snips.map(\.content).sorted(), expected, "round \(round)")
            XCTAssertEqual(ids ?? Set(snips.map(\.id)), Set(snips.map(\.id)), "round \(round)")
            ids = Set(snips.map(\.id))
            for attachment in snips.flatMap(\.attachments) {
                let bytes = try await fixture.openAttachment(attachment.id, on: fixture.peer)
                XCTAssertEqual(bytes, try Data(contentsOf: fixture.initialURL), "round \(round)")
            }
            XCTAssertEqual(
                Set(snips.filter { !$0.attachments.isEmpty }.map(\.content)),
                ["edited while off", "shared snip"], "round \(round)")
            print("Extra copies checked: round \(round)")
            let off = try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
            XCTAssertEqual(off.state, .off, "round \(round)")
        }
        try await fixture.sync(fixture.first)
        let synced = try await fixture.first.activeLibrary().checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(synced.snips.map(\.content).sorted(), expected)
    }

    /// The base kept from the first time sync was off is older than the change synced since.
    func testARevertedEditSurvivesDamageTheSecondTimeSyncIsTurnedOff() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        let mode = fixture.mode(for: fixture.peer)
        _ = try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
        _ = try await mode.enableOrRetry()
        try await fixture.sync(fixture.peer)
        try await edit(snip.id, to: "changed", on: fixture.peer)
        try await fixture.sync(fixture.peer)

        try await repeatRow(of: .entity, rowsDisagree: true, for: snip, fixture: fixture)
        let off = try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
        XCTAssertEqual(off.state, .off)
        try await edit(snip.id, to: snip.content, on: fixture.peer)
        _ = try await mode.enableOrRetry()

        let synced = try await fixture.peer.activeLibrary().checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(synced.snips.map(\.content).sorted(), ["changed", snip.content])
    }

    func testAListRenamedWhileSyncIsOffSurvivesDamage() async throws {
        let missing = { (table: SyncTable, column: String, condition: String) in
            "UPDATE \(table.rawValue) SET \(column) = NULL WHERE \(condition)"
        }
        for damage in [
            "no damage", "another record", "an incomplete copy of another record", "the list",
            "a value of the list", "another table",
        ] {
            let root = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = try AttachmentReenableFixture(root: root)
            let snip = try await fixture.publishInitialSnip()
            let created = try await fixture.first.activeLibrary().perform(
                .createList(name: "Work", systemImage: "folder", color: nil), sortedBy: .manual)
            guard case .listCreated(let list) = created.outcome else { return XCTFail("No list") }
            try await fixture.sync(fixture.first)
            try await fixture.sync(fixture.peer)
            let listRow = "ZDOMAINID = x'\(list.id.uuidString.replacingOccurrences(of: "-", with: ""))'"
            let storeURL = await fixture.peer.storeFileURL(try await fixture.peer.snapshot().activeStore)
            let entity = SyncTable.entity.rawValue
            switch damage {
            case "no damage":
                break
            case "another record":
                try await repeatRow(of: .entity, rowsDisagree: true, for: snip, fixture: fixture)
            case "an incomplete copy of another record":
                try await repeatRow(of: .entity, rowsDisagree: false, for: snip, fixture: fixture)
                try StoreSQL.run([
                    missing(.entity, "ZLOCALREVISION", "Z_PK = (SELECT MAX(Z_PK) FROM \(entity))")
                ], on: storeURL)
            case "the list":
                try StoreSQL.duplicateFirstRow(of: entity, where: listRow, on: storeURL)
                try StoreSQL.run([
                    "UPDATE \(entity) SET ZACCEPTEDDATA = x'7B' WHERE Z_PK = (SELECT MAX(Z_PK) FROM \(entity))"
                ], on: storeURL)
            case "a value of the list":
                try StoreSQL.run([missing(.entity, "ZRECORDNAME", listRow)], on: storeURL)
            default:
                try StoreSQL.run([missing(.publication, "ZFILENAME", "1")], on: storeURL)
            }

            let mode = fixture.mode(for: fixture.peer)
            let off = try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
            XCTAssertEqual(off.state, .off, damage)
            _ = try await fixture.peer.activeLibrary().perform(
                .updateList(id: list.id, name: "Renamed", systemImage: "folder"), sortedBy: .manual)
            _ = try await mode.enableOrRetry()

            let library = try await fixture.peer.activeLibrary()
            let lists = try await library.checkedSnapshot(sortedBy: .manual).lists
            let store = try await fixture.peer.libraryForTransition(
                storeID: try await fixture.peer.snapshot().activeStore.id)
            let reviews = try await store.recoverySnapshot(
                in: SnipRecoveryScope(fixture.namespace.namespaceKey.rawValue)).pendingLists
            let shown = lists.first { $0.id == list.id }?.name
            if damage.hasSuffix("the list") {
                // Nothing says which name is newer, so the user chooses.
                XCTAssertEqual(shown, "Work", damage)
                XCTAssertEqual(reviews.map(\.recovered.name), ["Renamed"], damage)
            } else {
                XCTAssertEqual(shown, "Renamed", damage)
                XCTAssertEqual(reviews, [], damage)
            }
            print("List rename checked: \(damage)")
        }
    }

    /// A review can hold the only copy of an edit, so it must be settled before sync is turned off.
    func testAPendingReviewSurvivesDamageAndCanStillBeSettled() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        try await fixture.sync(fixture.peer)
        try await edit(snip.id, to: "from the first device", on: fixture.first)
        try await fixture.sync(fixture.first)
        try await edit(snip.id, to: "from the peer", on: fixture.peer)
        let fetch = CloudFullSyncCoordinator(
            store: try await fixture.cloudStore(for: fixture.peer), transport: fixture.transport())
        _ = try await fetch.fetchRemote()
        let active = try await fixture.peer.snapshot().activeStore
        let library = try await fixture.peer.libraryForTransition(storeID: active.id)
        let storeURL = await fixture.peer.storeFileURL(active)
        let scope = SnipRecoveryScope(fixture.namespace.namespaceKey.rawValue)
        let pending = try await library.recoverySnapshot(in: scope).pendingSnips
        XCTAssertEqual(pending.count, 1)
        let review = try XCTUnwrap(pending.first)
        let mode = fixture.mode(for: fixture.peer)

        let table = SyncTable.recovery.rawValue
        for column in ["ZID", "ZNAMESPACEKEY", "ZEVENTKEY"] {
            let row = "Z_PK = (SELECT MIN(Z_PK) FROM \(table) WHERE ZEVENTKEY LIKE '%\(review.id.uuidString.lowercased())')"
            let key = try XCTUnwrap(StoreDump.strings(storeURL, "SELECT Z_PK FROM \(table) WHERE \(row)").first)
            let value = try XCTUnwrap(StoreDump.strings(
                storeURL, "SELECT quote(\(column)) FROM \(table) WHERE Z_PK = \(key)").first)
            try StoreSQL.run(["UPDATE \(table) SET \(column) = NULL WHERE Z_PK = \(key)"], on: storeURL)
            let rows = try StoreDump.lines(storeURL)
            do {
                _ = try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
                XCTFail("\(column): the review would be lost")
            } catch { XCTAssertEqual(error as? SnipLibraryError, .invalidStore, "\(column): \(error)") }
            XCTAssertEqual(try StoreDump.lines(storeURL), rows, column)
            try StoreSQL.run(["UPDATE \(table) SET \(column) = \(value) WHERE Z_PK = \(key)"], on: storeURL)
            print("Hidden review kept: \(column)")
        }

        for damaged in [SyncTable.recovery, .conflict, .engine] {
            try await repeatRow(of: damaged, rowsDisagree: false, for: snip, fixture: fixture)
        }
        let repeated = try await library.recoverySnapshot(in: scope)
        XCTAssertEqual(repeated.pendingSnips, [review])
        for table in [SyncTable.recovery.rawValue, SyncTable.conflict.rawValue] {
            let lastCopy = "Z_PK = (SELECT MAX(Z_PK) FROM \(table))"
            let payload = try XCTUnwrap(StoreDump.strings(
                storeURL, "SELECT quote(ZPAYLOAD) FROM \(table) WHERE \(lastCopy)").first)
            try StoreSQL.run(["UPDATE \(table) SET ZPAYLOAD = x'7B' WHERE \(lastCopy)"], on: storeURL)
            do {
                _ = try await library.resolveRecovery(review.id, in: scope, choice: .keepBoth)
                XCTFail("\(table): copies that disagree can't be settled")
            } catch { XCTAssertEqual(error as? SnipLibraryError, .invalidStore, "\(table): \(error)") }
            try StoreSQL.run(["UPDATE \(table) SET ZPAYLOAD = \(payload) WHERE \(lastCopy)"], on: storeURL)
        }
        _ = try await library.resolveRecovery(review.id, in: scope, choice: .keepBoth)
        let settled = try await library.recoverySnapshot(in: scope)
        XCTAssertEqual(settled.needsAttentionCount, 0)
        XCTAssertEqual(settled.promotedSnips.count, 1)
        XCTAssertEqual(try StoreDump.strings(
            storeURL, "SELECT COUNT(*) FROM \(SyncTable.conflict.rawValue)"), ["0"])

        let off = try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
        XCTAssertEqual(off.state, .off)
        let kept = try await fixture.peer.activeLibrary().checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(kept.snips.map(\.content).sorted(), ["from the first device", "from the peer"])
    }

    private func edit(_ id: UUID, to content: String, on client: SwiftDataSyncModePersistence) async throws {
        _ = try await client.activeLibrary().perform(.update(
            id: id, content: content, attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()
        ), sortedBy: .manual)
    }

    func testOptOutStopsWhenADamagedRowsFileCannotBeDownloaded() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        _ = try await addAttachmentOnFirstClient(to: snip, from: fixture.peerURL, fixture: fixture)
        try await fixture.sync(fixture.peer)
        let shared = try await fixture.snip(snip.id, on: fixture.peer)
        let storeURL = try await repeatRow(of: .publication, rowsDisagree: false, for: snip, fixture: fixture)
        try StoreSQL.run(
            ["UPDATE \(SyncTable.publication.rawValue) SET ZPAYLOADRECORDNAME = 'missing'"], on: storeURL)
        let before = try await fixture.peer.snapshot()
        let rows = try StoreDump.lines(storeURL)

        do {
            _ = try await fixture.mode(for: fixture.peer).optOut(.useCurrentCacheAfterStaleDataWarning)
            XCTFail("A file that can't be downloaded must stop turning sync off")
        } catch {
            XCTAssertEqual(error as? CloudAttachmentStorageError, .missingPayload, "\(error)")
        }

        let after = try await fixture.peer.snapshot()
        XCTAssertEqual(after.activeStore, before.activeStore)
        XCTAssertNil(after.transition)
        XCTAssertEqual(try StoreDump.lines(storeURL), rows)
        let kept = try await fixture.snip(snip.id, on: fixture.peer)
        XCTAssertEqual(kept.attachments, shared.attachments)
    }

    private func addAttachmentOnFirstClient(
        to snip: Snip, from sourceURL: URL, fixture: AttachmentReenableFixture
    ) async throws -> CloudRecordSnapshot {
        let publisher = try await fixture.first.activeLibrary()
        let shared = try await fixture.snip(snip.id, on: fixture.first)
        let updated = try await publisher.perform(.editAttachments(
            snipID: snip.id, content: shared.content,
            edits: shared.attachments.map { .existing(attachmentID: $0.id) } + [.added(sourceURL: sourceURL)],
            expectedUpdatedAt: shared.updatedAt, now: Date()
        ), sortedBy: .manual)
        try await fixture.sync(fixture.first)
        let id = try XCTUnwrap(updated.snapshot.snips.first(where: { $0.id == snip.id })?.attachments.last?.id)
        let recordID = CloudRecordID(zone: fixture.metadataZone, name: "a-\(id.uuidString.lowercased())")
        let record = await fixture.server.fullSnapshot(for: recordID)
        return try XCTUnwrap(record)
    }

    func testFullReenableKeepsPeerDeletedUnchangedAttachmentDeleted() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let (snip, originalID) = try await fixture.publishThenDeleteOnPeer()

        try await fixture.reenableAndSyncBoth()

        let deletedRecord = await fixture.server.fullSnapshot(for: fixture.metadataRecordID(originalID))
        XCTAssertNil(deletedRecord)
        for client in [fixture.first, fixture.peer] {
            let attachments = try await fixture.snip(snip.id, on: client).attachments
            XCTAssertTrue(attachments.isEmpty)
        }
    }

    func testFullReenablePreservesEditedPeerDeletedAttachmentUnderNewID() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let (snip, originalID) = try await fixture.publishThenDeleteOnPeer()
        let local = try await fixture.first.activeLibrary()
        let localSnapshot = try await local.checkedSnapshot(sortedBy: .manual)
        let localFile = try XCTUnwrap(localSnapshot.attachmentURLs[originalID])
        let expectedBytes = Data(repeating: 0x52, count: try Data(contentsOf: fixture.initialURL).count)
        try expectedBytes.write(to: localFile, options: .atomic)
        let reopened = try SwiftDataSyncModePersistence(rootURL: fixture.firstRoot)

        try await fixture.reenableAndSyncBoth(first: reopened)

        let deletedRecord = await fixture.server.fullSnapshot(for: fixture.metadataRecordID(originalID))
        XCTAssertNil(deletedRecord)
        let attachments = try await fixture.snip(snip.id, on: reopened).attachments
        XCTAssertEqual(attachments.count, 1)
        let newID = try XCTUnwrap(attachments.first?.id)
        XCTAssertNotEqual(newID, originalID)
        let newRecord = await fixture.server.fullSnapshot(for: fixture.metadataRecordID(newID))
        XCTAssertNotNil(newRecord)
        for client in [reopened, fixture.peer] {
            let attachmentIDs = try await fixture.snip(snip.id, on: client).attachments.map(\.id)
            XCTAssertEqual(attachmentIDs, [newID])
            let actualBytes = try await fixture.openAttachment(newID, on: client)
            XCTAssertEqual(actualBytes, expectedBytes)
        }
    }

    func testFullReenablePreservesLocallyMovedPeerDeletedAttachmentUnderNewID() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let (original, attachmentID) = try await fixture.publishThenDeleteOnPeer()
        let local = try await fixture.first.activeLibrary()
        let added = try await local.perform(.add(
            content: "another snip", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
            attachmentURLs: [], requestID: UUID(), now: Date()
        ), sortedBy: .manual)
        let other = try XCTUnwrap(added.snapshot.snips.first(where: { $0.id != original.id }))
        let result = try await local.perform(.merge(ids: [original.id, other.id], now: Date()), sortedBy: .manual)
        let merged = try XCTUnwrap(result.snapshot.snips.first(where: { $0.id != original.id && $0.id != other.id }))
        XCTAssertEqual(merged.attachments.map(\.id), [attachmentID])

        try await fixture.reenableAndSyncBoth()

        let deletedRecord = await fixture.server.fullSnapshot(for: fixture.metadataRecordID(attachmentID))
        XCTAssertNil(deletedRecord)
        let moved = try await fixture.snip(merged.id, on: fixture.first).attachments
        XCTAssertEqual(moved.count, 1)
        let newID = try XCTUnwrap(moved.first?.id)
        XCTAssertNotEqual(newID, attachmentID)
        let expectedBytes = try Data(contentsOf: fixture.initialURL)
        for client in [fixture.first, fixture.peer] {
            let ids = try await fixture.snip(merged.id, on: client).attachments.map(\.id)
            XCTAssertEqual(ids, [newID])
            let bytes = try await fixture.openAttachment(newID, on: client)
            XCTAssertEqual(bytes, expectedBytes)
        }
    }

    /// Turning sync back on puts both versions in the library before the choice, sharing one file.
    func testKeepBothAfterTurningSyncBackOnGivesEachSnipItsOwnFile() async throws {
        for syncsBeforeChoice in [false, true] {
            let root = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = try AttachmentReenableFixture(root: root)
            let snip = try await fixture.publishInitialSnip()
            let bytes = try Data(contentsOf: fixture.initialURL)
            let optedOut = try await fixture.mode(for: fixture.first).optOut(.useCurrentCacheAfterStaleDataWarning)
            XCTAssertEqual(optedOut.state, .off)
            for (client, text) in [(fixture.first, "local text"), (fixture.peer, "peer text")] {
                let library = try await client.activeLibrary()
                let current = try await fixture.snip(snip.id, on: client)
                _ = try await library.perform(.update(
                    id: snip.id, content: text, attachmentURLs: nil,
                    expectedUpdatedAt: current.updatedAt, now: Date()
                ), sortedBy: .manual)
            }
            try await fixture.sync(fixture.peer)
            let status = try await fixture.mode(for: fixture.first).enableOrRetry()
            XCTAssertEqual(status.state, .needsAttention, "Two versions wait for a choice")
            if syncsBeforeChoice {
                try await fixture.sync(fixture.first)
                try await fixture.sync(fixture.peer)
            }

            let library = await (try await fixture.cloudStore(for: fixture.first)).library
            let scope = SnipRecoveryScope(fixture.namespace.namespaceKey.rawValue)
            let pending = try await library.recoverySnapshot(in: scope).pendingSnips
            let review = try XCTUnwrap(pending.first)
            let before = try await fixture.snip(review.id, on: fixture.first)
            XCTAssertEqual(before.attachments.map(\.id), snip.attachments.map(\.id))
            // The server can already name the second snip, and Keep Both then moves the file back.
            let fileID = try XCTUnwrap(snip.attachments.first?.id)
            let owner = try await fixture.serverOwner(of: fileID)
            XCTAssertEqual(owner, syncsBeforeChoice ? review.id : snip.id)
            _ = try await library.resolveRecovery(review.id, in: scope, choice: .keepBoth)
            for client in [fixture.first, fixture.peer, fixture.first] { try await fixture.sync(client) }

            let ownerAfterChoice = try await fixture.serverOwner(of: fileID)
            XCTAssertEqual(ownerAfterChoice, snip.id)
            for client in [fixture.first, fixture.peer] {
                let first = try await fixture.snip(snip.id, on: client)
                let second = try await fixture.snip(review.id, on: client)
                XCTAssertEqual(first.content, "peer text")
                XCTAssertEqual(second.content, "local text")
                XCTAssertEqual(first.attachments.map(\.id), snip.attachments.map(\.id))
                XCTAssertEqual(second.attachments.count, 1)
                XCTAssertNotEqual(second.attachments.map(\.id), first.attachments.map(\.id))
                for file in first.attachments + second.attachments {
                    let opened = try await fixture.openAttachment(file.id, on: client)
                    XCTAssertEqual(opened, bytes)
                }
            }

            // Deleting the first snip leaves the second one's file.
            _ = try await fixture.first.activeLibrary().perform(.delete(ids: [snip.id]), sortedBy: .manual)
            try await fixture.sync(fixture.first)
            try await fixture.sync(fixture.peer)
            for client in [fixture.first, fixture.peer] {
                let remaining = try await client.activeLibrary().checkedSnapshot(sortedBy: .manual).snips
                XCTAssertEqual(remaining.map(\.id), [review.id])
                let file = try XCTUnwrap(remaining.first?.attachments.first)
                let opened = try await fixture.openAttachment(file.id, on: client)
                XCTAssertEqual(opened, bytes)
            }
        }
    }

    func testFullReenableKeepsLocalAttachmentWhenDormantBundleHasNoDigest() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let (snip, originalID) = try await fixture.publishThenDeleteOnPeer()
        try await fixture.removeDormantAttachmentFields(["attachmentDigests"], for: snip.id)

        try await fixture.reenableAndSyncBoth()

        let republished = await fixture.server.fullSnapshot(for: fixture.metadataRecordID(originalID))
        XCTAssertNotNil(republished)
        let expectedBytes = try Data(contentsOf: fixture.initialURL)
        for client in [fixture.first, fixture.peer] {
            let attachmentIDs = try await fixture.snip(snip.id, on: client).attachments.map(\.id)
            XCTAssertEqual(attachmentIDs, [originalID])
            let actualBytes = try await fixture.openAttachment(originalID, on: client)
            XCTAssertEqual(actualBytes, expectedBytes)
        }
    }

    func testFullReenableKeepsAttachmentAddedByPeerWhileLocalOnly() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        let optedOut = try await fixture.mode(for: fixture.first).optOut(.useCurrentCacheAfterStaleDataWarning)
        XCTAssertEqual(optedOut.state, .off)
        let peerAttachment = try await fixture.addPeerAttachment(to: snip.id)

        let reenabled = try await fixture.mode(for: fixture.first).enableOrRetry()

        XCTAssertEqual(reenabled.state, .on)
        try await fixture.assertPeerAttachmentSurvivesSync(peerAttachment.id, with: snip)
    }

    func testFullReenablePropagatesLocalRemovalWithSavedAttachmentBaseline() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        let removed = try XCTUnwrap(snip.attachments.first)
        let optedOut = try await fixture.mode(for: fixture.first).optOut(.useCurrentCacheAfterStaleDataWarning)
        XCTAssertEqual(optedOut.state, .off)
        try await fixture.removeAttachments(from: snip.id)
        let peerAttachment = try await fixture.addPeerAttachment(to: snip.id)
        let reopened = try SwiftDataSyncModePersistence(rootURL: fixture.firstRoot)

        let reenabled = try await fixture.mode(for: reopened).enableOrRetry()

        XCTAssertEqual(reenabled.state, .on)
        let store = try await fixture.cloudStore(for: reopened)
        let pending = try await store.pendingChanges()
        let metadataID = CloudRecordID(zone: fixture.metadataZone, name: "a-\(removed.id.uuidString.lowercased())")
        let deletedIDs = pending.operations.compactMap { operation -> CloudRecordID? in
            guard case .delete(let id, _) = operation else { return nil }
            return id
        }
        XCTAssertEqual(deletedIDs, [metadataID])
        try await fixture.sync(reopened)
        try await fixture.sync(fixture.peer)
        let removedRecord = await fixture.server.fullSnapshot(for: metadataID)
        XCTAssertNil(removedRecord)
        for client in [reopened, fixture.peer] {
            let attachments = try await fixture.snip(snip.id, on: client).attachments
            XCTAssertEqual(attachments.map(\.id), [peerAttachment.id])
        }
    }

    func testFullReenableKeepsPeerAttachmentsWithoutSavedAttachmentBaseline() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try AttachmentReenableFixture(root: root)
        let snip = try await fixture.publishInitialSnip()
        let optedOut = try await fixture.mode(for: fixture.first).optOut(.useCurrentCacheAfterStaleDataWarning)
        XCTAssertEqual(optedOut.state, .off)
        try await fixture.removeDormantAttachmentFields(["attachmentIDs", "attachmentDigests"], for: snip.id)
        try await fixture.removeAttachments(from: snip.id)
        let peerAttachment = try await fixture.addPeerAttachment(to: snip.id)

        let reenabled = try await fixture.mode(for: fixture.first).enableOrRetry()

        XCTAssertEqual(reenabled.state, .on)
        try await fixture.assertPeerAttachmentSurvivesSync(peerAttachment.id, with: snip)
    }

    func testSecondDeviceCanEnableSyncWithAnUncachedRemoteAttachment() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = Data("attachment from the first device".utf8)
        let sourceURL = root.appendingPathComponent("attachment.txt")
        try bytes.write(to: sourceURL)
        let metadataZone = CloudZoneID(name: "metadata", ownerName: "owner")
        let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
        let namespace = CloudSyncNamespace(
            cloudScope: "private",
            accountLineage: "account",
            generation: UUID(),
            zones: [metadataZone, payloadZone]
        )
        let server = FakeCloudServer()
        let first = try SwiftDataSyncModePersistence(rootURL: root.appendingPathComponent("first"))
        let local = try await first.activeLibrary()
        let added = try await local.perform(
            .add(
                content: "saved on the first device",
                origin: .quickEntry,
                source: nil,
                listID: SnipList.inbox.id,
                attachmentURLs: [sourceURL],
                requestID: UUID(),
                now: .distantPast
            ),
            sortedBy: .manual
        )
        let snip = try XCTUnwrap(added.snapshot.snips.first)
        let attachment = try XCTUnwrap(snip.attachments.first)
        let firstCoordinator = ICloudSyncModeCoordinator(
            persistence: first,
            namespace: namespace,
            textZone: metadataZone,
            payloadZone: payloadZone,
            makeTransport: {
                FakeCloudRecordTransport(
                    server: server, namespace: namespace,
                    automaticallyFetchedZones: [metadataZone]
                )
            }
        )
        let firstEnabled = try await firstCoordinator.enableAndPublish(persistence: first, namespace: namespace, textZone: metadataZone, payloadZone: payloadZone, transport: FakeCloudRecordTransport(server: server, namespace: namespace, automaticallyFetchedZones: [metadataZone]))
        XCTAssertEqual(firstEnabled.state, .on)

        let second = try SwiftDataSyncModePersistence(
            rootURL: root.appendingPathComponent("second"),
            attachmentCacheRootURL: root.appendingPathComponent("second-cache")
        )
        let secondCoordinator = ICloudSyncModeCoordinator(
            persistence: second,
            namespace: namespace,
            textZone: metadataZone,
            payloadZone: payloadZone,
            makeTransport: {
                FakeCloudRecordTransport(
                    server: server, namespace: namespace,
                    automaticallyFetchedZones: [metadataZone]
                )
            }
        )

        let secondEnabled = try await secondCoordinator.enableOrRetry()

        XCTAssertEqual(secondEnabled.state, .on)
        let active = try await second.activeLibrary()
        let snapshot = try await active.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(snapshot.snips.map(\.id), [snip.id])
        XCTAssertEqual(snapshot.snips.first?.attachments.map(\.id), [attachment.id])
        let attachmentURL = try XCTUnwrap(snapshot.attachmentURLs[attachment.id])
        XCTAssertEqual(try Data(contentsOf: attachmentURL), bytes)
    }

    func testFullReenableUsesLocalAttachmentCopyWhenRemoteDownloadIsNotCached() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = Data("kept attachment".utf8)
        let sourceURL = root.appendingPathComponent("attachment.txt")
        try bytes.write(to: sourceURL)
        let persistence = try SwiftDataSyncModePersistence(
            rootURL: root,
            attachmentCacheRootURL: root.appendingPathComponent("Caches")
        )
        let local = try await persistence.activeLibrary()
        let added = try await local.perform(
            .add(
                content: "saved with attachment",
                origin: .quickEntry,
                source: nil,
                listID: SnipList.inbox.id,
                attachmentURLs: [sourceURL],
                requestID: UUID(),
                now: .distantPast
            ),
            sortedBy: .manual
        )
        let snip = try XCTUnwrap(added.snapshot.snips.first)
        let attachment = try XCTUnwrap(snip.attachments.first)
        let metadataZone = CloudZoneID(name: "metadata", ownerName: "owner")
        let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
        let namespace = CloudSyncNamespace(
            cloudScope: "private",
            accountLineage: "account",
            generation: UUID(),
            zones: [metadataZone, payloadZone]
        )
        let server = FakeCloudServer()
        let coordinator = ICloudSyncModeCoordinator(
            persistence: persistence,
            namespace: namespace,
            textZone: metadataZone,
            payloadZone: payloadZone,
            makeTransport: {
                FakeCloudRecordTransport(
                    server: server,
                    namespace: namespace,
                    automaticallyFetchedZones: [metadataZone]
                )
            }
        )
        let enabled = try await coordinator.enableAndPublish(persistence: persistence, namespace: namespace, textZone: metadataZone, payloadZone: payloadZone, transport: FakeCloudRecordTransport(server: server, namespace: namespace, automaticallyFetchedZones: [metadataZone]))
        XCTAssertEqual(enabled.state, .on)
        let optedOut = try await coordinator.optOut(.useCurrentCacheAfterStaleDataWarning)
        XCTAssertEqual(optedOut.state, .off)

        let reenabled = try await coordinator.enableOrRetry()

        XCTAssertEqual(reenabled.state, .on)
        let storage = try await persistence.snapshot()
        let active = try await persistence.libraryForTransition(storeID: storage.activeStore.id)
        let final = try await active.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(final.snips.map(\.id), [snip.id])
        XCTAssertEqual(final.snips.first?.content, "saved with attachment")
        XCTAssertEqual(final.snips.first?.attachments.map(\.id), [attachment.id])
        let downloads = CloudAttachmentTransferCoordinator(
            library: active,
            namespace: namespace,
            payloadZone: payloadZone,
            transport: FakeCloudRecordTransport(server: server, namespace: namespace),
            maximumCacheBytes: 1_048_576
        )
        let copiedURL = try await downloads.prepare(attachmentID: attachment.id, for: .open)
        XCTAssertEqual(try Data(contentsOf: copiedURL), bytes)
    }
}

private struct AttachmentReenableFixture {
    let firstRoot: URL
    let first: SwiftDataSyncModePersistence
    let peer: SwiftDataSyncModePersistence
    let metadataZone = CloudZoneID(name: "metadata", ownerName: "owner")
    let payloadZone = CloudZoneID(name: "payload", ownerName: "owner")
    let namespace: CloudSyncNamespace
    let server = FakeCloudServer()
    let peerBytes = Data("added by the peer".utf8)
    let initialURL: URL
    let peerURL: URL

    init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        firstRoot = root.appendingPathComponent("first")
        first = try SwiftDataSyncModePersistence(rootURL: firstRoot)
        peer = try SwiftDataSyncModePersistence(rootURL: root.appendingPathComponent("peer"))
        namespace = CloudSyncNamespace(
            cloudScope: "private", accountLineage: "account", generation: UUID(),
            zones: [metadataZone, payloadZone]
        )
        initialURL = root.appendingPathComponent("shared.txt")
        peerURL = root.appendingPathComponent("peer.txt")
        try Data("shared before opt-out".utf8).write(to: initialURL)
        try peerBytes.write(to: peerURL)
    }

    func transport() -> FakeCloudRecordTransport {
        FakeCloudRecordTransport(server: server, namespace: namespace, automaticallyFetchedZones: [metadataZone])
    }

    func mode(for client: SwiftDataSyncModePersistence) -> ICloudSyncModeCoordinator {
        ICloudSyncModeCoordinator(
            persistence: client, namespace: namespace, textZone: metadataZone, payloadZone: payloadZone,
            makeTransport: { self.transport() }
        )
    }

    func cloudStore(for client: SwiftDataSyncModePersistence) async throws -> CloudFullSyncPersistence {
        let storeID = try await client.snapshot().activeStore.id
        return CloudFullSyncPersistence(
            library: try await client.libraryForTransition(storeID: storeID), namespace: namespace,
            dataZone: metadataZone, payloadZone: payloadZone,
            activeMutation: try await client.activeCloudMutation(storeID: storeID)
        )
    }

    func sync(_ client: SwiftDataSyncModePersistence) async throws {
        let driver = CloudFullSyncCoordinator(store: try await cloudStore(for: client), transport: transport())
        let fetched = try await driver.fetchRemote()
        if let issue = fetched.issue, fetched.blocksOutbound { throw CloudSyncIssueError(issue) }
        let sent = try await driver.sendPendingUntilSettled()
        if let issue = sent.issue { throw CloudSyncIssueError(issue) }
        XCTAssertTrue(sent.settled)
    }

    func assertPeerAttachmentSurvivesSync(_ attachmentID: UUID, with original: Snip) async throws {
        let expectedAttachments = [attachmentID] + original.attachments.map(\.id)
        let store = try await cloudStore(for: first)
        let pending = try await store.pendingChanges()
        XCTAssertFalse(pending.operations.contains { if case .delete = $0 { true } else { false } })
        for case .save(let draft) in pending.operations where draft.recordType == CloudAttachmentRecordCodec.metadataRecordType {
            let metadata = try CloudAttachmentRecordCodec.metadata(
                from: draft, metadataZone: metadataZone, payloadZone: payloadZone
            )
            XCTAssertEqual(metadata.position, expectedAttachments.firstIndex(of: metadata.attachmentID))
        }
        try await sync(first)
        try await sync(peer)
        let deleteCount = await server.acceptedDeletionCount()
        XCTAssertEqual(deleteCount, 0)
        for client in [first, peer] {
            let attachments = try await snip(original.id, on: client).attachments
            XCTAssertEqual(attachments.map(\.id), expectedAttachments)
            let bytes = try await openAttachment(attachmentID, on: client)
            XCTAssertEqual(bytes, peerBytes)
        }
    }

    func snip(_ id: UUID, on client: SwiftDataSyncModePersistence) async throws -> Snip {
        let library = try await client.activeLibrary()
        let snapshot = try await library.checkedSnapshot(sortedBy: .manual)
        return try XCTUnwrap(snapshot.snips.first(where: { $0.id == id }))
    }

    func openAttachment(_ id: UUID, on client: SwiftDataSyncModePersistence) async throws -> Data {
        let store = try await cloudStore(for: client)
        let downloads = CloudAttachmentTransferCoordinator(
            library: await store.library, namespace: namespace, payloadZone: payloadZone,
            transport: transport(), maximumCacheBytes: 1_048_576
        )
        let url = try await downloads.prepare(attachmentID: id, for: .open)
        return try Data(contentsOf: url)
    }

    func publishInitialSnip() async throws -> Snip {
        let local = try await first.activeLibrary()
        let added = try await local.perform(.add(
            content: "shared snip", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
            attachmentURLs: [initialURL], requestID: UUID(), now: .distantPast
        ), sortedBy: .manual)
        let status = try await mode(for: first).enableOrRetry()
        XCTAssertEqual(status.state, .on)
        try await sync(first)
        let peerStatus = try await mode(for: peer).enableOrRetry()
        XCTAssertEqual(peerStatus.state, .on)
        return try XCTUnwrap(added.snapshot.snips.first)
    }

    func addPeerAttachment(to snipID: UUID) async throws -> SnipAttachment {
        let library = try await peer.activeLibrary()
        let snip = try await snip(snipID, on: peer)
        let edited = try await library.perform(.editAttachments(
            snipID: snipID, content: snip.content,
            edits: [.added(sourceURL: peerURL)] + snip.attachments.map { .existing(attachmentID: $0.id) },
            expectedUpdatedAt: snip.updatedAt, now: Date()
        ), sortedBy: .manual)
        try await sync(peer)
        return try XCTUnwrap(edited.snapshot.snips.first(where: { $0.id == snipID })?.attachments.first)
    }

    func removeAttachments(from snipID: UUID) async throws {
        let library = try await first.activeLibrary()
        let snip = try await snip(snipID, on: first)
        _ = try await library.perform(.editAttachments(
            snipID: snipID, content: snip.content, edits: [],
            expectedUpdatedAt: snip.updatedAt, now: Date()
        ), sortedBy: .manual)
    }

    func serverOwner(of attachmentID: UUID) async throws -> UUID {
        let stored = await server.fullSnapshot(for: metadataRecordID(attachmentID))
        let record = try XCTUnwrap(stored)
        return try CloudAttachmentRecordCodec.metadata(
            from: record, metadataZone: metadataZone, payloadZone: payloadZone
        ).snipID
    }

    func metadataRecordID(_ attachmentID: UUID) -> CloudRecordID {
        CloudRecordID(zone: metadataZone, name: "a-\(attachmentID.uuidString.lowercased())")
    }

    func publishThenDeleteOnPeer() async throws -> (Snip, UUID) {
        let snip = try await publishInitialSnip()
        let originalID = try XCTUnwrap(snip.attachments.first?.id)
        let recordID = metadataRecordID(originalID)
        let originalRecord = await server.fullSnapshot(for: recordID)
        XCTAssertNotNil(originalRecord)
        let optedOut = try await mode(for: first).optOut(.useCurrentCacheAfterStaleDataWarning)
        XCTAssertEqual(optedOut.state, .off)
        let peerLibrary = try await peer.activeLibrary()
        let peerSnip = try await self.snip(snip.id, on: peer)
        _ = try await peerLibrary.perform(.editAttachments(
            snipID: snip.id, content: peerSnip.content, edits: [],
            expectedUpdatedAt: peerSnip.updatedAt, now: Date()
        ), sortedBy: .manual)
        try await sync(peer)
        let deletedRecord = await server.fullSnapshot(for: recordID)
        XCTAssertNil(deletedRecord)
        return (snip, originalID)
    }

    func reenableAndSyncBoth(first reopened: SwiftDataSyncModePersistence? = nil) async throws {
        let client = reopened ?? first
        let status = try await mode(for: client).enableOrRetry()
        XCTAssertEqual(status.state, .on)
        try await sync(client)
        try await sync(peer)
    }

    func removeDormantAttachmentFields(_ keys: [String], for snipID: UUID) async throws {
        let storeID = try await first.snapshot().activeStore.id
        let library = try await first.libraryForTransition(storeID: storeID)
        let snapshot = try await library.transferSnapshot(revision: 0)
        let bundle = try CloudDormantAcceptedBaseBundle.decode(snapshot.opaqueSyncStatePayload)
        let reference = CloudEntityReference(kind: .snip, domainID: snipID)
        XCTAssertTrue(bundle.entries.contains { $0.reference == reference })
        let entries = try bundle.entries.map { entry in
            guard entry.reference == reference else { return entry }
            _ = try JSONDecoder().decode(CloudAcceptedEntityInput.self, from: entry.payload)
            let payload = try JSONSerialization.jsonObject(with: entry.payload)
            var fields = try XCTUnwrap(payload as? [String: Any])
            XCTAssertNotNil(fields["attachmentIDs"])
            for key in keys { fields.removeValue(forKey: key) }
            return CloudDormantAcceptedBaseBundle.Entry(
                namespaceKey: entry.namespaceKey, reference: entry.reference, identity: entry.identity,
                payload: try JSONSerialization.data(withJSONObject: fields)
            )
        }
        let legacy = try CloudDormantAcceptedBaseBundle(entries: entries).encoded()
        _ = try await library.mergeTransferSnapshot(
            snapshot.replacingOpaqueSyncStatePayload(legacy), transitionID: UUID(), expectedTargetDigest: nil
        )
    }
}

/// Lets a test step a task through specific suspension points.
private final class OptOutStepExecutor: TaskExecutor, Sendable {
    private struct State {
        var jobs: [UnownedJob] = []
        var automatic = false
    }

    private let state = Mutex(State())

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        let runAutomatically = state.withLock { state in
            if state.automatic { return true }
            state.jobs.append(unowned)
            return false
        }
        if runAutomatically { dispatch(unowned) }
    }

    func runUntil(_ step: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Failure.timedOut(step) }
            let job = state.withLock { $0.jobs.isEmpty ? nil : $0.jobs.removeFirst() }
            if let job {
                job.runSynchronously(on: asUnownedTaskExecutor())
            } else {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    func resumeAutomatically() {
        let jobs = state.withLock { state in
            state.automatic = true
            let jobs = state.jobs
            state.jobs = []
            return jobs
        }
        for job in jobs { dispatch(job) }
    }

    private func dispatch(_ job: UnownedJob) {
        DispatchQueue.global().async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }

    private enum Failure: Error { case timedOut(String) }
}

private actor OptOutAssetPause {
    nonisolated let entered = Mutex(false)
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    func hold() async {
        entered.withLock { $0 = true }
        if !released { await withCheckedContinuation { waiter = $0 } }
    }

    func resume() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private struct OptOutAssetTransport: CloudRecordTransport {
    let raw: FakeCloudRecordTransport
    let pause: OptOutAssetPause
    var failure: CloudTransportError? = nil

    func start(state: CloudEngineStateEnvelope?) async throws { try await raw.start(state: state) }
    func fetch(scope: CloudFetchScope) async throws -> CloudFetchedBatch { try await raw.fetch(scope: scope) }
    func send(_ batch: CloudOutboundBatch) async throws -> CloudSentBatch { try await raw.send(batch) }
    func confirmApplied(_ batchID: UUID) async throws { try await raw.confirmApplied(batchID) }
    func fetchRecord(_ id: CloudRecordID, fields: Set<String>) async throws -> CloudRecordSnapshot? {
        try await raw.fetchRecord(id, fields: fields)
    }

    func fetchAsset(
        _ id: CloudRecordID, field: String, destination: CloudAssetDestination
    ) async throws -> CloudAssetReceipt? {
        await pause.hold()
        if let failure { throw failure }
        return try await raw.fetchAsset(id, field: field, destination: destination)
    }
}
