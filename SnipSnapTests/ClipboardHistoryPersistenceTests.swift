import AppKit
import SnipSnapCore
import XCTest
@testable import SnipSnap
@testable import SnipSnapPersistence

extension ClipboardHistoryTests {
    func testHistoryPersistsTheLatestClipboardSnapshot() async throws {
        let context = try makeContext()
        writeText("First", to: context.pasteboard)
        context.history.poll()
        writeText("Second", to: context.pasteboard)
        context.history.poll()

        await context.history.flushPersistence()

        let state = try await ClipboardHistoryStore(url: context.storeURL).load()
        XCTAssertEqual(state.entries.map(\.text), ["Second", "First"])
    }

    func testInitialHistoryLoadKeepsNewerCapturedEntries() async throws {
        let context = try makeContext(persistedEntries: [clipboardEntry("Persisted")])
        writeText("Copied during launch", to: context.pasteboard)

        context.history.poll()
        await context.history.waitForInitialLoad()

        XCTAssertEqual(
            context.history.entries.map(\.text),
            ["Copied during launch", "Persisted"]
        )
    }

    func testHistoryReportsPersistenceFailure() async throws {
        let context = try makeContext()
        try Data("not a directory".utf8).write(
            to: context.storeURL.deletingLastPathComponent(),
            options: .atomic
        )
        writeText("Keep this in memory", to: context.pasteboard)

        context.history.poll()
        await context.history.flushPersistence()

        XCTAssertEqual(context.history.entries.map(\.text), ["Keep this in memory"])
        XCTAssertNotNil(context.history.persistenceError)
    }

    func testPinnedHistorySurvivesTrimmingClearAndRelaunch() async throws {
        let context = try makeContext()
        writeText("Keep pinned", to: context.pasteboard)
        context.history.poll()
        let id = try XCTUnwrap(context.history.entries.first?.id)
        await context.history.togglePinned(id: id)
        let pinnedAt = try XCTUnwrap(context.history.entry(id: id)?.pinnedAt)

        for index in 0..<(ClipboardHistoryState.limit + 5) {
            writeText("Entry \(index)", to: context.pasteboard)
            context.history.poll()
        }
        await context.history.flushPersistence()
        XCTAssertEqual(context.history.entries.count, ClipboardHistoryState.limit + 1)
        XCTAssertEqual(context.history.entries.first?.id, id)

        context.history.clear()
        await context.history.flushPersistence()
        XCTAssertEqual(context.history.entries.map(\.id), [id])

        let reopened = ClipboardHistory(pasteboard: context.pasteboard,
            defaults: context.defaults, storeURL: context.storeURL)
        await reopened.waitForInitialLoad()
        XCTAssertEqual(reopened.entries.map(\.id), [id])
        XCTAssertEqual(reopened.entries.first?.pinnedAt, pinnedAt)
    }

    func testCopyingPinnedHistoryDoesNotChangePinOrder() async throws {
        let context = try makeContext()
        writeText("First pin", to: context.pasteboard)
        context.history.poll()
        let firstID = try XCTUnwrap(context.history.entries.first?.id)
        await context.history.togglePinned(id: firstID)
        writeText("Second pin", to: context.pasteboard)
        context.history.poll()
        let secondID = try XCTUnwrap(context.history.entries.first { !$0.isPinned }?.id)
        await context.history.togglePinned(id: secondID)
        let order = context.history.entries.map(\.id)
        let first = try XCTUnwrap(context.history.entry(id: firstID))

        XCTAssertTrue(context.history.restore(first))
        await context.history.flushPersistence()

        XCTAssertEqual(context.history.entries.map(\.id), order)
        XCTAssertEqual(context.history.entry(id: firstID)?.pinnedAt, first.pinnedAt)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "First pin")
    }

    func testPinnedFileCopyUsesOwnedFileAfterSourceDeletionAndRelaunch() async throws {
        let (context, directory) = try makeContextWithStoreDirectory()
        let source = directory.appendingPathComponent("source.txt")
        let contents = Data("Keep these file bytes".utf8)
        try contents.write(to: source)
        writeFileURLs([source], to: context.pasteboard)
        context.history.poll()
        let id = try XCTUnwrap(context.history.entries.first?.id)
        await context.history.togglePinned(id: id)
        XCTAssertTrue(try XCTUnwrap(context.history.entry(id: id)).isPinned)
        try FileManager.default.removeItem(at: source)

        let reopened = ClipboardHistory(pasteboard: context.pasteboard,
            defaults: context.defaults, storeURL: context.storeURL)
        await reopened.waitForInitialLoad()
        let pinned = try XCTUnwrap(reopened.entry(id: id))
        var row = reopened.resolvedEntry(pinned)
        let storedName = try XCTUnwrap(row.fileURLs.first?.lastPathComponent)
        XCTAssertNotEqual(storedName, source.lastPathComponent)
        XCTAssertEqual(row.text, "source.txt")
        XCTAssertFalse(row.searchText.contains(storedName))
        XCTAssertEqual(ClipboardMatch(entry: row, query: "source").content.accessibilityText, "source.txt")
        row.plainText = "See attachment"
        let excerpt = ClipboardMatch(entry: row, query: "source").excerpt
        XCTAssertEqual(excerpt.map { String($0.characters) }, "source.txt")

        XCTAssertTrue(reopened.restore(pinned))
        let pastedString = try XCTUnwrap(context.pasteboard.string(forType: .fileURL))
        let pastedURL = try XCTUnwrap(URL(string: pastedString))
        XCTAssertNotEqual(pastedURL, source)
        XCTAssertEqual(try Data(contentsOf: pastedURL), contents)
        await reopened.flushPersistence()
    }

    func testPinningAMissingFileLeavesItUnpinnedAndSaysWhy() async throws {
        let (context, directory) = try makeContextWithStoreDirectory()
        let source = directory.appendingPathComponent("gone.txt")
        try Data("Short-lived bytes".utf8).write(to: source)
        writeFileURLs([source], to: context.pasteboard)
        context.history.poll()
        let id = try XCTUnwrap(context.history.entries.first?.id)
        try FileManager.default.removeItem(at: source)

        await context.history.togglePinned(id: id)

        XCTAssertFalse(try XCTUnwrap(context.history.entry(id: id)).isPinned)
        XCTAssertEqual(context.history.persistenceError, "The file gone.txt is missing or unreadable.")
        await context.history.flushPersistence()
    }

    func testMissingOwnedFileCopyRecordsVisibleFailure() async throws {
        let diagnostics = ClipboardDiagnosticProbe()
        let context = try makeContext(diagnostics: diagnostics.recorder)
        let directory = context.storeURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("private-source.txt")
        try Data("Private file bytes".utf8).write(to: source)
        writeFileURLs([source], to: context.pasteboard)
        context.history.poll()
        let id = try XCTUnwrap(context.history.entries.first?.id)
        await context.history.togglePinned(id: id)
        let entry = try XCTUnwrap(context.history.entry(id: id))
        let ownedURL = try XCTUnwrap(context.history.ownedFileStore.resolvedFileURLs(for: entry).first)
        try FileManager.default.removeItem(at: ownedURL)

        XCTAssertFalse(context.history.restore(entry))

        XCTAssertNotNil(context.history.persistenceError)
        XCTAssertEqual(diagnostics.events.count, 1)
        XCTAssertEqual(diagnostics.events.first?.operation, "clipboard.copy_file")
        XCTAssertEqual(diagnostics.events.first?.errorCode, "clipboard.unreadable")
        XCTAssertFalse(diagnostics.events.first?.line.contains("private-source.txt") ?? true)
    }
}
