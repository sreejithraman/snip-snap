import AppKit
import Carbon.HIToolbox
import SnipSnapCore
import XCTest
@testable import SnipSnap
@testable import SnipSnapPersistence

extension ClipboardHistoryTests {
    private func menuTitles(_ context: ClipboardEntryCommandContext, _ entry: ClipboardEntry) -> [[String]] {
        context.menu(for: entry).map { section in
            section.map { command in
                context.shortcut(for: command).map { "\(command.title) \($0.symbol)" } ?? command.title
            }
        }
    }

    func testClipboardContextMenuListsEveryActionWithItsShortcut() {
        var formatted = clipboardEntry("Mint")
        formatted.items[0].representations.append(
            .init(type: NSPasteboard.PasteboardType.html.rawValue, data: Data("<b>Mint</b>".utf8))
        )
        formatted.pinnedAt = .now
        var context = ClipboardEntryCommandContext(
            pasteTitle: "Paste in Notes", pasteOnReturn: true, handlesKeys: true,
            presentsEditors: true, canSelect: true, lists: [.inbox]
        )
        XCTAssertEqual(menuTitles(context, formatted), [
            ["Copy ⌥↩", "Paste in Notes ↩", "Paste as Plain Text ⌥⇧↩"],
            ["Preview ⌘Y", "Edit Text…"],
            ["Name Pin…", "Copy Pin Shortcut", "Unpin ⌘P", "Add to List"],
            ["Select ⌘↩"],
            ["Delete ⌥⌘⌫"],
        ])

        context.isSelecting = true
        context.isChosen = true
        context.chosenCount = 2
        context.chosenAreText = true
        XCTAssertEqual(menuTitles(context, formatted)[3], ["Deselect ⌘↩", "Merge… ⇧⌘M", "Paste in Order ⇧⌘↩"])
        context.chosenAreText = false
        XCTAssertEqual(menuTitles(context, formatted)[3], ["Deselect ⌘↩", "Paste in Order ⇧⌘↩"])

        // Without a destination, Return copies and nothing offers to paste.
        let plain = clipboardEntry("Cedar")
        context = ClipboardEntryCommandContext(
            pasteOnReturn: true, handlesKeys: true, presentsEditors: true, canSelect: true, lists: [.inbox]
        )
        XCTAssertEqual(menuTitles(context, plain), [
            ["Copy ↩"], ["Preview ⌘Y", "Edit Text…"], ["Pin ⌘P", "Add to List"], ["Select ⌘↩"], ["Delete ⌥⌘⌫"],
        ])
        XCTAssertEqual(context.rowActions(for: plain), [.preview, .togglePin(isPinned: false)])
        XCTAssertEqual(context.help(for: .preview), "Preview (⌘Y)")
    }

    func testClipboardRowActionsNamePasteWithTheKeyReturnRuns() {
        let entry = clipboardEntry("Cedar")
        var context = ClipboardEntryCommandContext(pasteTitle: "Paste in Notes", pasteOnReturn: true, handlesKeys: true)
        XCTAssertEqual(context.rowActions(for: entry), [
            .paste(title: "Paste in Notes"), .preview, .togglePin(isPinned: false),
        ])
        XCTAssertEqual(context.help(for: .paste(title: "Paste in Notes")), "Paste in Notes (↩)")
        context.pasteOnReturn = false
        XCTAssertEqual(context.help(for: .paste(title: "Paste in Notes")), "Paste in Notes (⌥↩)")
        XCTAssertEqual(context.help(for: .copy), "Copy (↩)")

        // Search rows have no keyboard selection, editors or multi-select.
        let search = ClipboardEntryCommandContext(pasteTitle: "Paste in Notes", lists: [.inbox])
        XCTAssertEqual(menuTitles(search, entry), [
            ["Copy", "Paste in Notes"], ["Preview"], ["Pin", "Add to List"], ["Delete"],
        ])
        XCTAssertEqual(search.help(for: .paste(title: "Paste in Notes")), "Paste in Notes")
    }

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
        XCTAssertEqual(ClipboardSearchResults(entries, query: " FINDer ").entries, [file])
        XCTAssertNil(ClipboardMatch(entry: file, query: "Finder").excerpt)
        XCTAssertEqual(ClipboardMatch(entry: file, query: "Report").excerpt.map { String($0.characters) }, "Report.pdf")
        XCTAssertEqual(ClipboardSearchResults(entries, query: "report").entries, [file])
        XCTAssertEqual(ClipboardSearchResults(entries, query: "mint").entries, [text])
        XCTAssertEqual(ClipboardSearchResults(entries, query: "   ").entries, entries)
        XCTAssertTrue(ClipboardSearchResults(entries, query: "pine").entries.isEmpty)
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
        XCTAssertEqual(key(.command), .toggleSelection)
        XCTAssertNil(key(.control))
        XCTAssertNil(key(.shift))
        XCTAssertEqual(ClipboardKey(code: UInt16(kVK_ANSI_KeypadEnter), modifiers: .numericPad,
                                    pasteOnReturn: true, canPaste: true), .perform(.paste))
        XCTAssertEqual(ClipboardKey(code: UInt16(kVK_ANSI_KeypadEnter), modifiers: [.numericPad, .command],
                                    pasteOnReturn: true, canPaste: true), .toggleSelection)
        XCTAssertEqual(ClipboardKey(code: UInt16(kVK_ANSI_KeypadEnter), modifiers: [.numericPad, .shift, .command],
                                    pasteOnReturn: true, canPaste: true), .pasteInOrder)
    }

    func testPasteKeyFollowsTheCommandLayoutWithoutChangingInputSources() throws {
        func key(_ layout: String) throws -> CGKeyCode? {
            let properties = [kTISPropertyInputSourceID as String: "com.apple.keylayout." + layout] as CFDictionary
            let sources = try XCTUnwrap(TISCreateInputSourceList(properties, true)?.takeRetainedValue())
            let source = try XCTUnwrap((sources as NSArray as? [TISInputSource])?.first)
            return ApplicationCommandKey.pasteKey(in: source)
        }
        XCTAssertEqual(try key("US"), CGKeyCode(kVK_ANSI_V))
        XCTAssertEqual(try key("Dvorak"), CGKeyCode(kVK_ANSI_Period))
        XCTAssertEqual(try key("DVORAK-QWERTYCMD"), CGKeyCode(kVK_ANSI_V))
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
        var frontmost = [ProcessInfo.processInfo.processIdentifier, target, target]
        var released = false
        var posted: [pid_t] = []
        let outcome = await ClipboardPasteDelivery.deliver(
            to: target, frontmost: { frontmost.removeFirst() }, isCurrent: { true },
            clipboardUnchanged: { true }, canPaste: { true },
            post: { posted.append($0); return true }, deadline: .now + .seconds(1),
            modifiersReleased: { defer { released = true }; return released }
        )
        XCTAssertEqual(outcome, .posted)
        XCTAssertEqual(posted, [target])
        XCTAssertTrue(frontmost.isEmpty)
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

    private func openClipboard(
        history: ClipboardHistory, defaults: UserDefaults,
        hasAccess: @escaping () -> Bool = { true },
        modifiersReleased: @escaping @MainActor @Sendable () -> Bool = { true },
        posted: XCTestExpectation? = nil
    ) async throws -> (
        AppModel, AppCoordinator, NSWindow, ApplicationFocusRecorder, NSRunningApplication
    ) {
        await history.waitForInitialLoad()
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults, clipboardHistory: history)
        let previous = try XCTUnwrap(NSWorkspace.shared.runningApplications.first {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
        })
        let recorder = ApplicationFocusRecorder(frontmostApplication: previous)
        var focus = recorder.focus
        focus.pasteModifiersReleased = modifiersReleased
        let pid = previous.processIdentifier
        focus.postPaste = { processID in
            guard let posted else { XCTFail("Unexpected paste"); return false }
            XCTAssertEqual(processID, pid)
            posted.fulfill()
            return true
        }
        let coordinator = AppCoordinator(
            model: model, shortcutSettings: ShortcutSettings(defaults: defaults),
            isAccessibilityTrusted: hasAccess, applicationFocus: focus
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        coordinator.toggleClipboard()
        return (model, coordinator, panel, recorder, previous)
    }

    func testIgnoringAnInternalWriteStillCapturesANewerCopy() async throws {
        let context = try makeContext()
        await context.history.waitForInitialLoad()
        writeText("Additional library", to: context.pasteboard)
        let internalChange = context.pasteboard.changeCount
        writeText("New external copy", to: context.pasteboard)
        context.history.ignoreCopy(on: context.pasteboard, changeCount: internalChange)
        context.history.poll()
        await context.history.waitForPendingCapture()
        XCTAssertEqual(context.history.entries.map(\.plainText), ["New external copy"])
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
        let (model, coordinator, panel, _, previous) = try await openClipboard(
            history: context.history, defaults: context.defaults
        )
        defer { coordinator.hidePanel() }
        writeText("Untouched", to: context.pasteboard)
        let before = context.pasteboard.changeCount
        coordinator.performClipboardAction(.paste, entryID: entry.id, destination: previous)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(context.pasteboard.changeCount, before)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "Untouched")
        XCTAssertNotNil(model.latestFailure)
    }

    func testRevokedAccessFallsBackToPlainCopyAndDismissesWithoutPosting() async throws {
        let context = try makeContext()
        var allowed = true
        let (model, coordinator, panel, recorder, previous) = try await openClipboard(
            history: context.history, defaults: context.defaults, hasAccess: { allowed }
        )
        var entry = clipboardEntry("Mint")
        entry.items[0].representations.append(.init(type: NSPasteboard.PasteboardType.html.rawValue, data: Data("<b>Mint</b>".utf8)))
        XCTAssertTrue(context.history.restore(entry))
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
        let posted = expectation(description: "Paste to the previous application")
        let (_, coordinator, panel, recorder, previous) = try await openClipboard(
            history: context.history, defaults: context.defaults, posted: posted
        )
        XCTAssertTrue(context.history.restore(entry))
        XCTAssertTrue(context.history.restore(clipboardEntry("cedar pine")))
        coordinator.performClipboardAction(.paste, entryID: entry.id, destination: previous)
        await fulfillment(of: [posted], timeout: 2)
        XCTAssertEqual(recorder.requests, [.snipSnap, .application(previous.processIdentifier)])
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "mint basil")
        await context.history.flushPersistence()
    }

    func testChangedDestinationCopiesWithoutActivatingEitherApplication() async throws {
        let context = try makeContext()
        let entry = clipboardEntry("mint basil")
        let (_, coordinator, panel, recorder, previous) = try await openClipboard(
            history: context.history, defaults: context.defaults
        )
        XCTAssertTrue(context.history.restore(entry))
        writeText("cedar pine", to: context.pasteboard)
        coordinator.clipboardDestination.application = .current
        coordinator.performClipboardAction(.paste, entryID: entry.id, destination: previous)
        XCTAssertEqual(recorder.requests, [.snipSnap])
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "mint basil")
        await context.history.flushPersistence()
    }

    func testMergedTextRespectsPauseSkipAndExclusionsWithoutSkippingTheNextExternalCopy() async throws {
        let context = try makeContext()
        let history = context.history
        let (model, coordinator, panel, _, _) = try await openClipboard(
            history: history, defaults: context.defaults, hasAccess: { false }
        )
        let original = clipboardEntry("keep")
        XCTAssertTrue(history.restore(original))
        history.setPaused(true)
        XCTAssertFalse(history.recordsMergedText)
        XCTAssertNotNil(model.writeClipboardEntry(clipboardEntry("paused"), feedback: .silent,
                                                  asPlainText: false, origin: .merge))
        XCTAssertEqual(context.pasteboard.string(forType: .string), "paused")
        history.setPaused(false)
        history.poll()
        let ownID = try XCTUnwrap(Bundle.main.bundleIdentifier)
        history.setExcludedApplication(ownID, name: "Tests")
        XCTAssertFalse(history.recordsMergedText)
        XCTAssertNotNil(model.writeClipboardEntry(clipboardEntry("excluded"), feedback: .silent,
                                                  asPlainText: false, origin: .merge))
        history.poll()
        history.setExcludedApplication(ownID, name: nil)
        history.setSkipsNextCopy(true)
        XCTAssertFalse(history.recordsMergedText)
        XCTAssertTrue(coordinator.performClipboardAction(.paste, entry: clipboardEntry("skipped"),
                                                         destination: nil, origin: .merge))
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "skipped")
        XCTAssertFalse(history.skipsNextCopy)
        history.poll()
        XCTAssertEqual(history.entries.map(\.id), [original.id])
        writeText("visible", to: context.pasteboard)
        history.poll()
        XCTAssertTrue(history.recordsMergedText)
        XCTAssertNotNil(model.writeClipboardEntry(clipboardEntry("merged"), feedback: .silent,
                                                  asPlainText: false, origin: .merge))
        history.poll()
        await history.flushPersistence()
        let saved = try await ClipboardHistoryStore(url: context.storeURL).load()
        XCTAssertEqual(saved.entries.map(\.text), ["merged", "visible", "keep"])
    }

    func testSequenceShortcutYieldsToConfiguredShortcutsAndRecording() async throws {
        let context = try makeContext()
        let (_, coordinator, panel, _, _) = try await openClipboard(history: context.history, defaults: context.defaults)
        let settings = coordinator.shortcutSettings
        XCTAssertTrue(ClipboardSequencePanel.canUseShortcut(in: settings))
        let defaults = settings.configuration
        var conflict = defaults
        conflict.toggleClipboard = .keyChord(ClipboardSequencePanel.advanceKey)
        settings.save(conflict)
        XCTAssertFalse(ClipboardSequencePanel.canUseShortcut(in: settings))
        settings.save(defaults)
        let entries = ["first", "second"].map(clipboardEntry)
        for entry in entries { XCTAssertTrue(context.history.restore(entry)) }
        XCTAssertTrue(coordinator.startClipboardSequence(entries, destination: nil))
        XCTAssertFalse(panel.isVisible)
        let queue = try XCTUnwrap(coordinator.clipboardSequence)
        let recorder = NSObject()
        ShortcutRecordingState.begin(recorder)
        defer { ShortcutRecordingState.end(recorder) }
        XCTAssertFalse(ClipboardSequencePanel.canUseShortcut(in: settings))
        XCTAssertNil(coordinator.clipboardSequence)
        queue.advance()
        XCTAssertEqual(context.pasteboard.string(forType: .string), "first")
        await context.history.flushPersistence()
    }

    func testSequenceRechecksUndeliveredEntriesWhileWaitingForModifiers() async throws {
        let context = try makeContext()
        var held = true
        var checked = false
        let (_, coordinator, panel, _, previous) = try await openClipboard(
            history: context.history, defaults: context.defaults,
            modifiersReleased: { checked = true; return !held }
        )
        let entries = ["first", "second", "third"].map(clipboardEntry)
        for entry in entries { XCTAssertTrue(context.history.restore(entry)) }
        XCTAssertTrue(coordinator.startClipboardSequence(entries, destination: previous))
        XCTAssertFalse(panel.isVisible)
        try await waitUntil { checked }
        context.history.delete(id: entries[2].id)
        held = false
        try await waitUntil { coordinator.clipboardSequence == nil }
        XCTAssertEqual(context.pasteboard.string(forType: .string), "first")
        await context.history.flushPersistence()
    }

    func testFailedNextWriteReportsFailureEvenAfterClearingTheClipboard() async throws {
        let entries = ["first", "next", "last"].map(clipboardEntry)
        let context = try makeContext(persistedEntries: entries)
        await context.history.waitForInitialLoad()
        writeText("first", to: context.pasteboard)
        let before = context.pasteboard.changeCount
        var stops: [ClipboardSequence.Stop] = []
        let queue = ClipboardSequence(
            entries: entries, history: context.history, destination: nil,
            focus: ApplicationFocusRecorder(frontmostApplication: nil).focus,
            controls: nil, canPaste: { false },
            write: { entry, expected in
                XCTAssertEqual(entry.id, entries[1].id)
                XCTAssertEqual(expected, before)
                context.pasteboard.clearContents()
                return nil
            },
            onStop: { stops.append($0) }
        )
        queue.start(firstChangeCount: before, deadline: .now)
        queue.advance()
        queue.advance()
        XCTAssertNotEqual(context.pasteboard.changeCount, before)
        XCTAssertEqual(stops, [.writeFailed])
        XCTAssertFalse(queue.isWaiting)
    }

    func testSequenceOnlyPastesWhenRequestedAndUsesTheChosenOrder() async throws {
        let context = try makeContext()
        let posted = expectation(description: "One paste per selected entry")
        posted.expectedFulfillmentCount = 3
        let (_, coordinator, panel, recorder, previous) = try await openClipboard(
            history: context.history, defaults: context.defaults, posted: posted
        )
        let entries = ["first", "second", "third"].map(clipboardEntry)
        for entry in entries { XCTAssertTrue(context.history.restore(entry)) }
        XCTAssertTrue(coordinator.startClipboardSequence([entries[1], entries[2], entries[0]], destination: previous))
        XCTAssertFalse(panel.isVisible)
        let queue = try XCTUnwrap(coordinator.clipboardSequence)
        try await waitUntil { queue.isWaiting }
        XCTAssertEqual(context.pasteboard.string(forType: .string), "second")
        queue.advance()
        queue.advance()
        try await waitUntil { queue.isWaiting }
        XCTAssertEqual(context.pasteboard.string(forType: .string), "third")
        queue.advance()
        await fulfillment(of: [posted], timeout: 3)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "first")
        XCTAssertNil(coordinator.clipboardSequence)
        XCTAssertEqual(recorder.requests, [.snipSnap, .application(previous.processIdentifier)])
        await context.history.flushPersistence()
    }

    func testSequenceStopsOnNewCopyTargetChangeOrPanelReopen() async throws {
        for cause in ["copy", "application", "reopen", "library", "deleted", "cancel", "permission"] {
            let context = try makeContext()
            var allowed = true
            let posted = expectation(description: "Only the first item may paste before \(cause)")
            let (_, coordinator, panel, _, previous) = try await openClipboard(
                history: context.history, defaults: context.defaults, hasAccess: { allowed }, posted: posted
            )
            let entries = ["first", "second", "third"].map(clipboardEntry)
            for entry in entries { XCTAssertTrue(context.history.restore(entry)) }
            XCTAssertTrue(coordinator.startClipboardSequence(entries, destination: previous))
            XCTAssertFalse(panel.isVisible)
            let queue = try XCTUnwrap(coordinator.clipboardSequence)
            try await waitUntil { queue.isWaiting }
            await fulfillment(of: [posted], timeout: 2)
            switch cause {
            case "copy": writeText("newer", to: context.pasteboard)
            case "application": queue.applicationActivated(.current)
            case "reopen": coordinator.toggleClipboard()
            case "library": coordinator.libraryDidChange()
            case "deleted": context.history.delete(id: entries[2].id)
            case "permission": allowed = false
            default: queue.stop()
            }
            let count = context.pasteboard.changeCount
            queue.advance()
            XCTAssertNil(coordinator.clipboardSequence, cause)
            XCTAssertEqual(context.pasteboard.changeCount, count, cause)
            XCTAssertEqual(context.pasteboard.string(forType: .string), cause == "copy" ? "newer" : "first", cause)
            coordinator.hidePanel()
            await context.history.flushPersistence()
        }
    }

    func testManualSequenceNeverPostsAndRejectsEditedPendingEntries() async throws {
        let context = try makeContext()
        let (_, coordinator, panel, _, _) = try await openClipboard(
            history: context.history, defaults: context.defaults, hasAccess: { false }
        )
        let entries = ["first", "second", "third"].map(clipboardEntry)
        for entry in entries { XCTAssertTrue(context.history.restore(entry)) }
        XCTAssertTrue(coordinator.startClipboardSequence(entries, destination: nil))
        XCTAssertFalse(panel.isVisible)
        let queue = try XCTUnwrap(coordinator.clipboardSequence)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "first")
        queue.advance()
        XCTAssertEqual(context.pasteboard.string(forType: .string), "second")
        try await context.history.editText(of: entries[2], to: "changed")
        queue.advance()
        XCTAssertNil(coordinator.clipboardSequence)
        XCTAssertEqual(context.pasteboard.string(forType: .string), "second")
        await context.history.flushPersistence()
    }
}
