import SnipSnapCore
@testable import SnipSnapPersistence
@testable import SnipSnapCloud
import XCTest

extension ICloudSyncModeCoordinatorTests {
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
