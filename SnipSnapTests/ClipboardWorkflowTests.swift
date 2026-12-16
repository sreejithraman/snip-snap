import AppKit
import SnipSnapCore
import SnipSnapPersistence
import SwiftUI
import XCTest
@testable import SnipSnap

extension ClipboardHistoryTests {
    func testExactMatchesPrecedeFuzzyOnesAndShortQueriesStayLiteral() throws {
        let broad = clipboardEntry("My tea bag")
        let close = clipboardEntry("Mínt basil")
        let literal = clipboardEntry("MTB")
        let wrong = clipboardEntry("Make a pot of green tea before breakfast")
        let results = ClipboardSearchResults([broad, close, literal, wrong], query: "mtb")
        XCTAssertEqual(results.entries.map(\.id), [literal.id, close.id, broad.id])
        XCTAssertNil(results.matches[literal.id]?.excerpt)
        let match = try XCTUnwrap(results.matches[close.id])
        XCTAssertNil(match.excerpt)
        XCTAssertEqual(match.content.accessibilityText, close.text)
        let marked = match.content.fullText
        XCTAssertEqual(String(marked.characters), "Mínt basil")
        XCTAssertEqual(marked.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }.count, 3)
        XCTAssertTrue(ClipboardSearchResults([close], query: "mb").entries.isEmpty)
        let later = clipboardEntry(String(repeating: "line\n", count: 20) + close.text)
        let context = try XCTUnwrap(ClipboardSearchResults([later], query: "mtb").matches[later.id]?.excerpt)
        XCTAssertTrue(String(context.characters).hasSuffix(close.text))
        let repeated = clipboardEntry("m....m.t..b")
        XCTAssertEqual(ClipboardSearchResults([repeated], query: "mtb").entries, [repeated])
        let boundary = clipboardEntry(String(repeating: "a", count: 2_039) + ".....yxz")
        XCTAssertEqual(ClipboardSearchResults([boundary], query: "ayz").entries, [boundary])
        let tooFar = clipboardEntry(String(repeating: "a", count: 2_039) + "......yxz")
        XCTAssertTrue(ClipboardSearchResults([tooFar], query: "ayz").entries.isEmpty)
        let late = clipboardEntry(String(repeating: "a", count: 5000) + "needle")
        XCTAssertEqual(ClipboardSearchResults([late], query: "needle").entries, [late])
    }

    func testPlainTextButtonOnlyAppearsWhenItChangesTheCopy() {
        let plain = clipboardEntry("mint")
        XCTAssertTrue(plain.supportsPlainText)
        XCTAssertFalse(plain.showsPlainTextAction)
        var rich = plain
        rich.items[0].representations.append(.init(type: "public.html", data: Data("<b>mint</b>".utf8)))
        XCTAssertTrue(rich.showsPlainTextAction)
        let combined = ClipboardEntry(items: [ClipboardEntry.textPayload("mint"), ClipboardEntry.textPayload("basil")])
        XCTAssertTrue(combined.showsPlainTextAction)
        XCTAssertFalse(clipboardEntry("mixed", byteCount: 120).showsPlainTextAction)
    }

    func testSearchAndRowTitlesUseTheOriginalFilenameAfterPinning() {
        var entry = ClipboardEntry(items: [.init(representations: [
            .init(type: "public.file-url", data: Data("file:///tmp/storage-prefix-Notes.pdf".utf8))
        ])])
        entry.ownedFiles = [.init(name: "Notes.pdf", relativePath: "storage-prefix-Notes.pdf")]
        XCTAssertEqual(entry.clipboardTitle, "Notes.pdf")
        XCTAssertEqual(ClipboardSearchResults([entry], query: "notes").entries, [entry])
        XCTAssertTrue(ClipboardSearchResults([entry], query: "prefix").entries.isEmpty)
    }

    @MainActor
    func testMergeAddsANewEntryAtTheTopAndKeepsTheOriginals() async throws {
        let older = clipboardEntry("Ginger syrup")
        var formatted = clipboardEntry("Mint basil")
        let html = ClipboardRepresentation(type: NSPasteboard.PasteboardType.html.rawValue, data: Data("<i>m</i>".utf8))
        formatted.items[0].representations.append(html)
        let context = try makeContext(persistedEntries: [formatted, older])
        await context.history.waitForInitialLoad()
        writeText("Keep me", to: context.pasteboard)
        let before = context.pasteboard.changeCount
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: context.defaults,
                             clipboardHistory: context.history)
        let merged = try XCTUnwrap(model.mergeClipboardEntries([older, formatted]))
        XCTAssertEqual(merged.plainText, "Ginger syrup\nMint basil")
        XCTAssertEqual(context.history.entries.map(\.id), [merged.id, formatted.id, older.id])
        XCTAssertEqual(context.history.entry(id: formatted.id)?.items[0].representations.last, html)
        XCTAssertEqual(context.pasteboard.changeCount, before, "Merging leaves the clipboard alone")
        XCTAssertNil(model.mergeClipboardEntries([older]))
        await context.history.flushPersistence()
    }

    func testDeleteOffersUndoThatBringsBackPinsAndFiles() async throws {
        let file = ClipboardOwnedFile(name: "Menu.pdf", relativePath: "undo/menu.pdf")
        var pinned = clipboardEntry("pinned menu")
        pinned.pinnedAt = Date(timeIntervalSince1970: 1_000)
        pinned.ownedFiles = [file]
        let plain = clipboardEntry("plain note")
        let context = try makeContext(persistedEntries: [pinned, plain])
        let history = context.history
        await history.waitForInitialLoad()
        try history.ownedFileStore.importOwnedFile(file, data: Data([7, 8, 9]))
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: context.defaults,
                             clipboardHistory: history)

        model.deleteClipboardEntries([pinned.id, plain.id])
        XCTAssertTrue(history.entries.isEmpty, "Deleting asks nothing")
        let toast = try XCTUnwrap(model.toast)
        XCTAssertEqual(toast.message, "2 clipboard entries deleted")
        XCTAssertEqual(toast.action, .undoDelete)
        try? FileManager.default.removeItem(at: try history.ownedFileStore.url(for: file))

        await model.performUndoAction(toast)
        XCTAssertNil(model.toast)
        XCTAssertEqual(history.entries.map(\.text), ["pinned menu", "plain note"])
        let restored = try XCTUnwrap(history.entries.first)
        XCTAssertEqual(restored.pinnedAt, pinned.pinnedAt)
        XCTAssertEqual(try Data(contentsOf: history.ownedFileStore.url(for: file)), Data([7, 8, 9]))
        await model.performUndoAction(toast)
        XCTAssertEqual(history.entries.count, 2, "Undo runs once")
        await history.flushPersistence()
    }

    /// As in a list, deleting several entries leaves out the one being edited.
    func testDeletingSeveralEntriesLeavesTheEntryBeingEdited() async throws {
        let edited = clipboardEntry("being edited")
        let other = clipboardEntry("other note")
        let context = try makeContext(persistedEntries: [edited, other])
        let history = context.history
        await history.waitForInitialLoad()
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: context.defaults,
                             clipboardHistory: history)

        model.editingClipboardEntryID = edited.id
        model.deleteClipboardEntries([edited.id, other.id])
        XCTAssertEqual(history.entries.map(\.id), [edited.id])
        XCTAssertEqual(model.toast?.message, "Clipboard entry deleted")
        model.deleteClipboardEntries([edited.id])
        XCTAssertEqual(history.entries.map(\.id), [edited.id], "The edited entry alone isn't deleted")
        await history.flushPersistence()
    }

    /// The deleted entries and their file bytes go once the Undo toast does.
    func testClipboardUndoReleasesTheDeletionWhenItsToastGoes() async throws {
        let first = clipboardEntry("first note")
        let second = clipboardEntry("second note")
        let context = try makeContext(persistedEntries: [first, second])
        let history = context.history
        await history.waitForInitialLoad()
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: context.defaults,
                             clipboardHistory: history)

        model.deleteClipboardEntries([first.id])
        let closed = try XCTUnwrap(model.toast)
        XCTAssertNotNil(model.clipboardUndo)
        model.closeSnackbar(closed)
        XCTAssertNil(model.clipboardUndo, "Closing or expiring the toast releases the deletion")

        model.deleteClipboardEntries([second.id])
        XCTAssertNotNil(model.clipboardUndo)
        model.showSnackbar(.merged(count: 2, entries: true))
        XCTAssertNil(model.clipboardUndo, "A toast that replaces Undo releases the deletion")
        await history.flushPersistence()
    }

    func testLargeSearchClearsStaleActionsAndOnlyPublishesTheNewestResult() async throws {
        let large = clipboardEntry(String(repeating: "line\n", count: 130_000) + "mint basil")
        let small = clipboardEntry("lemon balm")
        let context = try makeContext(persistedEntries: [large, small])
        let history = context.history
        await history.waitForInitialLoad()
        XCTAssertEqual(history.search("", options: .init()).entries.count, 2)
        let pending = history.search("mint", options: .init())
        XCTAssertTrue(pending.isPending)
        XCTAssertTrue(pending.entries.isEmpty)
        XCTAssertTrue(history.search("lemon", options: .init()).isPending)
        try await waitUntil { !history.search("lemon", options: .init()).isPending }
        XCTAssertEqual(history.search("lemon", options: .init()).entries.map(\.id), [small.id])
        try await waitUntil { !history.search("basil", options: .init()).isPending }
        let match = try XCTUnwrap(history.search("basil", options: .init()).matches[large.id])
        XCTAssertEqual(match.excerpt.map { String($0.characters) }, "mint basil")
        history.delete(id: large.id)
        XCTAssertTrue(history.search("basil", options: .init()).entries.isEmpty)
        await history.flushPersistence()
    }

    func testTextEditsSurviveRelaunchWithoutChangingTheCurrentClipboardOrOldPinData() async throws {
        var pin = clipboardEntry("mint")
        pin.pinnedAt = .now
        pin.items[0].representations.append(.init(type: "public.html", data: Data("<b>mint</b>".utf8)))
        let context = try makeContext(persistedEntries: [pin])
        let history = context.history
        // Pin names and shortcuts are no longer read, but stay where earlier versions saved them.
        let names = [pin.id.uuidString: "Recipes"]
        let shortcuts = ["2": pin.id.uuidString]
        context.defaults.set(names, forKey: "clipboardPinNames")
        context.defaults.set(shortcuts, forKey: "clipboardPinShortcuts")
        await history.waitForInitialLoad()
        writeText("Keep me", to: context.pasteboard)
        let before = context.pasteboard.changeCount
        XCTAssertTrue(history.search("recipes", options: .init()).entries.isEmpty)
        try await history.editText(of: pin, to: "basil")
        await history.flushPersistence()
        XCTAssertEqual(context.pasteboard.changeCount, before)
        let saved = try Data(contentsOf: context.storeURL)
        XCTAssertNil(saved.range(of: Data("Recipes".utf8)))
        let reloaded = ClipboardHistory(pasteboard: context.pasteboard, defaults: context.defaults, storeURL: context.storeURL)
        await reloaded.waitForInitialLoad()
        let edited = try XCTUnwrap(reloaded.entry(id: pin.id))
        XCTAssertEqual(edited.text, "basil")
        XCTAssertEqual(edited.pinnedAt, pin.pinnedAt)
        XCTAssertFalse(edited.hasFormatting)
        XCTAssertNotEqual(edited.fingerprint, pin.fingerprint)
        await reloaded.togglePinned(id: pin.id)
        XCTAssertTrue(reloaded.search("recipes", options: .init()).entries.isEmpty)
        XCTAssertEqual(context.defaults.dictionary(forKey: "clipboardPinNames") as? [String: String], names)
        XCTAssertEqual(context.defaults.dictionary(forKey: "clipboardPinShortcuts") as? [String: String], shortcuts)
    }

    func testEditingRejectsAConflictingEntryAndNeverSilentlyMergesAnExistingPayload() async throws {
        let original = clipboardEntry("first")
        let duplicate = clipboardEntry("second")
        let context = try makeContext(persistedEntries: [original, duplicate])
        await context.history.waitForInitialLoad()
        let store = ClipboardHistoryStore(url: context.storeURL)
        do {
            _ = try await store.editText(of: original, to: "second")
            XCTFail("Duplicate must not replace either identity")
        } catch let error as ClipboardEditError { XCTAssertEqual(error, .duplicate) }
        try await context.history.editText(of: original, to: "third")
        do {
            _ = try await store.editText(of: original, to: "stale draft")
            XCTFail("A stale edit must not overwrite a newer payload")
        } catch let error as ClipboardEditError { XCTAssertEqual(error, .changed) }
        let final = try await store.load()
        XCTAssertEqual(Set(final.entries.map(\.text)), ["second", "third"])
        XCTAssertFalse(clipboardEntry("mixed", byteCount: 120).canEditClipboardText)
    }
}
