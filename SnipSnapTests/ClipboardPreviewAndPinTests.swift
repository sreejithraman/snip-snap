import AppKit
import Carbon.HIToolbox
import SnipSnapCore
import SwiftUI
import XCTest
@testable import SnipSnap
@testable import SnipSnapPersistence

extension ClipboardHistoryTests {
    func testPreviewFitsShortTextAndBoundsLongDocuments() async throws {
        let short = clipboardEntry("Mint basil")
        let paragraph = clipboardEntry(String(repeating: "A line of text\n", count: 6))
        let document = clipboardEntry(String(repeating: "A line of text\n", count: 3_000))
        let context = try makeContext(persistedEntries: [short, paragraph, document])
        await context.history.waitForInitialLoad()

        func height(_ entry: ClipboardEntry) -> CGFloat {
            let view = ClipboardPreviewDialog(history: context.history, entryID: entry.id, close: {})
                .frame(width: PanelDialogMetrics.clipboardContentWidth)
                .appFont(.body)
            let host = NSHostingController(rootView: view)
            host.view.layoutSubtreeIfNeeded()
            return host.view.fittingSize.height
        }

        let paragraphHeight = height(paragraph)
        let documentHeight = height(document)
        XCTAssertLessThan(height(short), paragraphHeight)
        XCTAssertLessThan(paragraphHeight, documentHeight)
        XCTAssertEqual(documentHeight, 440, accuracy: 1)
    }

    func testPreviewBoundsLongParagraphsWithoutSplittingCharactersOrOrdinaryLogs() {
        let log = String(repeating: "Line with emoji 🧑🏽‍💻\r\n", count: 6_000)
        XCTAssertEqual(ClipboardPreviewText.sections(in: log), [log[...]])
        for boundary in ["🧑🏽‍💻", "e\u{301}", "\r\n"] {
            let text = "Intro\n" + String(repeating: "a", count: 65_529) + boundary
                + String(repeating: "b", count: 180_000) + "\n最後"
            let sections = ClipboardPreviewText.sections(in: text)
            XCTAssertGreaterThan(sections.count, 2)
            XCTAssertEqual(sections.first?.last, Character(boundary))
            XCTAssertEqual(Array(sections.joined().utf8), Array(text.utf8))
        }
    }

    func testLargePreviewPresentsTheEntireDocumentAsOneReadOnlySelection() async throws {
        let value = String(repeating: "Line with emoji 🧑🏽‍💻\r\n", count: 3_000) + "最後"
        let context = try makeContext()
        let entry = ClipboardEntry(items: [], plainText: value)
        let content = ClipboardPreviewContent(entry: entry, fileStore: context.history.ownedFileStore, fileRevision: 0)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 383),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        func document(in view: NSView) -> NSTextView? {
            if let scroll = view as? NSScrollView, let text = scroll.documentView as? NSTextView { return text }
            for child in view.subviews {
                if let text = document(in: child) { return text }
            }
            return nil
        }
        try await waitUntil { document(in: host)?.string == value }
        let text = try XCTUnwrap(document(in: host))
        XCTAssertFalse(text.isEditable)
        XCTAssertTrue(text.isSelectable)
        text.selectAll(nil)
        XCTAssertEqual(text.selectedRange(), NSRange(value.startIndex..., in: value))
        text.scrollRangeToVisible((value as NSString).range(of: "最後"))
        try await waitUntil { text.visibleRect.minY > 0 }
        XCTAssertEqual(text.string, value)
    }

    func testPreviewKeepsOriginalNamesAndMatchesOnlyReadableFilesToTheirButtons() async throws {
        let context = try makeContext()
        let store = context.history.ownedFileStore
        let files: [ClipboardOwnedFile] = [
            .init(name: "Pending.pdf", relativePath: "one/pending.pdf"),
            .init(name: "Invalid.pdf", relativePath: "../outside"),
            .init(name: "Report.pdf", relativePath: "two/unique-prefix-Report.pdf")
        ]
        var entry = clipboardEntry("three files")
        entry.ownedFiles = files
        try store.importOwnedFile(files[2], data: Data([5]))
        let previews = await ClipboardPreviewFile.resolve(entry, in: store)
        XCTAssertEqual(previews.map(\.name), ["Pending.pdf", "Invalid.pdf", "Report.pdf"])
        XCTAssertEqual(previews.map(\.url), [nil, nil, try store.url(for: files[2])])
        try store.importOwnedFile(files[0], data: Data([1]))
        let refreshed = await ClipboardPreviewFile.resolve(entry, in: store)
        XCTAssertEqual(refreshed.map(\.url), [try store.url(for: files[0]), nil, try store.url(for: files[2])])
    }

    func testPinShortcutsSurviveRelaunchRejectCollisionsAndFollowMergedPins() async throws {
        var first = clipboardEntry("pinned first")
        var second = clipboardEntry("pinned second")
        first.pinnedAt = .now
        second.pinnedAt = .now.addingTimeInterval(1)
        let ordinary = clipboardEntry("recent")
        let context = try makeContext(persistedEntries: [first, ordinary, second])
        await context.history.waitForInitialLoad()
        context.history.assignShortcut(3, to: first.id)
        context.history.assignShortcut(3, to: second.id)
        context.history.assignShortcut(4, to: ordinary.id)
        context.history.assignShortcut(10, to: second.id)
        XCTAssertEqual(context.history.pinSettings.assignments, [3: first.id])
        context.history.assignShortcut(5, to: first.id)
        let reloaded = ClipboardHistory(pasteboard: context.pasteboard, defaults: context.defaults, storeURL: context.storeURL)
        await reloaded.waitForInitialLoad()
        XCTAssertEqual(reloaded.pinSettings.assignments, [5: first.id])
        reloaded.clear()
        await reloaded.flushPersistence()
        XCTAssertEqual(reloaded.pinSettings.number(for: first.id), 5)
        var merged = reloaded.pinSettings
        second.duplicateIDs = [first.id]
        merged.reconcile([second])
        XCTAssertEqual(merged.assignments, [5: second.id])
        await reloaded.togglePinned(id: first.id)
        XCTAssertTrue(reloaded.pinSettings.assignments.isEmpty)
        XCTAssertTrue(ClipboardPinSettings(defaults: context.defaults).assignments.isEmpty)
        reloaded.assignShortcut(1, to: second.id)
        reloaded.delete(id: second.id)
        await reloaded.flushPersistence()
        XCTAssertTrue(reloaded.pinSettings.assignments.isEmpty)
    }

    func testShortcutSurvivesReloadAfterMergingAnIndependentlyUnpinnedDuplicate() async throws {
        var pin = clipboardEntry("same")
        pin.pinnedAt = Date(timeIntervalSince1970: 1)
        let context = try makeContext(persistedEntries: [pin])
        await context.history.waitForInitialLoad()
        context.history.assignShortcut(6, to: pin.id)

        var duplicate = clipboardEntry("same")
        duplicate.pinnedAt = Date(timeIntervalSince1970: 2)
        var remote = ClipboardHistoryState(entries: [duplicate])
        remote.setPinned(false, id: duplicate.id)
        let store = ClipboardHistoryStore(url: context.storeURL)
        let merged = try await store.merge(remote)
        let id = try XCTUnwrap(merged.entries.first?.id)
        let reloaded = ClipboardHistory(pasteboard: context.pasteboard, defaults: context.defaults, storeURL: context.storeURL)
        await reloaded.waitForInitialLoad()
        XCTAssertEqual(reloaded.entry(id: id)?.pinnedAt, pin.pinnedAt)
        XCTAssertEqual(ClipboardPinSettings(defaults: context.defaults).assignments, [6: id])
    }

    func testShortcutCleanupWaitsForACommittedDeleteAndRecoversAfterALoadFailure() async throws {
        var pin = clipboardEntry("persisted pin")
        pin.pinnedAt = Date()
        let context = try makeContext(persistedEntries: [pin])
        await context.history.waitForInitialLoad()
        context.history.assignShortcut(6, to: pin.id)
        let original = try Data(contentsOf: context.storeURL)
        try Data("unreadable".utf8).write(to: context.storeURL)
        context.history.delete(id: pin.id)
        await context.history.flushPersistence()
        XCTAssertNotNil(context.history.persistenceError)
        XCTAssertEqual(ClipboardPinSettings(defaults: context.defaults).number(for: pin.id), 6)

        let reloaded = ClipboardHistory(
            pasteboard: context.pasteboard, defaults: context.defaults, storeURL: context.storeURL
        )
        await reloaded.waitForInitialLoad()
        try original.write(to: context.storeURL)
        _ = try await reloaded.checkedCLISnapshot()
        XCTAssertTrue(reloaded.entry(id: pin.id)?.isPinned == true)
        XCTAssertEqual(reloaded.pinSettings.number(for: pin.id), 6)
        reloaded.delete(id: pin.id)
        await reloaded.flushPersistence()
        XCTAssertNil(ClipboardPinSettings(defaults: context.defaults).number(for: pin.id))
    }

    func testPinShortcutsAndPreviewLeaveCommandNumbersAndTextEditingAlone() {
        func key(_ code: Int, _ flags: NSEvent.ModifierFlags, _ text: String? = nil) -> ClipboardKey? {
            ClipboardKey(code: UInt16(code), modifiers: flags, characters: text, pasteOnReturn: true, canPaste: true)
        }
        XCTAssertEqual(key(kVK_ANSI_3, [.option, .command]), .copyPin(3))
        XCTAssertEqual(key(kVK_ANSI_Keypad9, [.option, .command, .numericPad]), .copyPin(9))
        XCTAssertNil(key(kVK_ANSI_3, .command))
        XCTAssertNil(key(kVK_ANSI_0, [.option, .command]))
        XCTAssertEqual(key(kVK_ANSI_3, [.option, .command], "7"), .copyPin(7))
        XCTAssertEqual(key(kVK_ANSI_Z, .command, "y"), .preview)
        XCTAssertNil(key(kVK_ANSI_Y, .command, "z"))
        XCTAssertEqual(key(kVK_ANSI_P, .command, "P"), .togglePin)
        XCTAssertEqual(key(kVK_Delete, [.command, .option]), .delete)
        XCTAssertNil(key(kVK_Delete, []))
        XCTAssertNil(key(kVK_Delete, .option))
        XCTAssertNil(key(kVK_Space, []))
    }

    func testImageTextAppearsInBothSearchesAndClearsOnDisableOrDeletion() async throws {
        let context = try makeContext()
        let index = ClipboardImageIndex { data in
            data.isEmpty ? "" : "Order number 54321"
        }
        let history = ClipboardHistory(
            pasteboard: context.pasteboard, defaults: context.defaults, storeURL: context.storeURL, imageIndex: index
        )
        await history.waitForInitialLoad()
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: context.defaults, clipboardHistory: history)
        let entry = clipboardEntry("Screenshot", byteCount: 200)
        XCTAssertTrue(history.restore(entry))
        await history.flushPersistence()
        await index.waitForPendingImages()
        model.enterSearch()
        model.query = "54321"
        XCTAssertEqual(model.clipboardSearchMatches.map(\.id), [entry.id])
        XCTAssertEqual(
            history.search("Order", options: .init()).entries.map(\.id),
            [entry.id]
        )
        let excerpt = try XCTUnwrap(ClipboardMatch(
            entry: entry, query: model.query, additionalText: history.imageText(for: entry)
        ).excerpt)
        XCTAssertTrue(String(excerpt.characters).contains("54321"))
        let saved = try Data(contentsOf: context.storeURL)
        XCTAssertNil(saved.range(of: Data("54321".utf8)))
        XCTAssertEqual(history.entries.first?.plainText, "Screenshot")
        history.setImageSearchEnabled(false)
        XCTAssertTrue(model.clipboardSearchMatches.isEmpty)
        XCTAssertEqual(index.text(for: entry), "")
        history.setImageSearchEnabled(true)
        await index.waitForPendingImages()
        XCTAssertEqual(index.text(for: entry), "Order number 54321")
        history.delete(id: entry.id)
        XCTAssertEqual(index.text(for: entry), "")
        await history.flushPersistence()
    }

    func testRemovedImagesCannotPublishLateTextAndUnchangedImagesAreNotRescanned() async throws {
        let probe = RecognitionProbe()
        let index = ClipboardImageIndex { data in await probe.read(data) }
        let removed = clipboardEntry("private", byteCount: 100)
        let retained = clipboardEntry("retained", byteCount: 120)
        index.update([removed])
        try await waitUntil { probe.isReading }
        index.update([retained])
        probe.finish()
        await index.waitForPendingImages()
        index.update([retained, clipboardEntry("more text")])
        await index.waitForPendingImages()
        XCTAssertEqual(probe.calls, 2)
        XCTAssertTrue(index.text(for: removed).isEmpty)
        XCTAssertEqual(index.text(for: retained), "recognized")
        index.update([])
        XCTAssertTrue(index.text(for: retained).isEmpty)
    }

    func testPreviewDecoderPreservesAspectAndSkipsInvalidData() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 3200, pixelsHigh: 1600,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let image = await ClipboardImageDecoder.image(data)
        XCTAssertEqual(image?.width, 3200)
        XCTAssertEqual(image?.height, 1600)
        XCTAssertEqual(image?.bitmap.width, 2560)
        XCTAssertEqual(image?.bitmap.height, 1280)
        let invalid = await ClipboardImageDecoder.image(Data())
        XCTAssertNil(invalid)
    }
}

private final class RecognitionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var reading: CheckedContinuation<Void, Never>?

    var isReading: Bool { lock.withLock { reading != nil } }
    var calls: Int { lock.withLock { count } }

    func read(_ data: Data) async -> String {
        await withCheckedContinuation { continuation in
            let waiting = lock.withLock {
                count += 1
                guard count == 1 else { return false }
                reading = continuation
                return true
            }
            if !waiting { continuation.resume() }
        }
        return "recognized"
    }

    func finish() {
        let pending = lock.withLock {
            defer { reading = nil }
            return reading
        }
        pending?.resume()
    }
}
