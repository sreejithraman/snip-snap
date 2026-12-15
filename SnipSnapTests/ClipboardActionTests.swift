import AppKit
import Carbon.HIToolbox
import SnipSnapCore
import XCTest
@testable import SnipSnap
@testable import SnipSnapPersistence

extension ClipboardHistoryTests {
    func testClipboardFilterUsesSourceAndFilenameWithoutChangingTheHistory() {
        let text = clipboardEntry("Mint basil")
        var file = ClipboardEntry(
            sourceApplication: "Finder",
            items: [.init(representations: [
                .init(type: NSPasteboard.PasteboardType.fileURL.rawValue, data: Data("file:///tmp/Report.pdf".utf8))
            ])]
        )
        file.plainText = "Quarterly results"
        let entries = [file, text]
        XCTAssertEqual(ClipboardSelection.filter(entries, by: " FINDer "), [file])
        XCTAssertEqual(ClipboardSelection.filter(entries, by: "report"), [file])
        XCTAssertEqual(ClipboardSelection.filter(entries, by: "mint"), [text])
        XCTAssertEqual(ClipboardSelection.filter(entries, by: "   "), entries)
        XCTAssertTrue(ClipboardSelection.filter(entries, by: "pine").isEmpty)
    }

    func testFilterHighlightsAccentsAndShowsLateMatchesInContext() throws {
        let entry = clipboardEntry("L’été")
        let match = ClipboardMatch(entry: entry, query: "ete")
        XCTAssertTrue(match.content.fullText.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
        XCTAssertEqual(match.content.accessibilityText, entry.text)
        XCTAssertNil(match.excerpt)
        let long = clipboardEntry(String(repeating: "🌿\n", count: 500) + "Find mint here")
        let lateMatch = ClipboardMatch(entry: long, query: "mint")
        let excerpt = try XCTUnwrap(lateMatch.excerpt)
        XCTAssertTrue(String(excerpt.characters).hasPrefix("Find mint here"))
        XCTAssertTrue(excerpt.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
        XCTAssertEqual(lateMatch.content.accessibilityText, long.text)
    }

    func testClipboardSelectionPrefersRecentCopyAndPreservesIdentityUntilNewSearch() {
        var pin = clipboardEntry("pinned")
        pin.pinnedAt = Date()
        let new = clipboardEntry("new")
        let old = clipboardEntry("old")
        var selection = ClipboardSelection()
        selection.reconcile([pin, new, old], searching: false)
        XCTAssertEqual(selection.id, new.id)
        selection.move(1, in: [pin, new, old])
        selection.move(1, in: [pin, new, old])
        XCTAssertEqual(selection.id, old.id)
        selection.reconcile([pin, clipboardEntry("newer"), new, old], searching: false)
        XCTAssertEqual(selection.id, old.id)
        selection.reconcile([pin, old], searching: true, reset: true)
        XCTAssertEqual(selection.id, pin.id)
        selection.reconcile([], searching: true)
        XCTAssertNil(selection.id)
        selection.move(-1, in: [])
        XCTAssertNil(selection.id)
    }

    func testClipboardKeysFollowDefaultActionAndNeverStealEditingCommands() {
        func key(_ modifiers: NSEvent.ModifierFlags = [], paste: Bool = true, trusted: Bool = true) -> ClipboardKey? {
            ClipboardKey(code: UInt16(kVK_Return), modifiers: modifiers, pasteOnReturn: paste, canPaste: trusted)
        }
        XCTAssertEqual(key(), .perform(.paste))
        XCTAssertEqual(key(.option), .perform(.copy))
        XCTAssertEqual(key([], paste: false), .perform(.copy))
        XCTAssertEqual(key(.option, paste: false), .perform(.paste))
        XCTAssertEqual(key([], trusted: false), .perform(.copy))
        XCTAssertEqual(key([.option, .shift]), .perform(.pastePlainText))
        XCTAssertEqual(key([.option, .shift], trusted: false), .perform(.copyPlainText))
        XCTAssertNil(key(.command))
        XCTAssertNil(key(.control))
        XCTAssertNil(key(.shift))
    }

    func testPlainTextRestoreDoesNotLoseFormattingOrCaptureASecondEntry() async throws {
        let context = try makeContext()
        await context.history.waitForInitialLoad()
        var entry = clipboardEntry("Mint")
        let html = Data("<b>Mint</b>".utf8)
        entry.items[0].representations.append(.init(type: NSPasteboard.PasteboardType.html.rawValue, data: html))
        XCTAssertNotNil(context.history.restoreWithChangeCount(entry, asPlainText: true))
        XCTAssertEqual(context.pasteboard.string(forType: .string), "Mint")
        XCTAssertNil(context.pasteboard.data(forType: .html))
        XCTAssertNil(context.pasteboard.data(forType: .rtf))
        context.history.poll()
        await context.history.flushPersistence()
        XCTAssertEqual(context.history.entries.map(\.id), [entry.id])
        let original = try XCTUnwrap(context.history.entry(id: entry.id))
        XCTAssertEqual(original.items, entry.items)
        XCTAssertTrue(context.history.restore(original))
        XCTAssertEqual(context.pasteboard.data(forType: .html), html)
    }

    func testPlainTextRestoreDeclinesMixedContentBeforeTouchingPasteboard() throws {
        let context = try makeContext()
        let mixed = clipboardEntry("caption", byteCount: 256)
        let before = context.pasteboard.changeCount
        XCTAssertNil(context.history.restoreWithChangeCount(mixed, asPlainText: true))
        XCTAssertEqual(context.pasteboard.changeCount, before)
    }

    func testPasteWaitsForDestinationAndPostsExactlyOnce() async {
        let target: pid_t = 4321
        var frontmost = [ProcessInfo.processInfo.processIdentifier, target]
        var posted: [pid_t] = []
        let outcome = await ClipboardPasteDelivery.deliver(
            to: target, frontmost: { frontmost.removeFirst() }, isCurrent: { true },
            clipboardUnchanged: { true }, canPaste: { true },
            post: { posted.append($0); return true }, deadline: .now + .seconds(1)
        )
        XCTAssertEqual(outcome, .posted)
        XCTAssertEqual(posted, [target])
    }

    func testPasteCancelsForANewerCopyReopenedPanelPermissionLossOrWrongApp() async {
        func check(
            _ expected: ClipboardPasteDelivery.Result,
            active: pid_t? = 1234,
            current: Bool = true,
            unchanged: Bool = true,
            allowed: Bool = true,
            deadline: ContinuousClock.Instant = .now + .seconds(1)
        ) async {
            let outcome = await ClipboardPasteDelivery.deliver(
                to: 1234, frontmost: { active }, isCurrent: { current },
                clipboardUnchanged: { unchanged }, canPaste: { allowed },
                post: { _ in XCTFail("Unexpected paste"); return true }, deadline: deadline
            )
            XCTAssertEqual(outcome, expected)
        }
        await check(.unavailable, active: 5678)
        await check(.unavailable, active: nil, deadline: .now)
        await check(.unavailable, deadline: .now)
        await check(.superseded, current: false)
        await check(.clipboardChanged, unchanged: false)
        await check(.unavailable, allowed: false)
    }

    func testPasteWaitsForHeldModifiersAndRechecksClipboardBeforePosting() async {
        var held = true
        var unchanged = true
        let outcome = await ClipboardPasteDelivery.deliver(
            to: 1234, frontmost: { 1234 }, isCurrent: { true },
            clipboardUnchanged: { unchanged }, canPaste: { true },
            post: { _ in XCTFail("A newer copy must not be pasted"); return false },
            deadline: .now + .seconds(1),
            modifiersReleased: {
                if held { held = false; return false }
                unchanged = false
                return true
            }
        )
        XCTAssertEqual(outcome, .clipboardChanged)
    }

    func testClipboardReturnSettingIsLocalAndPersists() throws {
        let context = try makeContext()
        XCTAssertTrue(context.history.pasteOnReturn)
        context.history.pasteOnReturn = false
        let reloaded = ClipboardHistory(pasteboard: context.pasteboard, defaults: context.defaults, storeURL: context.storeURL)
        XCTAssertFalse(reloaded.pasteOnReturn)
        XCTAssertEqual(ClipboardAction.primary(pasteOnReturn: reloaded.pasteOnReturn, canPaste: true), .copy)
    }

    func testWriteReturnsItsOwnChangeCountAndPendingPasteDoesNotSuppressANewerCopy() async throws {
        let context = try makeContext()
        await context.history.waitForInitialLoad()
        let entry = clipboardEntry("Selected")
        let ownership = try XCTUnwrap(context.history.restoreWithChangeCount(entry, asPlainText: false))
        XCTAssertEqual(ownership, context.pasteboard.changeCount)
        writeText("Newer", to: context.pasteboard)
        let outcome = await ClipboardPasteDelivery.deliver(
            to: 1234, frontmost: { 1234 }, isCurrent: { true },
            clipboardUnchanged: { context.pasteboard.changeCount == ownership }, canPaste: { true },
            post: { _ in XCTFail("A newer copy must not be pasted"); return false },
            deadline: .now + .seconds(1)
        )
        XCTAssertEqual(outcome, .clipboardChanged)
        context.history.poll()
        XCTAssertEqual(context.history.entries.map(\.text), ["Newer", "Selected"])
        await context.history.flushPersistence()
    }

    func testUnavailableFileKeepsPanelOpenAndLeavesClipboardUntouched() async throws {
        let fileName = UUID().uuidString + ".png"
        let entry = ClipboardEntry(
            items: [.init(representations: [.init(
                type: NSPasteboard.PasteboardType.fileURL.rawValue,
                data: Data("file:///tmp/\(fileName)".utf8)
            )])],
            pinnedAt: Date(), ownedFiles: [.init(name: fileName, relativePath: fileName)]
        )
        let context = try makeContext(persistedEntries: [entry])
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: context.defaults,
                             clipboardHistory: context.history)
        await context.history.waitForInitialLoad()
        let recorder = ApplicationFocusRecorder(frontmostApplication: nil)
        let coordinator = AppCoordinator(
            model: model, shortcutSettings: ShortcutSettings(defaults: context.defaults),
            isAccessibilityTrusted: { true }, applicationFocus: recorder.focus
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        coordinator.toggleClipboard()
        defer { coordinator.hidePanel() }
        writeText("Untouched", to: context.pasteboard)
        let before = context.pasteboard.changeCount
        coordinator.performClipboardAction(.paste, entryID: entry.id, destination: nil)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(context.pasteboard.changeCount, before)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "Untouched")
        XCTAssertNotNil(model.latestFailure)
    }

    func testRevokedAccessFallsBackToPlainCopyAndDismissesWithoutPosting() async throws {
        let context = try makeContext()
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: context.defaults,
                             clipboardHistory: context.history)
        await context.history.waitForInitialLoad()
        var entry = clipboardEntry("Mint")
        entry.items[0].representations.append(.init(type: NSPasteboard.PasteboardType.html.rawValue, data: Data("<b>Mint</b>".utf8)))
        XCTAssertTrue(context.history.restore(entry))
        let previous = try XCTUnwrap(NSWorkspace.shared.runningApplications.first {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
        })
        let recorder = ApplicationFocusRecorder(frontmostApplication: previous)
        var focus = recorder.focus
        focus.postPaste = { _ in XCTFail("Accessibility was revoked"); return false }
        var allowed = true
        let coordinator = AppCoordinator(
            model: model, shortcutSettings: ShortcutSettings(defaults: context.defaults),
            isAccessibilityTrusted: { allowed }, applicationFocus: focus
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        coordinator.toggleClipboard()
        model.clipboardFilter = "mint"
        allowed = false
        coordinator.performClipboardAction(.pastePlainText, entryID: entry.id, destination: previous)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(coordinator.accessibilityPermissions.isGranted)
        XCTAssertTrue(model.clipboardFilter.isEmpty)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "Mint")
        XCTAssertNil(context.pasteboard.data(forType: .html))
        XCTAssertEqual(recorder.requests, [.snipSnap, .application(previous.processIdentifier)])
        await context.history.flushPersistence()
    }

    func testPasteRestoresPreviousAppAndDeliversTheSelectedEntry() async throws {
        let context = try makeContext()
        let entry = clipboardEntry("mint basil")
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: context.defaults,
                             clipboardHistory: context.history)
        await context.history.waitForInitialLoad()
        XCTAssertTrue(context.history.restore(entry))
        XCTAssertTrue(context.history.restore(clipboardEntry("cedar pine")))
        let previous = try XCTUnwrap(NSWorkspace.shared.runningApplications.first {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
        })
        let recorder = ApplicationFocusRecorder(frontmostApplication: previous)
        var focus = recorder.focus
        let posted = expectation(description: "Paste to the previous application")
        let pid = previous.processIdentifier
        focus.postPaste = { processID in
            XCTAssertEqual(processID, pid)
            posted.fulfill()
            return true
        }
        let coordinator = AppCoordinator(
            model: model, shortcutSettings: ShortcutSettings(defaults: context.defaults),
            isAccessibilityTrusted: { true }, applicationFocus: focus
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        coordinator.toggleClipboard()
        coordinator.performClipboardAction(.paste, entryID: entry.id, destination: previous)
        await fulfillment(of: [posted], timeout: 2)
        XCTAssertEqual(recorder.requests, [.snipSnap, .application(pid)])
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "mint basil")
        await context.history.flushPersistence()
    }
}
