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

    func testOrderedSelectionKeepsClickOrderAndShrinksTheActiveRange() {
        let entries = ["one", "two", "three", "four"].map(clipboardEntry)
        let ids = entries.map(\.id)
        var selection = ClipboardSelection()
        selection.reconcile(entries, searching: false)
        selection.select(entries[3], toggle: true)
        selection.select(entries[0])
        selection.move(1, in: entries, extending: true)
        selection.move(1, in: entries, extending: true)
        XCTAssertEqual(selection.choices.map(\.id), [ids[3], ids[0], ids[1], ids[2]])
        selection.move(-1, in: entries, extending: true)
        XCTAssertEqual(selection.choices.map(\.id), [ids[3], ids[0], ids[1]])
        selection.select(entries[0])
        XCTAssertEqual(selection.choices.map(\.id), [ids[3], ids[1]])
        selection.reconcile([entries[1], entries[2], entries[3]], searching: false)
        XCTAssertEqual(selection.choices.map(\.id), [ids[3], ids[1]])
        selection.reconcile([entries[2]], searching: true, reset: true)
        XCTAssertFalse(selection.isSelecting)
        XCTAssertTrue(selection.choices.isEmpty)
        selection.reconcile(entries, searching: false, reset: true)
        selection.select(entries[3])
        selection.extend(to: ids[1], in: entries)
        XCTAssertEqual(selection.choices.map(\.id), [ids[3], ids[2], ids[1]])
        selection.reconcile([entries[1], entries[3]], searching: false)
        XCTAssertEqual(selection.choices.map(\.id), [ids[3], ids[1]])
    }

    func testSelectionWaitsForARefreshAndCannotSubstituteAnEditedEntry() {
        let first = clipboardEntry("first")
        let second = clipboardEntry("second")
        var selection = ClipboardSelection()
        selection.select(second, toggle: true)
        selection.select(first)
        selection.reconcile(nil, searching: true)
        XCTAssertTrue(selection.isSelecting)
        XCTAssertEqual(selection.id, first.id)
        XCTAssertTrue(selection.selectedEntries(in: []).isEmpty)
        selection.reconcile([first, second], searching: true)
        XCTAssertEqual(selection.selectedEntries(in: [first, second]), [second, first])
        var replacement = first
        replacement.items = [ClipboardEntry.textPayload("new content")]
        replacement.plainText = "new content"
        XCTAssertTrue(selection.selectedEntries(in: [replacement, second]).isEmpty)
        XCTAssertTrue(selection.containsEditedEntry(in: [replacement, second]))
        XCTAssertFalse(selection.containsEditedEntry(in: [second]))
        selection.reconcile([second], searching: true)
        XCTAssertNil(selection.position(of: replacement))
        XCTAssertEqual(selection.selectedEntries(in: [second]), [second])
        XCTAssertTrue(selection.isSelecting)
        selection.reconcile([], searching: true)
        XCTAssertFalse(selection.isSelecting)
        XCTAssertTrue(selection.choices.isEmpty)
        XCTAssertNil(selection.id)
    }

    func testMergeReturnCopiesTheSeparatorChosenAfterOpening() async throws {
        let entries = [clipboardEntry("Ginger syrup"), clipboardEntry("Mint basil")]
        let context = try makeContext(persistedEntries: entries)
        await context.history.waitForInitialLoad()
        var copies: [String] = []
        let dialog = ClipboardMergeDialog(history: context.history, entries: entries, pasteTitle: nil, close: {}) {
            entry, action in
            XCTAssertEqual(action, .copy)
            copies.append(entry.plainText)
        }

        // A segmented picker drives the same selection without opening a menu.
        let host = NSHostingView(rootView: dialog.pickerStyle(.segmented)
            .frame(width: PanelDialogMetrics.clipboardContentWidth))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        func picker(in view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl { return control }
            return view.subviews.lazy.compactMap { picker(in: $0) }.first
        }
        let control = try XCTUnwrap(picker(in: host))
        let enter = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))

        let labels = (0..<control.segmentCount).map { control.label(forSegment: $0) }
        XCTAssertEqual(control.selectedSegment, labels.firstIndex(of: ClipboardSeparator.lines.title))
        control.selectedSegment = try XCTUnwrap(labels.firstIndex(of: ClipboardSeparator.commas.title))
        XCTAssertTrue(control.sendAction(control.action, to: control.target))
        XCTAssertTrue(copies.isEmpty)

        // Deliver Return immediately, before SwiftUI can replace the original shortcut.
        guard host.performKeyEquivalent(with: enter) else { return XCTFail("Merge Text did not handle Return") }
        try await waitUntil { !copies.isEmpty }
        XCTAssertEqual(copies, ["Ginger syrup, Mint basil"])
    }

    func testMergeRejectsAttachmentsAndLeavesTheOriginalRepresentationsUntouched() {
        var a = clipboardEntry("a")
        let html = ClipboardRepresentation(type: NSPasteboard.PasteboardType.html.rawValue, data: Data("<i>a</i>".utf8))
        a.items[0].representations.append(html)
        let b = clipboardEntry("b")
        XCTAssertEqual(ClipboardSeparator.paragraphs.merge([b, a]), "b\n\na")
        XCTAssertEqual(ClipboardSeparator.lines.merge([a, b]), "a\nb")
        XCTAssertEqual(ClipboardSeparator.spaces.merge([a, b]), "a b")
        XCTAssertEqual(ClipboardSeparator.commas.merge([b, a]), "b, a")
        XCTAssertEqual(ClipboardSeparator.none.merge([a, b]), "ab")
        XCTAssertEqual(a.items[0].representations.last, html)
        XCTAssertNil(ClipboardSeparator.none.merge([a]))
        XCTAssertNil(ClipboardSeparator.lines.merge([a, clipboardEntry("mixed", byteCount: 120)]))
        var huge = a
        huge.plainText = String(repeating: "m", count: ClipboardHistoryState.representationByteLimit)
        XCTAssertNil(ClipboardSeparator.none.merge([b, huge]))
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

    func testPinNamesAndTextEditsSurviveRelaunchWithoutChangingTheCurrentClipboard() async throws {
        var pin = clipboardEntry("mint")
        pin.pinnedAt = .now
        pin.items[0].representations.append(.init(type: "public.html", data: Data("<b>mint</b>".utf8)))
        let context = try makeContext(persistedEntries: [pin])
        let history = context.history
        await history.waitForInitialLoad()
        writeText("Keep me", to: context.pasteboard)
        let before = context.pasteboard.changeCount
        XCTAssertTrue(history.search("recipes", options: .init()).entries.isEmpty)
        XCTAssertTrue(history.namePin("  Recipes  ", id: pin.id))
        XCTAssertEqual(history.search("recipes", options: .init()).entries.map(\.id), [pin.id])
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: context.defaults, clipboardHistory: history)
        model.enterSearch()
        model.query = "recipes"
        XCTAssertEqual(model.clipboardSearchMatches.map(\.id), [pin.id])
        history.assignShortcut(2, to: pin.id)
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
        XCTAssertEqual(reloaded.pinSettings.names[pin.id], "Recipes")
        XCTAssertEqual(reloaded.pinSettings.number(for: pin.id), 2)
        XCTAssertEqual(reloaded.search("recipes", options: .init()).entries.map(\.id), [pin.id])
        await reloaded.togglePinned(id: pin.id)
        XCTAssertNil(reloaded.pinSettings.names[pin.id])
        XCTAssertTrue(reloaded.search("recipes", options: .init()).entries.isEmpty)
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
