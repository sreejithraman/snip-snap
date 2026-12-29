import Foundation
import SnipSnapCore
import SnipSnapTestSupport
@testable import SnipSnapPersistence
@testable import SnipSnapCloud
import XCTest

/// Changing sync mode deletes the old store only after the new one is shown to hold its library.
final class SyncModeStoreVerificationTests: XCTestCase {
    private static let snips = "ZSTOREDSNIPRECORD"

    // MARK: Relaunch after the swap

    func testRelaunchKeepsTheOldStoreUntilADamagedNewStoreReadsAgain() async throws {
        let change = try await swappedChange()
        defer { change.remove() }
        try StoreSQL.duplicateFirstRow(of: Self.snips, on: change.newStoreURL)

        for _ in 0..<2 {
            let reopened = try SwiftDataSyncModePersistence(rootURL: change.root)
            let pending = try await reopened.snapshot()
            XCTAssertEqual(pending.transition?.phase, .swapped)
            XCTAssertEqual(pending.attentionReason, .storageFailure)
            try await assertOldStoreReads(change)
        }

        try StoreSQL.removeLastRow(of: Self.snips, on: change.newStoreURL)
        try await assertRelaunchFinishes(change)
    }

    func testRelaunchKeepsTheOldStoreWhenTheNewStoreIsMissing() async throws {
        let change = try await swappedChange()
        defer { change.remove() }
        try FileManager.default.removeItem(at: change.newStoreURL.deletingLastPathComponent())

        for _ in 0..<2 {
            let reopened = try SwiftDataSyncModePersistence(rootURL: change.root)
            // The app may open the active store, which makes an empty one in its place.
            _ = try? await reopened.activeLibrary()
            try await reopened.cleanupRetiredStores()
            try await assertOldStoreReads(change)
        }
    }

    func testRelaunchKeepsTheOldStoreWhenTheNewStoreLostTheMerge() async throws {
        let change = try await swappedChange()
        defer { change.remove() }
        try replaceWithEmptyStore(change)

        let reopened = try SwiftDataSyncModePersistence(rootURL: change.root)

        let pending = try await reopened.snapshot()
        XCTAssertEqual(pending.transition?.phase, .swapped)
        try await assertOldStoreReads(change)
    }

    func testRelaunchKeepsTheOldStoreWhenTheNewStoreLostAnAttachment() async throws {
        let change = try await swappedChange(withAttachment: true)
        defer { change.remove() }
        try FileManager.default.removeItem(
            at: SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: change.newStoreURL))

        _ = try SwiftDataSyncModePersistence(rootURL: change.root)

        try await assertOldStoreReads(change)
    }

    func testRelaunchFinishesWhenADownloadedAttachmentWasEvicted() async throws {
        let change = try await swappedChange(withAttachment: true)
        defer { change.remove() }
        try StoreSQL.run(
            ["UPDATE ZSTOREDATTACHMENTRECORD SET ZRELATIVEPATH = 'CloudDownloads/digest/Files/record/payload'"],
            on: change.newStoreURL)
        try FileManager.default.removeItem(
            at: SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: change.newStoreURL))
        try await assertRelaunchFinishes(change)
    }

    func testRelaunchFinishesAHealthyChange() async throws {
        let change = try await swappedChange(withAttachment: true)
        defer { change.remove() }
        try await assertRelaunchFinishes(change)
    }

    // MARK: Changes left by older builds

    func testRelaunchFinishesAHealthyChangeFromAnOlderBuild() async throws {
        let change = try await swappedChange()
        defer { change.remove() }
        try makeOlder(change)
        try await assertRelaunchFinishes(change)
    }

    func testRelaunchFinishesAnOlderChangeWhoseSnipWasThenDeleted() async throws {
        let change = try await swappedChange()
        defer { change.remove() }
        let library = try await change.persistence.activeLibrary()
        let snip = try await library.checkedSnapshot(sortedBy: .manual).snips[0]
        _ = try await library.perform(.delete(ids: [snip.id]), sortedBy: .manual)
        try makeOlder(change)
        try await assertRelaunchFinishes(change, contents: [])
    }

    func testRelaunchFinishesAnOlderChangeWhoseLibraryWasThenEdited() async throws {
        let change = try await swappedChange()
        defer { change.remove() }
        let library = try await change.persistence.activeLibrary()
        let snip = try await library.checkedSnapshot(sortedBy: .manual).snips[0]
        _ = try await library.perform(
            .update(id: snip.id, content: "Edited", attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()),
            sortedBy: .manual)
        try await add("Added", to: library)
        try makeOlder(change)
        try await assertRelaunchFinishes(change, contents: ["Added", "Edited"])
    }

    /// With no snips in the old library, a list deleted since the swap looks like a lost merge.
    func testRelaunchFinishesAnOlderListOnlyChangeButKeepsTheOldStore() async throws {
        let change = try await swappedChange(listOnly: true)
        defer { change.remove() }
        let library = try await change.persistence.activeLibrary()
        let lists = try await library.checkedSnapshot(sortedBy: .manual).lists
        let list = try XCTUnwrap(lists.first { $0.id != SnipList.inboxID })
        _ = try await library.perform(.deleteList(id: list.id), sortedBy: .manual)
        try makeOlder(change)

        for _ in 0..<2 {
            let reopened = try SwiftDataSyncModePersistence(rootURL: change.root)
            try await reopened.cleanupRetiredStores()
            let finished = try await reopened.snapshot()
            XCTAssertEqual(finished.activeStore.id, change.transition.candidateStoreID)
            XCTAssertNil(finished.transition)
            XCTAssertNil(finished.attentionReason)
            let old = try await SwiftDataSnipLibrary(storeURL: change.oldStoreURL)
                .checkedSnapshot(sortedBy: .manual)
            XCTAssertTrue(old.lists.contains { $0.id == list.id })
        }
    }

    func testRelaunchKeepsTheOldStoreWhenAnOlderChangeLostTheMerge() async throws {
        let change = try await swappedChange()
        defer { change.remove() }
        try replaceWithEmptyStore(change)
        try makeOlder(change)

        let reopened = try SwiftDataSyncModePersistence(rootURL: change.root)

        let pending = try await reopened.snapshot()
        XCTAssertEqual(pending.transition?.phase, .swapped)
        try await assertOldStoreReads(change)
    }

    // MARK: Without a relaunch

    func testASwapRefusesADamagedNewStoreAndKeepsTheOldOneActive() async throws {
        let change = try await mergedChange()
        defer { change.remove() }
        try StoreSQL.duplicateFirstRow(of: Self.snips, on: change.newStoreURL)

        do {
            try await change.swap()
            XCTFail("The swap must refuse a store it can't read.")
        } catch {}

        let after = try await change.persistence.snapshot()
        XCTAssertEqual(after.activeStore.id, change.transition.sourceStoreID)
        try await assertOldStoreReads(change)
    }

    func testAFinishKeepsTheOldStoreUntilADamagedNewStoreReadsAgain() async throws {
        let change = try await swappedChange()
        defer { change.remove() }
        try StoreSQL.duplicateFirstRow(of: Self.snips, on: change.newStoreURL)

        do {
            try await change.persistence.finishTransition()
            XCTFail("The change must stay pending.")
        } catch {}
        try await change.persistence.cleanupRetiredStores()
        let pending = try await change.persistence.snapshot()
        XCTAssertEqual(pending.transition?.phase, .swapped)
        XCTAssertEqual(pending.attentionReason, .storageFailure)
        try await assertOldStoreReads(change)

        try StoreSQL.removeLastRow(of: Self.snips, on: change.newStoreURL)
        try await change.persistence.finishTransition()
        try await change.persistence.cleanupRetiredStores()
        let finished = try await change.persistence.snapshot()
        XCTAssertNil(finished.transition)
        XCTAssertNil(finished.attentionReason)
        XCTAssertFalse(FileManager.default.fileExists(atPath: change.oldStoreURL.path))
    }

    func testAnAccountChangeKeepsTheOldStoreWhileTheNewOneLacksTheMerge() async throws {
        let change = try await swappedChange()
        defer { change.remove() }
        try replaceWithEmptyStore(change)

        _ = try? await change.persistence.keepCloudCacheLocally(
            storeID: change.transition.candidateStoreID, namespace: Self.binding, reason: .accountChanged)
        try? await change.persistence.cleanupRetiredStores()
        _ = try SwiftDataSyncModePersistence(rootURL: change.root)

        try await assertOldStoreReads(change)
    }

    func testAFailedReadOfTheOldStoreCancelsTheChangeAndKeepsItsWarning() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let failure = ReadFailureInjector()
        let persistence = try SwiftDataSyncModePersistence(rootURL: root, readHook: failure.check)
        let library = try await persistence.activeLibrary()
        try await add("Kept", to: library)
        let sourceID = try await persistence.snapshot().activeStore.id
        let coordinator = self.coordinator(on: persistence) {
            guard failure.shouldFail == false else { return }
            failure.shouldFail = true
            _ = try? await library.checkedSnapshot(sortedBy: .manual)
            failure.shouldFail = false
        }

        do {
            _ = try await coordinator.enableOrRetry()
            XCTFail("The failed read must cancel the change.")
        } catch {}

        let cancelled = try await persistence.snapshot()
        XCTAssertEqual(cancelled.activeStore.id, sourceID)
        XCTAssertNil(cancelled.transition)
        XCTAssertEqual(cancelled.attentionReason, .storeReadFailed)
        let read = try await library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(read.snips.map(\.content), ["Kept"])
        let healthy = try await persistence.snapshot()
        XCTAssertNil(healthy.attentionReason)
        let retried = try await self.coordinator(on: persistence).enableOrRetry()
        XCTAssertEqual(retried.state, .on)
    }

    func testAReadThatRecoversBeforeTheSwapLetsTheChangeFinish() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let failure = ReadFailureInjector()
        let persistence = try SwiftDataSyncModePersistence(rootURL: root, readHook: failure.check)
        let library = try await persistence.activeLibrary()
        try await add("Kept", to: library)

        let status = try await coordinator(on: persistence) {
            failure.shouldFail = true
            _ = try? await library.checkedSnapshot(sortedBy: .manual)
            failure.shouldFail = false
            _ = try await library.checkedSnapshot(sortedBy: .manual)
        }.enableOrRetry()

        XCTAssertEqual(status.state, .on)
        let stores = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("stores").path)
        XCTAssertEqual(stores.count, 1)
    }

    // MARK: Fixtures

    private struct Change {
        let root: URL
        let persistence: SwiftDataSyncModePersistence
        let transition: SyncModeTransition
        let sourceRevision: UInt64
        let oldStoreURL: URL
        let newStoreURL: URL

        func swap() async throws {
            try await persistence.swapPointer(transitionID: transition.id, sourceRevision: sourceRevision)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private static let namespace = CloudSyncNamespace(
        cloudScope: "private", accountLineage: "account",
        generation: UUID(uuidString: "99999999-9999-9999-9999-999999999999")!,
        zones: [CloudZoneID(name: "metadata", ownerName: "owner")]
    )
    private static let binding = ICloudSyncNamespaceBinding(
        scope: "private", accountLineage: "account", generation: namespace.generation,
        zones: [ICloudSyncZoneBinding(name: "metadata", ownerName: "owner")]
    )

    private func mergedChange(withAttachment: Bool = false, listOnly: Bool = false) async throws -> Change {
        let root = temporaryRoot()
        let persistence = try SwiftDataSyncModePersistence(rootURL: root)
        var files: [URL] = []
        if withAttachment {
            let file = root.appendingPathComponent("notes.txt")
            try Data("attachment".utf8).write(to: file)
            files = [file]
        }
        let library = try await persistence.activeLibrary()
        if listOnly {
            _ = try await library.perform(.createList(name: "Trip", systemImage: "airplane"), sortedBy: .manual)
        } else {
            try await add("Kept", attachments: files, to: library)
        }
        let transition = try await persistence.beginTransition(to: .iCloudSync, namespace: Self.binding)
        let source = try await persistence.sourceSnapshot(for: transition)
        _ = try await persistence.mergeCandidate(source, for: transition)
        try await persistence.markCandidateMerged(transitionID: transition.id)
        func url(_ id: UUID) throws -> URL {
            try LegacySyncModeFixture.storeDirectory(storeID: id, inSyncModeRoot: root)
                .appendingPathComponent("snips.store")
        }
        return Change(
            root: root, persistence: persistence, transition: transition, sourceRevision: source.revision,
            oldStoreURL: try url(transition.sourceStoreID), newStoreURL: try url(transition.candidateStoreID)
        )
    }

    /// A change that stopped right after the new store became active.
    private func swappedChange(withAttachment: Bool = false, listOnly: Bool = false) async throws -> Change {
        let change = try await mergedChange(withAttachment: withAttachment, listOnly: listOnly)
        try await change.swap()
        return change
    }

    private func replaceWithEmptyStore(_ change: Change) throws {
        try FileManager.default.removeItem(at: change.newStoreURL.deletingLastPathComponent())
        _ = try SwiftDataSnipLibrary(storeURL: change.newStoreURL)
    }

    /// Leaves what older builds did: another name for the phase, and no record of the change itself.
    private func makeOlder(_ change: Change) throws {
        let manifestURL = change.root.appendingPathComponent("activation.json")
        var manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var transition = try XCTUnwrap(manifest["transition"] as? [String: Any])
        transition["phase"] = "pointerSwapped"
        manifest["transition"] = transition
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL, options: .atomic)
        let id = change.transition.id.uuidString.replacingOccurrences(of: "-", with: "")
        try StoreSQL.run(["DELETE FROM ZSTOREDREQUESTRECORD WHERE ZID = x'\(id)'"], on: change.newStoreURL)
    }

    private func assertOldStoreReads(
        _ change: Change, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        guard FileManager.default.fileExists(atPath: change.oldStoreURL.path) else {
            return XCTFail("The old store was deleted.", file: file, line: line)
        }
        let old = try await SwiftDataSnipLibrary(storeURL: change.oldStoreURL).checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(old.snips.map(\.content), ["Kept"], file: file, line: line)
        XCTAssertEqual(
            old.attachmentURLs.count, old.snips.flatMap(\.attachments).count, file: file, line: line)
    }

    private func assertRelaunchFinishes(
        _ change: Change, contents: [String] = ["Kept"], file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let reopened = try SwiftDataSyncModePersistence(rootURL: change.root)
        let finished = try await reopened.snapshot()
        XCTAssertEqual(finished.activeStore.id, change.transition.candidateStoreID, file: file, line: line)
        XCTAssertNil(finished.transition, file: file, line: line)
        XCTAssertNil(finished.attentionReason, file: file, line: line)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: change.oldStoreURL.path), file: file, line: line)
        let read = try await reopened.activeLibrary().checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(read.snips.map(\.content).sorted(), contents, file: file, line: line)
    }

    private func coordinator(
        on persistence: SwiftDataSyncModePersistence,
        beforeSwap: @escaping @Sendable () async throws -> Void = {}
    ) -> ICloudSyncModeCoordinator {
        let server = FakeCloudServer()
        return ICloudSyncModeCoordinator(
            persistence: persistence, namespace: Self.namespace, textZone: Self.namespace.zones.first!,
            makeTransport: { FakeCloudRecordTransport(server: server, namespace: Self.namespace) },
            checkSetupCollection: beforeSwap
        )
    }

    private func add(_ text: String, attachments: [URL] = [], to library: any SnipLibrary) async throws {
        _ = try await library.perform(
            .add(content: text, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
                 attachmentURLs: attachments, requestID: UUID(), now: Date()),
            sortedBy: .manual)
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncModeStoreVerificationTests-\(UUID().uuidString)")
    }
}
