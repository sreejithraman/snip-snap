import Darwin
import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

final class ClipboardHistoryTests: XCTestCase {
    func testIdenticalEntryMergePreservesCompleteState() {
        var entry = text("keep", time: 10, pinned: 11)
        entry.sourceApplication = "Editor"
        entry.sourceDeviceName = "Mac"
        entry.ownedFiles = [ClipboardOwnedFile(name: "note.txt", relativePath: "note.txt", byteCount: 4)]
        entry.duplicateIDs = [UUID()]
        entry.hasBeenShared = true
        let original = ClipboardHistoryState(entries: [entry],
            tombstones: [UUID(): Date(timeIntervalSince1970: 1)],
            retentionTombstones: [UUID(): Date(timeIntervalSince1970: 2)])
        var merged = original

        merged.merge(original)
        merged.merge(original)

        XCTAssertEqual(merged, original)
    }

    func testEqualTimestampConflictsKeepStableWinnerInEitherMergeDirection() {
        var first = text("a")
        first.sourceApplication = "Alpha"
        var differentPayload = text("z", id: first.id)
        differentPayload.sourceApplication = "Alpha"
        var differentMetadata = first
        differentMetadata.sourceApplication = "Zulu"

        for winner in [differentPayload, differentMetadata] {
            let original = ClipboardHistoryState(entries: [first])
            let expected = ClipboardHistoryState(entries: [winner])
            var forward = original
            var reverse = expected

            forward.merge(expected)
            reverse.merge(original)
            forward.merge(original)
            reverse.merge(expected)

            XCTAssertEqual(forward, expected)
            XCTAssertEqual(reverse, expected)
        }
    }

    func testUnpinnedOwnedFilesCountAgainstHistoryBudget() {
        let entries = (0..<4).map { index in
            var entry = text("file-\(index)")
            entry.ownedFiles = [ClipboardOwnedFile(name: "file", relativePath: "file", byteCount: 30 * 1024 * 1024)]
            entry.hasBeenShared = true
            return entry
        }
        XCTAssertEqual(ClipboardHistoryState(entries: entries).entries.count, 3)
    }

    func testRestoredOfflinePinCanBeUnpinnedAfterClear() {
        let entry = text("reuse", time: 1)
        var offline = ClipboardHistoryState(entries: [entry])
        offline.setPinned(true, id: entry.id, at: Date(timeIntervalSince1970: 2))
        var active = ClipboardHistoryState(entries: [entry])
        active.clearUnpinned(at: Date(timeIntervalSince1970: 3))
        let cleared = active
        active.merge(offline)
        active.setPinned(false, id: entry.id, at: Date(timeIntervalSince1970: 4))
        active.merge(cleared)
        active.merge(offline)
        XCTAssertEqual(active.entries.map(\.id), [entry.id])
        XCTAssertFalse(active.entries[0].isPinned)
    }

    func testTrimmedUnpinSurvivesReplayButAnotherOfflinePinSurvivesCleanup() throws {
        let pin = text("old", time: 1, pinned: 2)
        let other = text("new", time: 3)
        let stale = ClipboardHistoryState(entries: [pin, other])
        var unpinned = stale
        unpinned.setPinned(false, id: pin.id, at: Date(timeIntervalSince1970: 5))
        XCTAssertTrue(unpinned.limitUnpinned(to: 1, at: Date(timeIntervalSince1970: 6)))
        let saved = try JSONEncoder().encode(unpinned)
        var reloaded = try JSONDecoder().decode(ClipboardHistoryState.self, from: saved)
        reloaded.merge(stale)
        XCTAssertEqual(reloaded.entries, [other])
        var offline = stale
        offline.merge(unpinned)
        XCTAssertEqual(offline, reloaded)

        // This pin was made independently after the pin the user removed.
        var later = pin
        later.modifiedAt = Date(timeIntervalSince1970: 4)
        later.pinnedAt = later.modifiedAt
        reloaded.merge(ClipboardHistoryState(entries: [later]))
        XCTAssertEqual(reloaded.entries.map(\.id), [pin.id, other.id])
        XCTAssertEqual(reloaded.entries.first?.pinnedAt, later.pinnedAt)
    }

    func testUnpinOnOneDeviceDoesNotRemoveAnIndependentPinWhenDuplicatesMerge() throws {
        let low = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let high = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        for (a, b) in [(low, high), (high, low)] {
            var withdrawn = ClipboardHistoryState(entries: [text("same", id: a, time: 1, pinned: 2)])
            withdrawn.setPinned(false, id: a, at: Date(timeIntervalSince1970: 3))
            let pin = text("same", id: b, time: 1, pinned: 1)
            let independent = ClipboardHistoryState(entries: [pin])
            var forward = withdrawn
            var reverse = independent
            forward.merge(independent)
            reverse.merge(withdrawn)
            XCTAssertEqual(forward, reverse)
            XCTAssertEqual(forward.entries.first?.pinnedAt, pin.pinnedAt)
            let data = try JSONEncoder().encode(forward)
            var reloaded = try JSONDecoder().decode(ClipboardHistoryState.self, from: data)
            XCTAssertEqual(reloaded.entries.first?.pinnedAt, pin.pinnedAt)
            reloaded.merge(withdrawn)
            reloaded.merge(independent)
            reloaded.clearUnpinned(at: Date(timeIntervalSince1970: 4))
            XCTAssertEqual(reloaded, forward)
            reloaded.setPinned(false, id: low, at: Date(timeIntervalSince1970: 5))
            reloaded.clearUnpinned(at: Date(timeIntervalSince1970: 6))
            reloaded.merge(independent)
            XCTAssertTrue(reloaded.entries.isEmpty)
        }
    }

    func testRepinningWithASlowerClockSurvivesReloadAndReplayedUnpin() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipboardHistoryStore(url: directory.appendingPathComponent("history.json"))
        let fast = text("keep", time: 60, pinned: 75)
        let slow = Date(timeIntervalSince1970: 10)
        try await store.insert(fast)
        let unpinned = try await store.setPinned(false, id: fast.id, at: slow)
        try await store.setPinned(true, id: fast.id, at: slow)
        var loaded = try await store.load()
        loaded.merge(unpinned)
        loaded.clearUnpinned()
        let newPin = try XCTUnwrap(loaded.entries.first?.pinnedAt)
        XCTAssertGreaterThan(newPin, try XCTUnwrap(fast.pinnedAt))
    }

    func testDeleteAliasRemovesCanonicalEntryAndStaleCopies() {
        let first = text("same")
        let second = text("same")
        let third = text("same")
        var state = ClipboardHistoryState(entries: [first, second, third])
        let canonical = state.entries[0]
        state.delete(id: canonical.duplicateIDs[0])
        XCTAssertTrue(state.entries.isEmpty)
        state.merge(ClipboardHistoryState(entries: [first, second, third]))
        XCTAssertTrue(state.entries.isEmpty)
    }

    func testRemovedFilesArePrunedButQuarantineKeepsItsBytes() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ClipboardFileStore(rootURL: directory.appendingPathComponent("ClipboardFiles"))
        let store = ClipboardHistoryStore(url: directory.appendingPathComponent("clipboard.json"))
        let file = ClipboardOwnedFile(id: UUID(), name: "sample.txt", relativePath: "sample.txt")
        try files.importOwnedFile(file, data: Data("sample".utf8))
        var clip = text("file"); clip.ownedFiles = [file]
        try await store.insert(clip)
        try await store.clearUnpinned()
        XCTAssertFalse(FileManager.default.fileExists(atPath: try files.url(for: file).path))
        try files.importOwnedFile(file, data: Data("sample".utf8))
        clip = text("quarantined"); clip.ownedFiles = [file]
        try await store.insert(clip)
        let state = try await store.load()
        try JSONEncoder().encode(state).write(to: directory.appendingPathComponent("clipboard-quarantine-test.json"))
        try await store.delete(id: clip.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try files.url(for: file).path))
    }

    func testChangedSaveWithoutDroppedOwnedFilesDoesNotReadSetAsideHistory() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipboardHistoryStore(url: directory.appendingPathComponent("clipboard.json"))
        let clip = try entry("keep", owningImported: "keep.txt", in: store.files)
        try await store.insert(clip.entry)
        let backup = directory.appendingPathComponent("clipboard-quarantine-test.json")
        try Data(contentsOf: store.url).write(to: backup)
        let oldAccessTime = timeval(tv_sec: 1, tv_usec: 0)
        let modificationTime = timeval(tv_sec: time(nil), tv_usec: 0)
        XCTAssertEqual(utimes(backup.path, [oldAccessTime, modificationTime]), 0)

        try await store.setPinned(true, id: clip.entry.id)

        var metadata = stat()
        XCTAssertEqual(lstat(backup.path, &metadata), 0)
        XCTAssertEqual(metadata.st_atimespec.tv_sec, oldAccessTime.tv_sec)
        let saved = try await store.load()
        XCTAssertEqual(saved.entries.first?.isPinned, true)
        XCTAssertEqual(saved.entries.first?.ownedFiles, clip.entry.ownedFiles)
    }

    func testDroppingOwnedFilesPrunesOnlyFilesAbsentFromSetAsideHistory() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipboardHistoryStore(url: directory.appendingPathComponent("clipboard.json"))
        let retained = try entry("retained", owningImported: "retained.txt", in: store.files)
        let dropped = try entry("dropped", owningImported: "dropped.txt", in: store.files)
        try await store.insert(retained.entry)
        let backup = directory.appendingPathComponent("clipboard-quarantine-test.json")
        try Data(contentsOf: store.url).write(to: backup)
        try await store.insert(dropped.entry)

        try await store.clearUnpinned()

        XCTAssertEqual(try Data(contentsOf: retained.url), Data("retained".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dropped.url.path))
    }

    func testOfflinePinsSurviveAutomaticTrimAndClearButNotExplicitDelete() {
        let old = text("old", time: 1)
        var offline = ClipboardHistoryState(entries: [old])
        offline.setPinned(true, id: old.id)
        var active = ClipboardHistoryState(entries: [old] + (0..<110).map { text("new-\($0)", time: Double($0 + 2)) })
        active.clearUnpinned()
        active.merge(offline)
        XCTAssertEqual(active.entries.map(\.id), [old.id])
        active.delete(id: old.id)
        active.merge(offline)
        XCTAssertTrue(active.entries.isEmpty)
    }

    func testConcurrentPinTogglesUseOneStoreTransactionEach() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipboardHistoryStore(url: directory.appendingPathComponent("clipboard.json"))
        let clip = text("toggle")
        try await store.insert(clip)
        async let first = store.togglePinned(id: clip.id)
        async let second = store.togglePinned(id: clip.id)
        _ = try await (first, second)
        let result = try await store.load()
        XCTAssertFalse(result.entries[0].isPinned)
    }

    func testSetAsideCopiesTheHistoryBesideItAndEmptiesIt() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipboardHistoryStore(url: directory.appendingPathComponent("clipboard.json"))
        try await store.insert(text("set aside"))
        let before = try Data(contentsOf: store.url)

        try await store.setAside()

        let copies = try setAsideCopies(in: directory)
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(copies.first)), before)
        let after = try await store.load()
        XCTAssertTrue(after.entries.isEmpty)

        let emptyDirectory = try root()
        defer { try? FileManager.default.removeItem(at: emptyDirectory) }
        try await ClipboardHistoryStore(url: emptyDirectory.appendingPathComponent("clipboard.json")).setAside()
        XCTAssertEqual(try setAsideCopies(in: emptyDirectory), [])
    }

    func testAFailedImportKeepsTheUnreadableFileItWouldReplace() throws {
        struct Interrupted: Error {}
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ClipboardFileStore(rootURL: directory)
        let file = ClipboardOwnedFile(name: "note.txt", relativePath: "dir/note.txt")
        try files.importOwnedFile(file, data: Data("old".utf8))
        let url = try files.url(for: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)

        XCTAssertThrowsError(try files.importOwnedFile(file, data: Data("new".utf8), beforeReplacing: { throw Interrupted() }))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), Data("old".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["dir"])

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        try files.importOwnedFile(file, data: Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: url), Data("new".utf8))
    }

    func testRemovedFilesArePrunedAfterUnreadableHistoryIsSetAside() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ClipboardFileStore(rootURL: directory.appendingPathComponent("ClipboardFiles"))
        let store = ClipboardHistoryStore(url: directory.appendingPathComponent("clipboard.json"), fileStore: files)
        try Data("not json".utf8).write(to: store.url)
        try await store.setAside()
        XCTAssertEqual(try setAsideCopies(in: directory).count, 1)

        let h = try entry("h", owningImported: "dir/h.txt", in: files)
        try await store.insert(h.entry)
        try await store.delete(id: h.entry.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: h.url.path))
    }

    func testUndecodableSetAsideHistoryKeepsTheFilesItNames() async throws {
        let encodings: [(name: String, formatting: JSONEncoder.OutputFormatting)] = [
            ("escaped slashes", .sortedKeys),
            ("raw slashes", [.sortedKeys, .withoutEscapingSlashes]),
        ]
        for encoding in encodings {
            let directory = try root()
            defer { try? FileManager.default.removeItem(at: directory) }
            let files = ClipboardFileStore(rootURL: directory.appendingPathComponent("ClipboardFiles"))
            let store = ClipboardHistoryStore(url: directory.appendingPathComponent("clipboard.json"), fileStore: files)
            try writeUndecodableSetAsideHistory(owning: "dir/f.txt", in: directory, outputFormatting: encoding.formatting)
            let f = try entry("f", owningImported: "dir/f.txt", in: files)
            let h = try entry("h", owningImported: "dir/h.txt", in: files)
            try await store.insert(f.entry)
            try await store.insert(h.entry)

            try await store.clearUnpinned()

            XCTAssertTrue(FileManager.default.fileExists(atPath: f.url.path), encoding.name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.url.path), encoding.name)
        }
    }

    func testUndecodableSetAsideHistoryKeepsNoFileItDoesNotName() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ClipboardFileStore(rootURL: directory.appendingPathComponent("ClipboardFiles"))
        let store = ClipboardHistoryStore(url: directory.appendingPathComponent("clipboard.json"), fileStore: files)
        try writeUndecodableSetAsideHistory(owning: "other/f.txt", in: directory)
        let f = try entry("f", owningImported: "dir/f.txt", in: files)
        let h = try entry("h", owningImported: "dir/h.txt", in: files)
        try await store.insert(f.entry)
        try await store.insert(h.entry)

        try await store.clearUnpinned()

        XCTAssertFalse(FileManager.default.fileExists(atPath: f.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.url.path))
    }

    func testSetAsideHistoryThatCannotBeReadStopsPruning() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ClipboardFileStore(rootURL: directory.appendingPathComponent("ClipboardFiles"))
        let store = ClipboardHistoryStore(url: directory.appendingPathComponent("clipboard.json"), fileStore: files)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("clipboard-quarantine-folder.json"), withIntermediateDirectories: false)
        let h = try entry("h", owningImported: "dir/h.txt", in: files)
        try await store.insert(h.entry)

        try await store.delete(id: h.entry.id)

        XCTAssertTrue(FileManager.default.fileExists(atPath: h.url.path))
    }

    /// Resolves the file's URL while it exists, so the later existence check doesn't depend on
    /// how a path with removed folders resolves.
    private func entry(_ value: String, owningImported relativePath: String, in files: ClipboardFileStore) throws -> (entry: ClipboardEntry, url: URL) {
        let file = ClipboardOwnedFile(name: URL(fileURLWithPath: relativePath).lastPathComponent, relativePath: relativePath)
        try files.importOwnedFile(file, data: Data(value.utf8))
        var entry = text(value); entry.ownedFiles = [file]
        return try (entry, files.url(for: file))
    }

    private func writeUndecodableSetAsideHistory(owning relativePath: String, in directory: URL,
                                                 outputFormatting: JSONEncoder.OutputFormatting = .sortedKeys) throws {
        var entry = text("set aside")
        entry.ownedFiles = [ClipboardOwnedFile(name: URL(fileURLWithPath: relativePath).lastPathComponent, relativePath: relativePath)]
        let encoder = JSONEncoder(); encoder.outputFormatting = outputFormatting
        let copy = try encoder.encode(ClipboardHistoryState(entries: [entry])).dropLast()
        try copy.write(to: directory.appendingPathComponent("clipboard-quarantine-\(UUID().uuidString).json"))
    }

    private func setAsideCopies(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("clipboard-quarantine-") }
    }

    private func text(_ value: String, id: UUID = UUID(), time: Double = 10, pinned: Double? = nil) -> ClipboardEntry {
        ClipboardEntry(id: id, capturedAt: Date(timeIntervalSince1970: time), items: [
            ClipboardPayloadItem(representations: [ClipboardRepresentation(type: "public.utf8-plain-text", data: Data(value.utf8))])
        ], pinnedAt: pinned.map { Date(timeIntervalSince1970: $0) })
    }
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
    func testPinsSurviveLimitAndClearAndCopyKeepsPinOrder() {
        let pinned = text("keep", time: 1, pinned: 2)
        var state = ClipboardHistoryState(entries: [pinned] + (0..<130).map { text("\($0)", time: Double($0 + 10)) })
        XCTAssertEqual(state.entries.count, 101)
        XCTAssertEqual(state.entries.first?.id, pinned.id)
        state.insert(text("keep", time: 500))
        XCTAssertEqual(state.entries.first?.pinnedAt, pinned.pinnedAt)
        XCTAssertEqual(state.entries.first?.id, pinned.id)
        state.clearUnpinned(at: Date(timeIntervalSince1970: 600))
        XCTAssertEqual(state.entries.map(\.id), [pinned.id])
        XCTAssertEqual(state.retentionTombstones.count, 130)
        state.delete(id: pinned.id)
        XCTAssertTrue(state.entries.isEmpty)
    }
    func testMergeConvergesAndDeletingDuplicateDoesNotResurrect() {
        let first = text("same", id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, time: 1)
        let second = text("same", id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, time: 2, pinned: 2)
        var a = ClipboardHistoryState(entries: [first]); var b = ClipboardHistoryState(entries: [second])
        a.merge(b); b.merge(ClipboardHistoryState(entries: [first]))
        XCTAssertEqual(a, b); XCTAssertEqual(a.entries.count, 1)
        XCTAssertEqual(a.entries.first?.id, first.id); XCTAssertTrue(a.entries.first!.isPinned)
        a.delete(id: first.id, at: Date(timeIntervalSince1970: 5))
        a.merge(ClipboardHistoryState(entries: [second]))
        XCTAssertTrue(a.entries.isEmpty)
        a.insert(text("same", time: 10))
        XCTAssertEqual(a.entries.count, 1)
    }
    func testUnpinSurvivesReplayedDuplicateAndTrimStaysDeleted() {
        let first = text("same", time: 1, pinned: 1)
        let duplicate = text("same", time: 2, pinned: 2)
        var state = ClipboardHistoryState(entries: [first, duplicate])
        let canonical = state.entries[0].id
        state.setPinned(false, id: canonical, at: Date(timeIntervalSince1970: 100))
        state.merge(ClipboardHistoryState(entries: [first, duplicate]))
        XCTAssertFalse(state.entries[0].isPinned)
        let oldest = text("expired", time: 0)
        var trimmed = ClipboardHistoryState(entries: [oldest] + (0..<100).map { text("\($0)", time: Double($0 + 1)) })
        XCTAssertNotNil(trimmed.retentionTombstones[oldest.id])
        trimmed.clearUnpinned()
        trimmed.merge(ClipboardHistoryState(entries: [oldest]))
        XCTAssertTrue(trimmed.entries.isEmpty)
    }
    func testDeletionWinsOfflinePinAndRepeatedMerge() {
        let entry = text("old")
        var deleted = ClipboardHistoryState(entries: [entry]); deleted.delete(id: entry.id)
        var offline = ClipboardHistoryState(entries: [entry]); offline.setPinned(true, id: entry.id, at: .distantFuture)
        deleted.merge(offline); deleted.merge(offline)
        XCTAssertTrue(deleted.entries.isEmpty)
    }
    func testPinByteExemptionAndUnpinnedBounds() {
        let pin = text(String(repeating: "a", count: 100), pinned: 5)
        let state = ClipboardHistoryState.trimmed([text("12345", time: 4), text("123456", time: 3), pin], maximumEntryBytes: 5, maximumHistoryBytes: 5, maximumCount: 1)
        XCTAssertEqual(state.count, 2); XCTAssertEqual(state.last?.id, pin.id)
    }
    func testFingerprintCacheUpdatesOnPayloadMutationAndSurvivesRoundTrip() throws {
        var entry = text("before")
        let before = entry.fingerprint
        entry.items[0].representations[0] = ClipboardRepresentation(type: "public.utf8-plain-text", data: Data("after".utf8))
        XCTAssertNotEqual(entry.fingerprint, before)
        XCTAssertEqual(entry.fingerprint, text("after").fingerprint)
        let decoded = try JSONDecoder().decode(ClipboardEntry.self, from: JSONEncoder().encode(entry))
        XCTAssertEqual(decoded.fingerprint, entry.fingerprint)
        entry.payloadFingerprint = before
        entry.items = text("sanitized").items
        XCTAssertEqual(entry.fingerprint, before)
        let shared = try JSONDecoder().decode(ClipboardEntry.self, from: JSONEncoder().encode(entry))
        XCTAssertEqual(shared.fingerprint, before)
        entry.payloadFingerprint = nil
        XCTAssertEqual(entry.fingerprint, text("sanitized").fingerprint)
    }
    func testImageRepresentationsRecognizeSharedImageTypesAndPreferPNGThenTIFF() {
        for type in ["public.jpeg", "public.heic", "com.compuserve.gif", "org.webmproject.webp"] {
            let representation = ClipboardRepresentation(type: type, data: Data([1]))
            let entry = ClipboardEntry(items: [ClipboardPayloadItem(representations: [representation])])
            XCTAssertEqual(entry.imageRepresentations, [representation], type)
            XCTAssertEqual(entry.standaloneImageRepresentations, [representation], type)
        }
        let representations = ["public.heic", "public.jpeg", "public.tiff", "public.png"].map { ClipboardRepresentation(type: $0, data: Data([1])) }
        let entry = ClipboardEntry(items: [ClipboardPayloadItem(representations: representations)])
        XCTAssertEqual(entry.imageRepresentations.first?.type, "public.png")
        let withoutPNG = ClipboardEntry(items: [ClipboardPayloadItem(representations: Array(representations.dropLast()))])
        XCTAssertEqual(withoutPNG.imageRepresentations.first?.type, "public.tiff")
    }
    func testTrimKeepsInputPrefixSkipsOversizedAndStillKeepsLaterPins() {
        let oversized = text("123456789", time: 1)
        let newest = text("123456", time: 2)
        let next = text("1234", time: 3)
        let older = text("12", time: 4)
        let pin = text("pinned", time: 5, pinned: 5)
        let result = ClipboardHistoryState.trimmed([oversized, newest, next, older, pin], maximumEntryBytes: 8, maximumHistoryBytes: 8, maximumCount: 4)
        XCTAssertEqual(result.map(\.id), [newest.id, pin.id])
    }
    /// v0.5.0-beta.47 and earlier wrote a bare array with ISO-8601 dates. No tagged build since
    /// does, so such a file is refused: loading throws, and no write replaces it.
    func testBareArrayHistoryIsRefusedAndNeverOverwritten() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = Data("""
        [{"id":"\(UUID().uuidString)","capturedAt":"2026-01-01T00:00:00Z","sourceApplication":"Editor","items":[{"representations":[{"type":"public.rtf","data":"YWJj"}]}],"plainText":"formatted text"}]
        """.utf8)
        let url = directory.appendingPathComponent("clipboard.json")
        try legacy.write(to: url)
        let store = ClipboardHistoryStore(url: url)

        await XCTAssertThrowsErrorAsync { _ = try await store.load() }
        await XCTAssertThrowsErrorAsync { _ = try await store.insert(self.text("new copy")) }
        await XCTAssertThrowsErrorAsync { _ = try await store.merge(ClipboardHistoryState(entries: [self.text("remote")])) }
        await XCTAssertThrowsErrorAsync { _ = try await store.clearUnpinned() }

        XCTAssertEqual(try Data(contentsOf: url), legacy)
    }

    private func XCTAssertThrowsErrorAsync(
        _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await body()
            XCTFail("Expected an error", file: file, line: line)
        } catch {}
    }
    func testPersistencePreservesRapidPinUnpinAndSharedFileEligibility() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipboardHistoryStore(url: directory.appendingPathComponent("clipboard.json"))
        let entry = text("rapid")
        try await store.insert(entry)
        let pinned = try await store.setPinned(true, id: entry.id, at: Date(timeIntervalSince1970: 100.1))
        let unpinned = try await store.setPinned(false, id: entry.id, at: Date(timeIntervalSince1970: 100.2))
        XCTAssertGreaterThan(unpinned.entries[0].modifiedAt, pinned.entries[0].modifiedAt)
        let merged = try await store.merge(pinned)
        XCTAssertFalse(merged.entries[0].isPinned)
        var file = ClipboardEntry(items: [ClipboardPayloadItem(representations: [ClipboardRepresentation(type: "public.file-url", data: Data("file:///original.txt".utf8))])],
            ownedFiles: [ClipboardOwnedFile(name: "original.txt", relativePath: "original.txt")])
        XCTAssertFalse(file.isSyncEligible)
        file.hasBeenShared = true
        XCTAssertTrue(file.isSyncEligible)
    }
    func testPinCopiesFilesAndMissingSourceLeavesHistoryUnpinned() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.txt"); try Data("keep".utf8).write(to: source)
        let entry = ClipboardEntry(items: [ClipboardPayloadItem(representations: [ClipboardRepresentation(type: "public.file-url", data: Data(source.absoluteString.utf8))])])
        let files = ClipboardFileStore(rootURL: directory.appendingPathComponent("files"))
        let store = ClipboardHistoryStore(url: directory.appendingPathComponent("clipboard.json"), fileStore: files)
        try await store.insert(entry)
        let pinned = try await store.setPinned(true, id: entry.id).entries[0]
        try FileManager.default.removeItem(at: source)
        XCTAssertEqual(try Data(contentsOf: files.resolvedFileURLs(for: pinned)[0]), Data("keep".utf8))
        XCTAssertTrue(pinned.isSyncEligible)
        var missing = entry; missing.items[0].representations = [ClipboardRepresentation(type: "public.file-url", data: Data(directory.appendingPathComponent("missing.txt").absoluteString.utf8))]
        missing = ClipboardEntry(items: missing.items)
        try await store.insert(missing)
        do { _ = try await store.setPinned(true, id: missing.id); XCTFail("Pin should fail") } catch { }
        let loaded = try await store.load()
        XCTAssertFalse(loaded.entries.first { $0.id == missing.id }!.isPinned)
    }
    func testOversizeSparseFileRejectsPinBeforeCopy() throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("large.dat")
        FileManager.default.createFile(atPath: source.path, contents: nil)
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(ClipboardHistoryState.entryByteLimit + 1)); try handle.close()
        let entry = ClipboardEntry(items: [ClipboardPayloadItem(representations: [ClipboardRepresentation(type: "public.file-url", data: Data(source.absoluteString.utf8))])])
        let files = ClipboardFileStore(rootURL: directory.appendingPathComponent("files"))
        XCTAssertThrowsError(try files.preserveFiles(of: entry))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.rootURL.path))
    }
    func testDeleteLosingAliasPropagatesToCanonical() {
        let first = text("same"); let duplicate = text("same")
        var merged = ClipboardHistoryState(entries: [first, duplicate])
        let canonical = merged.entries[0].id
        let losing = first.id == canonical ? duplicate : first
        var offline = ClipboardHistoryState(entries: [losing]); offline.delete(id: losing.id)
        merged.merge(offline)
        XCTAssertNotNil(merged.tombstones[canonical])
        merged.merge(ClipboardHistoryState(entries: [first, duplicate]))
        XCTAssertTrue(merged.entries.isEmpty)
    }
    func testPartialFilePreservationLeavesNoCopiesAndRejectsTraversal() throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("ok.txt"); try Data("x".utf8).write(to: source)
        let files = ClipboardFileStore(rootURL: directory.appendingPathComponent("files"))
        let entry = ClipboardEntry(items: [source, directory.appendingPathComponent("missing")].map { ClipboardPayloadItem(representations: [ClipboardRepresentation(type: "public.file-url", data: Data($0.absoluteString.utf8))]) })
        XCTAssertThrowsError(try files.preserveFiles(of: entry))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.rootURL.path))
        XCTAssertThrowsError(try files.importOwnedFile(ClipboardOwnedFile(name: "escape", relativePath: "../escape"), data: Data()))
    }
    func testRevisionChangesWithEveryWriteAndOnlyThen() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("clipboard.json")
        let store = ClipboardHistoryStore(url: url)
        let missing = await store.revision
        XCTAssertNil(missing)

        let saved = try await store.insert(text("one"))
        let (loaded, first) = try await store.loadWithRevision()
        XCTAssertNotNil(first)
        try await store.save(saved)
        let (reloaded, unchanged) = try await store.loadWithRevision()
        XCTAssertEqual(loaded, reloaded)
        XCTAssertEqual(first, unchanged)

        let bytes = try Data(contentsOf: url)
        let modified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        let replaced = await store.revision
        XCTAssertNotEqual(replaced, first)

        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: bytes)
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        let rewritten = await store.revision
        XCTAssertNotEqual(rewritten, replaced)
    }
}
