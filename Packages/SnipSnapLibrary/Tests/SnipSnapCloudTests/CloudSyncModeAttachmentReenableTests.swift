import SnipSnapCore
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
        let backgroundExecutor = OptOutStepExecutor()
        let optOut = Task(executorPreference: executor) {
            try await mode.optOut(.useCurrentCacheAfterStaleDataWarning)
        }
        var backgroundBlocked = false
        do {
            try await executor.runUntil("opt-out requests uncached bytes") { assetPause.entered.withLock { $0 } }
            let fetched = CloudFetchedBatch(
                id: UUID(), items: [.record(newRecord)],
                zoneEvents: [.fetched(fixture.metadataZone)], engineState: nil
            )
            await transport.setPending(.fetched(fetched))
            let backgroundFinished = Mutex(false)
            let background = Task(executorPreference: backgroundExecutor) {
                defer { backgroundFinished.withLock { $0 = true } }
                return try await automaticSync.processAutomaticChanges()
            }
            defer {
                background.cancel()
                backgroundExecutor.resumeAutomatically()
            }
            let admissionObserved = Mutex(false)
            let admission = Task {
                defer { admissionObserved.withLock { $0 = true } }
                try await waitForQueuedMutations(fixture.peer, count: 1) { backgroundFinished.withLock { $0 } }
            }
            defer { admission.cancel() }
            try await backgroundExecutor.runUntil("background fetch attempts admission") { admissionObserved.withLock { $0 } }
            try await admission.value
            await assetPause.resume()

            // With the old ordering the fetch takes a turn after promotion.
            // Let it finish before opt-out can copy the source.
            try await executor.runUntil("background can complete") {
                backgroundExecutor.hasJobs || backgroundFinished.withLock { $0 }
            }
            try await backgroundExecutor.runUntil("background fetch finishes") { backgroundFinished.withLock { $0 } }
            do {
                _ = try await background.value
            } catch SyncModePersistenceError.transitionInProgress {
                backgroundBlocked = true
                let pending = await (transport as any CloudRecordTransport).pendingEvent()
                XCTAssertEqual(pending?.id, fetched.id)
            }
            executor.resumeAutomatically()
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
        XCTAssertTrue(Set(original.attachments.map(\.id)).isSubset(of: Set(copied.attachments.map(\.id))))
        for attachment in copied.attachments {
            let url = try XCTUnwrap(
                localAfter.attachmentURLs[attachment.id],
                "Opt-out left \(attachment.fileName) visible but unavailable in local-only mode"
            )
            XCTAssertNoThrow(try Data(contentsOf: url))
        }
        XCTAssertTrue(backgroundBlocked, "The fetched batch must wait for another sync opportunity")
        XCTAssertEqual(copied.attachments.map(\.id), original.attachments.map(\.id))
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
        try await fixture.useLegacyDormantBundle(for: snip.id)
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

    func useLegacyDormantBundle(for snipID: UUID) async throws {
        let storeID = try await first.snapshot().activeStore.id
        let library = try await first.libraryForTransition(storeID: storeID)
        let snapshot = try await library.transferSnapshot(revision: 0)
        let bundle = try CloudDormantAcceptedBaseBundle.decode(snapshot.opaqueSyncStatePayload)
        XCTAssertTrue(bundle.entries.contains { $0.reference.kind == .snip && $0.reference.domainID == snipID })
        let entries = try bundle.entries.map { entry in
            let input = try JSONDecoder().decode(CloudAcceptedEntityInput.self, from: entry.payload)
            return CloudDormantAcceptedBaseBundle.Entry(
                namespaceKey: entry.namespaceKey, reference: entry.reference, identity: entry.identity,
                payload: try JSONEncoder().encode(input)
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

    var hasJobs: Bool { state.withLock { !$0.jobs.isEmpty } }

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
