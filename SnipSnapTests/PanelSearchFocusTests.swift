import XCTest
import SnipSnapCore
import AppKit
import SwiftUI
@testable import SnipSnap
@testable import SnipSnapPersistence

extension PanelTests {
    @MainActor
    func testGlobalSearchUsesOneScrollViewForSavedAndClipboardResults() async throws {
        let clipboardEntry = ClipboardEntry(
            sourceApplication: "Tests",
            items: [
                ClipboardPayloadItem(
                    representations: [
                        ClipboardRepresentation(
                            type: NSPasteboard.PasteboardType.string.rawValue,
                            data: Data("shared search term".utf8)
                        )
                    ]
                )
            ]
        )
        let clipboardURL = try storeURL()
            .deletingLastPathComponent()
            .appendingPathComponent("clipboard.json")
        try await ClipboardHistoryStore(url: clipboardURL).save(ClipboardHistoryState(entries: [clipboardEntry]))

        let pasteboard = NSPasteboard(
            name: .init("world.sree.snipsnap.panel-search-tests.\(UUID().uuidString)")
        )
        let defaultsName = "Snip SnapPanelSearchTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer {
            pasteboard.releaseGlobally()
            defaults.removePersistentDomain(forName: defaultsName)
        }
        let history = ClipboardHistory(
            pasteboard: pasteboard,
            defaults: defaults,
            storeURL: clipboardURL
        )
        await history.waitForInitialLoad()

        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: try storeURL()),
            defaults: defaults,
            clipboardHistory: history
        )
        _ = await model.add(content: "shared search term", origin: .quickEntry)
        model.query = "shared search term"
        XCTAssertEqual(model.filteredSnips.count, 1)
        XCTAssertEqual(model.clipboardSearchMatches.map(\.id), [clipboardEntry.id])
        let settings = ShortcutSettings(defaults: defaults)
        let rootView = ContentView(
            coordinator: AppCoordinator(
                model: model, shortcutSettings: settings, accessibilitySetupDefaults: isolatedDefaults()
            ),
            fileDropController: PanelFileDropController(),
            dragSessionController: PanelDragSessionController()
        )
        .environmentObject(model)
        .environmentObject(settings)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(x: 0, y: 0, width: 760, height: 760)
        let window = NSWindow(contentRect: hostingView.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = hostingView

        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        await Task.yield()
        hostingView.layoutSubtreeIfNeeded()

        XCTAssertEqual(scrollViews(in: hostingView).count, 1)
        processLifetimePanelSearchWindows.append(window)
    }

    @MainActor
    func testGlobalSearchRefreshesWhenClipboardHistoryChanges() async throws {
        let defaultsName = "Snip SnapLiveClipboardSearchTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let pasteboard = NSPasteboard(
            name: .init("world.sree.snipsnap.live-clipboard-search-tests.\(UUID().uuidString)")
        )
        let history = ClipboardHistory(
            pasteboard: pasteboard,
            defaults: defaults,
            storeURL: try storeURL().deletingLastPathComponent().appendingPathComponent("clipboard.json")
        )
        await history.waitForInitialLoad()
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults,
            clipboardHistory: history
        )
        model.enterSearch()
        model.query = "live clipboard match"
        let settings = ShortcutSettings(defaults: defaults)
        let rootView = ContentView(
            coordinator: AppCoordinator(
                model: model, shortcutSettings: settings, accessibilitySetupDefaults: isolatedDefaults()
            ),
            fileDropController: PanelFileDropController(),
            dragSessionController: PanelDragSessionController()
        )
        .environmentObject(model)
        .environmentObject(settings)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(x: 0, y: 0, width: 760, height: 760)
        let window = NSWindow(contentRect: hostingView.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = hostingView
        defer {
            pasteboard.releaseGlobally()
            defaults.removePersistentDomain(forName: defaultsName)
            processLifetimePanelSearchWindows.append(window)
        }

        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(scrollViews(in: hostingView).count, 0)

        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("live clipboard match", forType: .string))
        history.captureNow(from: pasteboard)
        await history.waitForPendingCapture()
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.clipboardSearchMatches.count, 1)
        XCTAssertEqual(scrollViews(in: hostingView).count, 1)

        let entry = try XCTUnwrap(history.entries.first)
        history.delete(id: entry.id)
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertTrue(model.clipboardSearchMatches.isEmpty)
        XCTAssertEqual(scrollViews(in: hostingView).count, 0)
    }

    @MainActor
    func testSearchKeepsFocusAfterSaveLeavesNoResults() async throws {
        let snip = Snip(content: "Plan the quokkaword trip", origin: .quickEntry, listID: SnipList.inboxID)
        let fixture = try await makeHostedPanel(snips: [snip], searchQuery: "quokkaword")
        defer { fixture.close() }

        let editor = try await openEditor(for: snip, in: fixture)
        replaceText(in: editor, with: "Plan the beach trip")
        try pressEditorShortcut(.save, in: fixture)
        try await waitForEditorToClose(in: fixture)

        XCTAssertEqual(fixture.model.snips.map(\.content), ["Plan the beach trip"])
        XCTAssertTrue(fixture.model.isSearchExpanded)
        XCTAssertTrue(fixture.model.filteredSnips.isEmpty && fixture.model.clipboardSearchMatches.isEmpty)
        let searchField = try XCTUnwrap(findTextField(in: fixture.hostingView, placeholder: "Search"))
        let searchFieldEditor = try XCTUnwrap(
            fixture.panel.firstResponder as? NSTextView,
            "Focus must stay in search when a save leaves no results."
        )
        XCTAssertTrue((searchFieldEditor.delegate as AnyObject?) === searchField)
        searchFieldEditor.insertText(
            "s",
            replacementRange: NSRange(location: searchFieldEditor.string.utf16.count, length: 0)
        )
        XCTAssertEqual(fixture.model.query, "quokkawords")
    }

    @MainActor
    func testCancelInSearchWithResultsReturnsFocusToTheList() async throws {
        let snip = Snip(content: "Plan the quokkaword trip", origin: .quickEntry, listID: SnipList.inboxID)
        let fixture = try await makeHostedPanel(snips: [snip], searchQuery: "quokkaword")
        defer { fixture.close() }

        _ = try await openEditor(for: snip, in: fixture)
        try pressEditorShortcut(.cancel, in: fixture)
        try await waitForEditorToClose(in: fixture)

        XCTAssertTrue(fixture.model.isSearchExpanded)
        XCTAssertEqual(fixture.model.filteredSnips.map(\.id), [snip.id])
        try await assertListHasFocus(in: fixture, listing: snip)
    }

    @MainActor
    func testSaveWithSearchClosedReturnsFocusToTheList() async throws {
        let snip = Snip(content: "Plan the quokkaword trip", origin: .quickEntry, listID: SnipList.inboxID)
        let fixture = try await makeHostedPanel(snips: [snip], searchQuery: nil)
        defer { fixture.close() }

        let editor = try await openEditor(for: snip, in: fixture)
        replaceText(in: editor, with: "Plan the beach trip")
        try pressEditorShortcut(.save, in: fixture)
        try await waitForEditorToClose(in: fixture)

        XCTAssertEqual(fixture.model.snips.map(\.content), ["Plan the beach trip"])
        XCTAssertFalse(fixture.model.isSearchExpanded)
        try await assertListHasFocus(in: fixture, listing: snip)
    }

    @MainActor
    func testSaveInSearchWithResultsLeftReturnsFocusToTheList() async throws {
        let snip = Snip(content: "Plan the quokkaword trip", origin: .quickEntry, listID: SnipList.inboxID)
        let fixture = try await makeHostedPanel(snips: [snip], searchQuery: "quokkaword")
        defer { fixture.close() }

        let editor = try await openEditor(for: snip, in: fixture)
        replaceText(in: editor, with: "Plan the quokkaword beach trip")
        try pressEditorShortcut(.save, in: fixture)
        try await waitForEditorToClose(in: fixture)

        XCTAssertEqual(fixture.model.snips.map(\.content), ["Plan the quokkaword beach trip"])
        XCTAssertTrue(fixture.model.isSearchExpanded)
        XCTAssertEqual(fixture.model.filteredSnips.map(\.id), [snip.id])
        try await assertListHasFocus(in: fixture, listing: snip)
    }

    @MainActor
    private func clickPanel(at center: NSPoint, in fixture: HostedPanelFixture) throws {
        func click(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: fixture.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        let down = try click(.leftMouseDown)
        NSApp.postEvent(try click(.leftMouseUp), atStart: true)
        fixture.panel.sendEvent(down)
    }

    @MainActor
    func testGlobalSearchOpensClipboardImageFromItsThumbnailWithoutCopying() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: "kitche")
        defer { fixture.close() }
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        let entry = ClipboardEntry(sourceApplication: "Test Kitchen", items: [.init(representations: [
            .init(type: NSPasteboard.PasteboardType.tiff.rawValue, data: try XCTUnwrap(image.tiffRepresentation))
        ])])
        XCTAssertTrue(fixture.model.clipboardHistory.restore(entry))
        XCTAssertEqual(fixture.model.clipboardSearchMatches.map(\.id), [entry.id])
        let before = fixture.pasteboard.changeCount
        fixture.coordinator.focusPanelSearch()
        let editor = try await searchEditor(in: fixture)
        let caret = NSRange(location: editor.string.utf16.count, length: 0)
        editor.setSelectedRange(caret)

        // The only result has one image. Locate its scrolling attachment strip after decoding finishes.
        let side = AttachmentPreviewMetrics.side
        func strip() -> NSScrollView? {
            scrollViews(in: fixture.hostingView).first { $0.bounds.height == side }
        }
        let deadline = Date().addingTimeInterval(2)
        while strip() == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let tile = try XCTUnwrap(strip())
        try clickPanel(at: tile.convert(NSPoint(x: side / 2, y: side / 2), to: nil), in: fixture)

        let dialogs = fixture.coordinator.panelDialogs
        let openedBy = Date().addingTimeInterval(2)
        while !dialogs.isPresented, Date() < openedBy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(dialogs.isPresented)
        fixture.coordinator.dismissPanelDialog(id: .clipboardPreview)
        XCTAssertFalse(dialogs.isPresented)
        XCTAssertTrue(fixture.model.isSearchExpanded)
        XCTAssertEqual(fixture.model.query, "kitche")
        let restored = try await searchEditor(in: fixture)
        XCTAssertEqual(restored.selectedRange(), caret)
        fixture.panel.sendEvent(try panelKeyEvent("n", keyCode: 45, modifiers: [], in: fixture))
        XCTAssertEqual(fixture.model.query, "kitchen")
        XCTAssertEqual(fixture.pasteboard.changeCount, before)
    }

    @MainActor
    private func scrolledToFinalClipboardRow(in fixture: HostedPanelFixture) async throws -> (lastRow: CGFloat, paneBottom: CGFloat, viewport: CGRect) {
        let host = fixture.hostingView
        let scroll = try XCTUnwrap(scrollViews(in: host).max { $0.bounds.height < $1.bounds.height })
        let viewport = scroll.convert(scroll.bounds, to: nil)
        let paneBottom = AppWindowDefaults.effectGutter
        XCTAssertEqual(viewport.minY, paneBottom, accuracy: 1, "History must reach the bottom of the page")

        // Row frames are reported in bottom-up window coordinates for Command-number shortcuts.
        func rowFrames(in view: NSView) -> [CGRect] {
            if view is SnipListWindowFrameReaderView { return [view.convert(view.bounds, to: nil)] }
            return view.subviews.flatMap(rowFrames)
        }
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.bounds.height, viewport.height)
        var last = CGFloat.nan
        _ = await layOut(host) {
            let end = document.isFlipped ? document.bounds.maxY - scroll.contentView.bounds.height : 0
            scroll.contentView.scroll(to: CGPoint(x: 0, y: end))
            scroll.reflectScrolledClipView(scroll.contentView)
            guard let lowest = rowFrames(in: document).map(\.minY).min(), lowest < viewport.midY else { return false }
            let settled = lowest == last
            last = lowest
            return settled
        }
        return (last, paneBottom, viewport)
    }

    @MainActor
    func testClipboardRowsUseTheFullHeight() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        for number in 1...12 {
            let entry = ClipboardEntry(items: [ClipboardEntry.textPayload("Entry \(number)")])
            XCTAssertTrue(fixture.model.clipboardHistory.restore(entry))
        }
        fixture.model.showClipboard()
        _ = try await clipboardEditor(in: fixture)

        let open = try await scrolledToFinalClipboardRow(in: fixture)
        XCTAssertLessThan(
            open.lastRow, open.paneBottom + PanelControlMetrics.inlineEntryBaseHeight,
            "Without a composer, the final row must not leave room for one"
        )
        XCTAssertGreaterThanOrEqual(open.lastRow, open.paneBottom)
        await fixture.model.clipboardHistory.flushPersistence()
    }

    @MainActor
    private func click(_ point: NSPoint, modifiers: NSEvent.ModifierFlags = [], in fixture: HostedPanelFixture) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: fixture.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        let down = try event(.leftMouseDown)
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        fixture.panel.sendEvent(down)
    }

    /// Clicks an item on the rail, counting down from Clipboard, which is level with the top of the page.
    @MainActor
    private func clickRail(item: Int, in fixture: HostedPanelFixture) throws {
        let header = PanelControlMetrics.floatingRowHeight + SnipSnapSpacing.relatedContent
        try clickPanel(at: NSPoint(
            x: AppWindowDefaults.effectGutter + PanelRailMetrics.width / 2,
            y: fixture.panel.frame.height - AppWindowDefaults.effectGutter - header
                - PanelRailMetrics.itemHeight * (CGFloat(item) + 0.5)
        ), in: fixture)
    }

    @MainActor
    func testLeavingTheClipboardFilterGivesTheListKeyboardFocus() async throws {
        let snip = Snip(content: "Call the venue", origin: .quickEntry)
        let fixture = try await makeHostedPanel(snips: [snip], searchQuery: nil)
        defer { fixture.close() }
        // The rail clicks a button; a swipe selects the page directly.
        for byRail in [true, false] {
            fixture.model.showClipboard()
            _ = try await clipboardEditor(in: fixture)
            if byRail {
                try clickRail(item: 1, in: fixture)
            } else {
                PanelTabPage.list(SnipList.inboxID).select(in: fixture.model)
            }
            try await settle("Inbox to open") {
                !fixture.model.isShowingClipboard && fixture.panel.listKeyTarget != nil
            }
            try await Task.sleep(for: .milliseconds(100))
            try await assertListHasFocus(in: fixture, listing: snip)
        }
    }

    @MainActor
    func testChangingListsLeavesFocusInAnOpenListEditor() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let created = await fixture.model.createList(name: "Work", systemImage: "briefcase")
        XCTAssertTrue(created)
        func focusedPlaceholder() -> String? {
            ((fixture.panel.firstResponder as? NSTextView)?.delegate as? NSTextField)?.placeholderString
        }
        fixture.coordinator.presentRailList(.create([]))
        try await settle("the list name to take focus") { focusedPlaceholder() == "List name" }
        fixture.model.selectList(.inbox)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.model.activeListID, SnipList.inboxID)
        XCTAssertEqual(focusedPlaceholder(), "List name")
    }

    /// Offers a press to the page's click-away recognizer and, if it accepts, finishes the click.
    /// Returns whether the page accepted the press.
    /// AppKit doesn't complete a synthetic click's gestures in the background test host.
    @MainActor
    private func clickBlank(at point: NSPoint, in fixture: HostedPanelFixture) throws -> Bool {
        let recognizer = try XCTUnwrap(
            fixture.hostingView.gestureRecognizers.first { $0.delegate is PanelCardInteractionController }
        )
        let controller = try XCTUnwrap(recognizer.delegate as? PanelCardInteractionController)
        let press = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: fixture.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        guard controller.gestureRecognizer(recognizer, shouldAttemptToRecognizeWith: press) else { return false }
        controller.clearSelectionIfClickAway(atWindowPoint: point)
        return true
    }

    @MainActor
    func testClickingBehindTheDeletePromptKeepsTheSelection() async throws {
        let snip = Snip(content: "Call the venue", origin: .quickEntry)
        let fixture = try await makeHostedPanel(snips: [snip], searchQuery: nil)
        defer { fixture.close() }
        let created = await fixture.model.createList(name: "Work", systemImage: "briefcase")
        XCTAssertTrue(created)
        let work = try XCTUnwrap(fixture.model.lists.last)
        fixture.model.selectList(.inbox)
        try await settle("Inbox to open") { fixture.panel.listKeyTarget != nil }
        fixture.model.selection = [snip.id]
        fixture.coordinator.presentRailList(.delete(work))
        let session = try XCTUnwrap(fixture.coordinator.panelDialogs.railList)
        try await Task.sleep(for: .milliseconds(250))

        // Blank space near the bottom of the page, below the prompt.
        let blank = NSPoint(x: fixture.panel.frame.width - 80, y: AppWindowDefaults.effectGutter + 70)
        XCTAssertFalse(try clickBlank(at: blank, in: fixture), "The prompt covers the page")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.model.selection, [snip.id])
        fixture.coordinator.dismissRailList(session)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(fixture.model.selection, [snip.id], "Cancel keeps the selection")

        XCTAssertTrue(try clickBlank(at: blank, in: fixture), "The page takes clicks again")
    }

    @MainActor
    func testAClipboardEditKeepsItsPageAndText() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let model = fixture.model
        let history = model.clipboardHistory
        let entry = ClipboardEntry(items: [ClipboardEntry.textPayload("mint tea")])
        XCTAssertTrue(history.restore(entry))
        model.showClipboard()
        _ = try await clipboardEditor(in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(
            with: try panelKeyEvent("e", keyCode: 14, modifiers: .command, in: fixture)
        ))
        replaceText(in: try await inlineEditor(placeholder: "Clipboard text", in: fixture), with: "mint basil")
        try await Task.sleep(for: .milliseconds(50))

        let attempts: [(String, () throws -> Void)] = [
            ("rail", { try self.clickRail(item: 1, in: fixture) }),
            ("hover-open", { model.selectList(.inbox, preservingSelection: true) }),
            ("swipe", { PanelTabPage.list(SnipList.inboxID).select(in: model) }),
            ("search", { model.enterSearch() }),
            ("search text", { model.query = "mint" }),
            ("search shortcut", { fixture.coordinator.focusPanelSearch() }),
            ("search request", { fixture.coordinator.panelFocusRequests.send(.search) }),
            ("composer request", { fixture.coordinator.panelFocusRequests.send(.inlineEntry) }),
            ("Clipboard shortcut", { fixture.coordinator.toggleClipboard() }),
            ("hide and show", {
                fixture.coordinator.togglePanel()
                fixture.coordinator.togglePanel()
            }),
        ]
        for (name, attempt) in attempts {
            try attempt()
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(model.editingClipboardEntryID, entry.id, name)
            XCTAssertTrue(model.isShowingClipboard, name)
            XCTAssertFalse(model.isSearchExpanded, name)
            XCTAssertTrue(fixture.panel.isVisible, name)
            XCTAssertEqual(
                findTextField(in: fixture.hostingView, placeholder: "Clipboard text")?.stringValue, "mint basil", name
            )
        }
        XCTAssertFalse(model.canLeaveLibrary, "An account switch would drop the text")
        XCTAssertThrowsError(try model.beginCLIScopeChange())

        fixture.panel.makeFirstResponder(findTextField(in: fixture.hostingView, placeholder: "Clipboard text"))
        fixture.panel.sendEvent(try panelKeyEvent(.return, keyCode: 36, modifiers: [], in: fixture))
        try await settle("the edit saves") { history.entry(id: entry.id)?.text == "mint basil" }
        try await settle("the edit ends") { model.editingClipboardEntryID == nil }
        XCTAssertTrue(model.canLeaveLibrary)
        model.selectList(.inbox)
        XCTAssertFalse(model.isShowingClipboard, "Lists open again once the edit ends")
        await history.flushPersistence()
    }

    @MainActor
    func testTypingJustAfterClickingClipboardKeepsTheFirstCharacters() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        // The rail button can take focus during mouse tracking. Selecting the model directly misses it.
        try clickRail(item: 0, in: fixture)
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertTrue(fixture.model.isShowingClipboard)
        for (key, code) in zip("mint", [UInt16(46), 34, 45, 17]) {
            fixture.panel.sendEvent(try panelKeyEvent(KeyEquivalent(key), keyCode: code, modifiers: [], in: fixture))
        }
        let editor = try await clipboardEditor(in: fixture)
        XCTAssertEqual(editor.string, "mint")
        XCTAssertEqual(fixture.model.clipboardFilter, "mint")
        XCTAssertTrue(fixture.model.query.isEmpty)
    }

    @MainActor
    func testFirstFilterKeyUsesTheMountedEditorEvenBeforeFocusArrives() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        fixture.model.showClipboard()
        _ = try await clipboardEditor(in: fixture)
        // Reproduce the brief gap after a tab click deterministically, including on a warm launch.
        XCTAssertTrue(fixture.panel.makeFirstResponder(nil))
        XCTAssertTrue(fixture.panel.firstResponder === fixture.panel)
        let key = try panelKeyEvent("m", keyCode: 46, modifiers: [], in: fixture)
        fixture.panel.sendEvent(key)
        let editor = try XCTUnwrap(fixture.panel.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, "m")
        XCTAssertTrue(fixture.model.query.isEmpty)

        // The old field is still mounted until the next update when global Search opens.
        XCTAssertTrue(fixture.panel.makeFirstResponder(nil))
        fixture.model.clipboardFilter = ""
        fixture.model.enterSearch()
        fixture.panel.sendEvent(key)
        XCTAssertFalse(fixture.panel.firstResponder === editor)
        XCTAssertEqual(fixture.model.clipboardFilter, "")
    }

    @MainActor
    private func clipboardEditor(in fixture: HostedPanelFixture) async throws -> NSTextView {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if fixture.panel.clipboardKeyTarget != nil,
               let editor = fixture.panel.firstResponder as? NSTextView,
               let field = findTextField(in: fixture.hostingView, placeholder: "Filter Clipboard"),
               (editor.delegate as AnyObject?) === field {
                return editor
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(nil, "The Clipboard key target and its filter must be ready together.")
    }

    @MainActor
    func testClipboardFiltersInPlaceAndRoutesNavigationFromFieldEditor() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        for text in ["mint basil", "mint tea", "cedar pine"] {
            let entry = ClipboardEntry(items: [.init(representations: [
                .init(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(text.utf8))
            ])])
            XCTAssertTrue(fixture.model.clipboardHistory.restore(entry))
        }
        fixture.model.showClipboard()
        let editor = try await clipboardEditor(in: fixture)
        let enter = try panelKeyEvent(.return, keyCode: 36, modifiers: [], in: fixture)
        replaceText(in: editor, with: "no matches")
        try await Task.sleep(for: .milliseconds(100))
        fixture.panel.sendEvent(enter)
        XCTAssertTrue(fixture.panel.isVisible)
        XCTAssertEqual(fixture.pasteboard.string(forType: .string), "cedar pine")
        fixture.panel.sendEvent(try panelKeyEvent(.escape, keyCode: 53, modifiers: [], in: fixture))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(editor.string, "")
        XCTAssertTrue(fixture.panel.isVisible)
        replaceText(in: editor, with: "mint")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(fixture.model.isSearchExpanded)
        XCTAssertTrue(fixture.model.query.isEmpty)
        fixture.panel.sendEvent(try panelKeyEvent(.downArrow, keyCode: 125, modifiers: [.numericPad, .function], in: fixture))
        fixture.panel.sendEvent(enter)
        XCTAssertFalse(fixture.panel.isVisible)
        XCTAssertEqual(fixture.pasteboard.string(forType: .string), "mint basil")
        await fixture.model.clipboardHistory.flushPersistence()
    }

    @MainActor
    func testRapidExitFromGlobalSearchKeepsClipboardKeyboardRouting() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let entry = ClipboardEntry(items: [.init(representations: [
            .init(type: NSPasteboard.PasteboardType.string.rawValue, data: Data("mint basil".utf8))
        ])])
        XCTAssertTrue(fixture.model.clipboardHistory.restore(entry))
        fixture.model.showClipboard()
        _ = try await clipboardEditor(in: fixture)

        try await exitGlobalSearch(in: fixture, after: .milliseconds(70))
        _ = try await clipboardEditor(in: fixture)
        let before = fixture.pasteboard.changeCount
        fixture.panel.sendEvent(try panelKeyEvent(.return, keyCode: 36, modifiers: [], in: fixture))
        XCTAssertFalse(fixture.panel.isVisible)
        XCTAssertNotEqual(fixture.pasteboard.changeCount, before)
        XCTAssertEqual(fixture.pasteboard.string(forType: .string), "mint basil")
        await fixture.model.clipboardHistory.flushPersistence()
    }

    @MainActor
    func testRapidExitFromGlobalSearchKeepsSavedListKeyboardRouting() async throws {
        let first = Snip(createdAt: Date(timeIntervalSince1970: 2), content: "cedar", origin: .quickEntry)
        let match = Snip(createdAt: Date(timeIntervalSince1970: 1), content: "mint", origin: .quickEntry)
        let fixture = try await makeHostedPanel(snips: [first, match], searchQuery: nil)
        defer { fixture.close() }
        let before = fixture.pasteboard.changeCount
        try await exitGlobalSearch(in: fixture, after: .milliseconds(70))
        try await assertListHasFocus(in: fixture, listing: first)
        XCTAssertEqual(fixture.pasteboard.changeCount, before)
    }

    @MainActor
    func testLeavingSettledClipboardOnlySearchResultsRestoresInboxNavigation() async throws {
        let first = Snip(createdAt: Date(timeIntervalSince1970: 2), content: "cedar", origin: .quickEntry)
        let second = Snip(createdAt: Date(timeIntervalSince1970: 1), content: "birch", origin: .quickEntry)
        let fixture = try await makeHostedPanel(snips: [first, second], searchQuery: nil)
        defer { fixture.close() }
        let entry = ClipboardEntry(items: [.init(representations: [
            .init(type: NSPasteboard.PasteboardType.string.rawValue, data: Data("mint tea".utf8))
        ])])
        XCTAssertTrue(fixture.model.clipboardHistory.restore(entry))
        let before = fixture.pasteboard.changeCount
        try await exitGlobalSearch(in: fixture, after: .milliseconds(500)) {
            XCTAssertTrue(fixture.model.filteredSnips.isEmpty)
            XCTAssertEqual(fixture.model.clipboardSearchMatches.map(\.id), [entry.id])
            XCTAssertNil(fixture.panel.listKeyTarget)
        }
        try await assertListHasFocus(in: fixture, listing: first)
        fixture.panel.sendEvent(try panelKeyEvent(.downArrow, keyCode: 125, modifiers: [.numericPad, .function], in: fixture))
        XCTAssertEqual(fixture.model.selection, [second.id])
        XCTAssertEqual(fixture.pasteboard.changeCount, before)
        await fixture.model.clipboardHistory.flushPersistence()
    }

    @MainActor
    private func searchEditor(in fixture: HostedPanelFixture) async throws -> NSTextView {
        let deadline = Date().addingTimeInterval(2)
        var field = findTextField(in: fixture.hostingView, placeholder: "Search")
        while field?.currentEditor() == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
            field = findTextField(in: fixture.hostingView, placeholder: "Search")
        }
        return try XCTUnwrap(field?.currentEditor() as? NSTextView)
    }

    @MainActor
    private func exitGlobalSearch(
        in fixture: HostedPanelFixture, after delay: Duration, checkResults: () -> Void = {}
    ) async throws {
        fixture.coordinator.focusPanelSearch()
        let search = try await searchEditor(in: fixture)
        replaceText(in: search, with: "m")
        try await Task.sleep(for: delay)
        XCTAssertEqual(fixture.model.query, "m")
        let results = try XCTUnwrap(fixture.panel.searchKeyTarget)
        XCTAssertTrue(results.window === fixture.panel)
        checkResults()
        fixture.panel.sendEvent(try panelKeyEvent(.escape, keyCode: 53, modifiers: [], in: fixture))
        // Keep the departing view alive so this checks actual detachment.
        // AppKit can detach Search and give a view keyboard focus on separate turns.
        for _ in 0..<200 {
            if results.window == nil, fixture.panel.firstResponder is NSView { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(results.window)
        XCTAssertFalse(fixture.model.isSearchExpanded)
    }

    @MainActor
    func testClipboardFilterAndGlobalSearchUseSeparateFieldEditorsAndRespectMarkedText() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let entry = ClipboardEntry(items: [.init(representations: [
            .init(type: NSPasteboard.PasteboardType.string.rawValue, data: Data("mint basil".utf8))
        ])])
        XCTAssertTrue(fixture.model.clipboardHistory.restore(entry))
        fixture.model.showClipboard()
        let editor = try await clipboardEditor(in: fixture)
        editor.setMarkedText("m", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        let before = fixture.pasteboard.changeCount
        fixture.panel.sendEvent(try panelKeyEvent(.return, keyCode: 36, modifiers: [], in: fixture))
        XCTAssertEqual(fixture.pasteboard.changeCount, before)
        XCTAssertTrue(fixture.panel.isVisible)
        editor.unmarkText()
        replaceText(in: editor, with: "mint")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.model.clipboardFilter, "mint")
        fixture.coordinator.focusPanelSearch()
        try await Task.sleep(for: .milliseconds(250))
        let search = try XCTUnwrap(findTextField(in: fixture.hostingView, placeholder: "Search"))
        let globalEditor = try XCTUnwrap(fixture.panel.firstResponder as? NSTextView)
        XCTAssertTrue((globalEditor.delegate as AnyObject?) === search)
        XCTAssertEqual(globalEditor.string, "")
        replaceText(in: globalEditor, with: "basil")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.model.query, "basil")
        XCTAssertEqual(fixture.model.clipboardFilter, "mint")
        XCTAssertEqual(fixture.model.clipboardSearchMatches.map(\.id), [entry.id])
        await fixture.model.clipboardHistory.flushPersistence()
    }

    @MainActor
    func testUnpinShortcutAsksBeforeAnOlderPinWouldFallOutOfHistory() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let history = fixture.model.clipboardHistory
        history.setHistoryLimit(10)
        func item(_ text: String) -> ClipboardEntry {
            ClipboardEntry(items: [.init(representations: [
                .init(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(text.utf8))
            ])])
        }
        var pin = item("older pin")
        pin.pinnedAt = Date()
        XCTAssertTrue(history.restore(pin))
        for index in 1...10 { XCTAssertTrue(history.restore(item("recent \(index)"))) }
        await history.flushPersistence()
        fixture.model.clipboardViewOptions.onlyPinned = true
        fixture.model.showClipboard()
        _ = try await clipboardEditor(in: fixture)
        let unpin = try panelKeyEvent("p", keyCode: 35, modifiers: .command, in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: unpin))
        XCTAssertTrue(fixture.coordinator.panelDialogs.isPresented)
        fixture.coordinator.dismissPanelDialog(id: .deleteClipboardEntry(pin.id))
        _ = try await clipboardEditor(in: fixture)
        await history.flushPersistence()
        XCTAssertEqual(history.entry(id: pin.id)?.pinnedAt, pin.pinnedAt)
        XCTAssertEqual(history.entries.count, 11)
    }

    @MainActor
    func testClipboardFilterPreviewsWithoutCopying() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let history = fixture.model.clipboardHistory
        let pin = ClipboardEntry(items: [.init(representations: [
            .init(type: NSPasteboard.PasteboardType.string.rawValue, data: Data("cedar pine".utf8))
        ])], pinnedAt: .now)
        XCTAssertTrue(history.restore(pin))
        let recent = ClipboardEntry(items: [.init(representations: [
            .init(type: NSPasteboard.PasteboardType.string.rawValue, data: Data("mint basil".utf8))
        ])])
        XCTAssertTrue(history.restore(recent))
        fixture.model.showClipboard()
        let editor = try await clipboardEditor(in: fixture)
        replaceText(in: editor, with: "mint")
        let selection = NSRange(location: 1, length: 2)
        editor.setSelectedRange(selection)
        try await Task.sleep(for: .milliseconds(100))
        let preview = try panelKeyEvent("y", keyCode: 16, modifiers: .command, in: fixture)
        let before = fixture.pasteboard.changeCount
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: preview))
        XCTAssertTrue(fixture.coordinator.panelDialogs.isPresented)
        XCTAssertEqual(fixture.pasteboard.changeCount, before)
        fixture.coordinator.dismissPanelDialog(id: .clipboardPreview)
        let restored = try await clipboardEditor(in: fixture)
        XCTAssertEqual(restored.selectedRange(), selection)
        XCTAssertEqual(restored.string, "mint")
        // Command-Delete deletes the selected entry without asking, and leaves the filter text alone.
        let delete = try panelKeyEvent(.delete, keyCode: 51, modifiers: .command, in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: delete))
        XCTAssertFalse(fixture.coordinator.panelDialogs.isPresented)
        XCTAssertNil(history.entry(id: recent.id))
        let filterEditor = try await clipboardEditor(in: fixture)
        XCTAssertEqual(filterEditor.string, "mint")
        let undo = try XCTUnwrap(fixture.model.toast)
        XCTAssertEqual(undo.action, .undoDelete)
        await fixture.model.performUndoAction(undo)
        XCTAssertTrue(history.entries.contains { $0.text == recent.text }, "Undo puts the entry back where it was")
        await history.flushPersistence()
    }

    @MainActor
    private func settle(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "Expected \(what)")
    }

    @MainActor
    private func inlineEditor(placeholder: String, in fixture: HostedPanelFixture) async throws -> NSTextView {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if let editor = fixture.panel.firstResponder as? NSTextView,
               (editor.delegate as? NSTextField)?.placeholderString == placeholder {
                return editor
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(nil, "The inline editor should take focus.")
    }

    @MainActor
    func testPasteWithoutADestinationCopiesAndClosesTheSameWayForSnipsAndEntries() async throws {
        let snip = Snip(content: "Call the venue", origin: .quickEntry)
        let fixture = try await makeHostedPanel(snips: [snip], searchQuery: nil)
        defer { fixture.close() }
        fixture.coordinator.deliver(.paste, snips: [snip], destination: nil)
        try await settle("the snip's paste to close the panel") { !fixture.panel.isVisible }
        XCTAssertEqual(fixture.pasteboard.string(forType: .string), "Call the venue")
        try await settle("the snip to be Done") { fixture.model.snips.first?.isDone == true }

        let entry = ClipboardEntry(items: [ClipboardEntry.textPayload("mint tea")])
        XCTAssertTrue(fixture.model.clipboardHistory.restore(entry))
        fixture.panel.makeKeyAndOrderFront(nil)
        try await settle("the panel to return") { fixture.panel.isVisible }
        fixture.coordinator.deliver(.paste, entryID: entry.id, destination: nil)
        try await settle("the entry's paste to close the panel") { !fixture.panel.isVisible }
        XCTAssertEqual(fixture.pasteboard.string(forType: .string), "mint tea")
    }

    /// Without Accessibility there is no paste destination, but the previous app
    /// still comes back so Command-V works there.
    @MainActor
    func testPasteThatCopiesInsteadReturnsToThePreviousApp() async throws {
        let previous = try XCTUnwrap(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        )
        let recorder = ApplicationFocusRecorder(frontmostApplication: previous)
        let snip = Snip(content: "Call the venue", origin: .quickEntry)
        let fixture = try await makeHostedPanel(snips: [snip], searchQuery: nil, applicationFocus: recorder.focus)
        defer { fixture.close() }

        fixture.coordinator.clipboardDestination.application = previous
        fixture.coordinator.deliver(.paste, snips: [snip], destination: nil)
        try await settle("the snip's paste to close the panel") { !fixture.panel.isVisible }
        XCTAssertEqual(recorder.requests, [.application(previous.processIdentifier)], "Snip")

        let entry = ClipboardEntry(items: [ClipboardEntry.textPayload("mint tea")])
        XCTAssertTrue(fixture.model.clipboardHistory.restore(entry))
        fixture.panel.makeKeyAndOrderFront(nil)
        try await settle("the panel to return") { fixture.panel.isVisible }
        fixture.coordinator.clipboardDestination.application = previous
        fixture.coordinator.deliver(.paste, entryID: entry.id, destination: nil)
        try await settle("the entry's paste to close the panel") { !fixture.panel.isVisible }
        XCTAssertEqual(recorder.requests.last, .application(previous.processIdentifier), "Clipboard entry")
        XCTAssertEqual(recorder.requests.count, 2)
    }

    @MainActor
    func testClipboardEditsTextInItsRowLikeAList() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let history = fixture.model.clipboardHistory
        let entry = ClipboardEntry(items: [ClipboardEntry.textPayload("mint tea")])
        XCTAssertTrue(history.restore(entry), "restore")
        fixture.model.showClipboard()
        _ = try await clipboardEditor(in: fixture)
        let before = fixture.pasteboard.changeCount
        let edit = try panelKeyEvent("e", keyCode: 14, modifiers: .command, in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: edit), "Command-E edits")
        XCTAssertEqual(fixture.model.editingClipboardEntryID, entry.id)
        XCTAssertFalse(fixture.coordinator.panelDialogs.isPresented, "Editing happens in the row, not a dialog")
        let editor = try await inlineEditor(placeholder: "Clipboard text", in: fixture)
        XCTAssertEqual(editor.string, "mint tea")
        XCTAssertFalse(fixture.coordinator.acceptsDeliveryActions, "Row keys wait while the entry is edited")
        replaceText(in: editor, with: "mint basil")
        try await Task.sleep(for: .milliseconds(50))
        fixture.panel.sendEvent(try panelKeyEvent(.return, keyCode: 36, modifiers: [], in: fixture))
        try await settle("the edit saves") { history.entry(id: entry.id)?.text == "mint basil" }
        try await settle("the edit ends") { fixture.model.editingClipboardEntryID == nil }
        XCTAssertEqual(fixture.pasteboard.changeCount, before, "Saving an edit doesn't copy it")
        _ = try await clipboardEditor(in: fixture)

        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: edit), "Command-E edits again from the filter")
        let again = try await inlineEditor(placeholder: "Clipboard text", in: fixture)
        replaceText(in: again, with: "discard me")
        fixture.panel.sendEvent(try panelKeyEvent(.escape, keyCode: 53, modifiers: [], in: fixture))
        try await settle("the edit ends") { fixture.model.editingClipboardEntryID == nil }
        XCTAssertEqual(history.entry(id: entry.id)?.text, "mint basil")
        XCTAssertTrue(fixture.panel.isVisible, "Escape ends the edit before it hides the panel")
        await history.flushPersistence()
    }

    /// A filter over a large history waits for its results, then selects the newest match.
    @MainActor
    func testClipboardSelectsTheNewestMatchOnceALargeSearchFinishes() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let history = fixture.model.clipboardHistory
        let large = ClipboardEntry(items: [ClipboardEntry.textPayload(String(repeating: "line\n", count: 130_000))])
        let mint = ClipboardEntry(items: [ClipboardEntry.textPayload("mint tea")])
        XCTAssertTrue(history.restore(large))
        XCTAssertTrue(history.restore(mint))
        fixture.model.showClipboard()
        let editor = try await clipboardEditor(in: fixture)
        replaceText(in: editor, with: "mint")
        try await settle("the large search to finish") {
            !history.search("mint", options: fixture.model.clipboardViewOptions).isPending
        }
        try await Task.sleep(for: .milliseconds(100))
        let before = fixture.pasteboard.changeCount
        let copy = try panelKeyEvent("c", keyCode: 8, modifiers: .command, in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: copy))
        try await settle("Command-C to copy the match") { fixture.pasteboard.changeCount != before }
        XCTAssertEqual(fixture.pasteboard.string(forType: .string), "mint tea")
        await history.flushPersistence()
    }

    /// An entry that goes while it's edited, by sync, trimming or Clear, ends the edit.
    @MainActor
    func testClipboardEditEndsWhenItsEntryGoes() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let history = fixture.model.clipboardHistory
        let other = ClipboardEntry(items: [ClipboardEntry.textPayload("cedar pine")])
        let entry = ClipboardEntry(items: [ClipboardEntry.textPayload("mint tea")])
        XCTAssertTrue(history.restore(other))
        XCTAssertTrue(history.restore(entry))
        fixture.model.showClipboard()
        _ = try await clipboardEditor(in: fixture)
        let edit = try panelKeyEvent("e", keyCode: 14, modifiers: .command, in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: edit))
        XCTAssertEqual(fixture.model.editingClipboardEntryID, entry.id)
        _ = try await inlineEditor(placeholder: "Clipboard text", in: fixture)

        // Sync or trimming removes it from the history directly.
        XCTAssertNotNil(history.deleteForUndo(ids: [entry.id]))
        try await settle("the edit to end") { fixture.model.editingClipboardEntryID == nil }
        _ = try await clipboardEditor(in: fixture)
        XCTAssertTrue(fixture.coordinator.acceptsDeliveryActions, "Row keys work again")
        await history.flushPersistence()
    }

    /// Ending an edit gives the filter back its caret instead of selecting its text.
    @MainActor
    func testEndingAClipboardEditRestoresTheFilterSelection() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let history = fixture.model.clipboardHistory
        let entry = ClipboardEntry(items: [ClipboardEntry.textPayload("mint tea")])
        XCTAssertTrue(history.restore(entry))
        fixture.model.showClipboard()
        let filter = try await clipboardEditor(in: fixture)
        replaceText(in: filter, with: "mint")
        let caret = NSRange(location: 4, length: 0)
        filter.setSelectedRange(caret)
        try await Task.sleep(for: .milliseconds(100))
        let edit = try panelKeyEvent("e", keyCode: 14, modifiers: .command, in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: edit))
        _ = try await inlineEditor(placeholder: "Clipboard text", in: fixture)
        fixture.panel.sendEvent(try panelKeyEvent(.escape, keyCode: 53, modifiers: [], in: fixture))
        try await settle("the edit to end") { fixture.model.editingClipboardEntryID == nil }

        _ = try await clipboardEditor(in: fixture)
        try await settle("the filter's caret to come back") {
            (fixture.panel.firstResponder as? NSTextView)?.selectedRange() == caret
        }
        XCTAssertEqual((fixture.panel.firstResponder as? NSTextView)?.string, "mint")
        await history.flushPersistence()
    }

    /// Like a list, Edit on another row leaves the open edit, its text and the filter's caret alone.
    @MainActor
    func testEditingAnotherClipboardRowKeepsTheOpenEdit() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let history = fixture.model.clipboardHistory
        let other = ClipboardEntry(items: [ClipboardEntry.textPayload("cedar pine")])
        let entry = ClipboardEntry(items: [ClipboardEntry.textPayload("mint tea")])
        XCTAssertTrue(history.restore(other))
        XCTAssertTrue(history.restore(entry))
        fixture.model.showClipboard()
        let filter = try await clipboardEditor(in: fixture)
        replaceText(in: filter, with: "e")
        let caret = NSRange(location: 1, length: 0)
        filter.setSelectedRange(caret)
        try await Task.sleep(for: .milliseconds(100))
        let edit = try panelKeyEvent("e", keyCode: 14, modifiers: .command, in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: edit))
        XCTAssertEqual(fixture.model.editingClipboardEntryID, entry.id)
        let editor = try await inlineEditor(placeholder: "Clipboard text", in: fixture)
        replaceText(in: editor, with: "mint basil")
        try await Task.sleep(for: .milliseconds(100))

        let menu = try XCTUnwrap(rowContextMenu(for: other.id, in: fixture))
        let editItem = try XCTUnwrap(menu.items.firstIndex { $0.title == "Edit" })
        menu.performActionForItem(at: editItem)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.model.editingClipboardEntryID, entry.id, "The open edit stays")
        let field = try XCTUnwrap(findTextField(in: fixture.hostingView, placeholder: "Clipboard text"))
        XCTAssertEqual(field.stringValue, "mint basil", "The typed text stays")

        fixture.panel.sendEvent(try panelKeyEvent(.escape, keyCode: 53, modifiers: [], in: fixture))
        try await settle("the edit to end") { fixture.model.editingClipboardEntryID == nil }
        try await settle("the filter's caret to come back") {
            (fixture.panel.firstResponder as? NSTextView)?.selectedRange() == caret
        }
        XCTAssertEqual(history.entry(id: entry.id)?.text, "mint tea")
        await history.flushPersistence()
    }

    /// A pending search selects its results only when a new filter or opening Clipboard
    /// started it. A history change doesn't select again after the selection was cleared.
    @MainActor
    func testLargeHistoryChangeDoesNotSelectAgainAfterADelete() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let history = fixture.model.clipboardHistory
        let large = ClipboardEntry(items: [ClipboardEntry.textPayload(String(repeating: "line\n", count: 130_000))])
        let older = ClipboardEntry(items: [ClipboardEntry.textPayload("mint basil")])
        let newer = ClipboardEntry(items: [ClipboardEntry.textPayload("mint tea")])
        for entry in [large, older, newer] { XCTAssertTrue(history.restore(entry)) }
        fixture.model.showClipboard()
        let editor = try await clipboardEditor(in: fixture)
        try await settle("the unfiltered rows to appear") { rowRegion(for: large.id, in: fixture) != nil }
        replaceText(in: editor, with: "mint")
        func searchFinished() -> Bool { !history.search("mint", options: fixture.model.clipboardViewOptions).isPending }
        try await settle("the large search to finish", searchFinished)

        // The list draws the matches and selects the newest a moment after the search finishes.
        try await settle("the newest match to be selected") {
            rowRegion(for: large.id, in: fixture) == nil && isSelectedRow("mint tea", in: fixture)
        }

        let delete = try panelKeyEvent(.delete, keyCode: 51, modifiers: .command, in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: delete))
        XCTAssertNil(history.entry(id: newer.id))
        XCTAssertNotNil(history.entry(id: older.id))
        // The delete's save publishes the history again, before or after its search finishes.
        await history.flushPersistence()
        try await settle("the search after the delete to finish", searchFinished)
        try await Task.sleep(for: .milliseconds(100))
        try await assertCopiesNothing(in: fixture, "Nothing is selected after the delete, as in a list")

        // A history change while nothing is selected starts a pending search of its own.
        XCTAssertTrue(history.restore(ClipboardEntry(items: [ClipboardEntry.textPayload("mint leaf")])))
        XCTAssertTrue(history.search("mint", options: fixture.model.clipboardViewOptions).isPending)
        // Let the list see the pending search before its results can arrive.
        fixture.hostingView.layoutSubtreeIfNeeded()
        XCTAssertFalse(searchFinished())
        await history.flushPersistence()
        try await settle("the search after the history change to finish", searchFinished)
        try await Task.sleep(for: .milliseconds(100))
        try await assertCopiesNothing(in: fixture, "A history change doesn't select again")
        await history.flushPersistence()
    }

    @MainActor
    private func assertCopiesNothing(
        in fixture: HostedPanelFixture, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let before = fixture.pasteboard.changeCount
        let copy = try panelKeyEvent("c", keyCode: 8, modifiers: .command, in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: copy), file: file, line: line)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.pasteboard.changeCount, before, message, file: file, line: line)
    }

    /// Whether a row showing this text is selected, as VoiceOver reads it.
    @MainActor
    private func isSelectedRow(_ text: String, in fixture: HostedPanelFixture) -> Bool {
        // SwiftUI builds its accessibility tree only after an accessibility client asks for it.
        var windows: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        // SwiftUI's nodes answer these selectors but don't conform to NSAccessibilityProtocol.
        func read(_ key: String, getter: String? = nil, from element: NSObject) -> Any? {
            element.responds(to: NSSelectorFromString(getter ?? key)) ? element.value(forKey: key) : nil
        }
        func contains(_ element: Any) -> Bool {
            guard let element = element as? NSObject else { return false }
            if read("accessibilityValue", from: element) as? String == text,
               read("accessibilitySelected", getter: "isAccessibilitySelected", from: element) as? Bool == true {
                return true
            }
            return (read("accessibilityChildren", from: element) as? [Any] ?? []).contains(where: contains)
        }
        return contains(fixture.hostingView)
    }

    /// A row's context menu, as right-clicking it would build it.
    @MainActor
    private func rowContextMenu(for id: UUID, in fixture: HostedPanelFixture) -> NSMenu? {
        rowRegion(for: id, in: fixture)?.contextMenu?.makeMenu()
    }

    @MainActor
    private func rowRegion(for id: UUID, in fixture: HostedPanelFixture) -> PanelCardInteractionRegionView? {
        func region(in view: NSView) -> PanelCardInteractionRegionView? {
            if let region = view as? PanelCardInteractionRegionView, region.id == id { return region }
            return view.subviews.lazy.compactMap(region).first
        }
        return region(in: fixture.hostingView)
    }

    @MainActor
    func testClipboardRangeMergesWithoutPastingAndEscapeReturnsToTheFilter() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let history = fixture.model.clipboardHistory
        for text in ["mint tea", "mint basil"] {
            let entry = ClipboardEntry(items: [ClipboardEntry.textPayload(text)])
            XCTAssertTrue(fixture.model.clipboardHistory.restore(entry))
        }
        fixture.model.showClipboard()
        let editor = try await clipboardEditor(in: fixture)
        replaceText(in: editor, with: "mint")
        try await Task.sleep(for: .milliseconds(100))
        let before = fixture.pasteboard.changeCount
        let down = try panelKeyEvent(.downArrow, keyCode: 125, modifiers: [.shift, .function, .numericPad], in: fixture)
        fixture.panel.sendEvent(down)
        XCTAssertEqual(fixture.pasteboard.changeCount, before)
        // A refresh with identical matches briefly publishes no actionable rows.
        let unrelated = ClipboardEntry(items: [ClipboardEntry.textPayload(String(repeating: "x", count: 600_000))])
        XCTAssertTrue(history.restore(unrelated))
        let options = fixture.model.clipboardViewOptions
        XCTAssertTrue(history.search("mint", options: options).isPending)
        let deadline = ContinuousClock.now + .seconds(5)
        while history.search("mint", options: options).isPending, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(history.search("mint", options: options).entries.count, 2)
        try await Task.sleep(for: .milliseconds(100))
        let afterRefresh = fixture.pasteboard.changeCount
        XCTAssertNotEqual(before, afterRefresh)
        let merge = try panelKeyEvent("m", keyCode: 46, modifiers: [.command, .shift], in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: merge))
        XCTAssertFalse(fixture.coordinator.panelDialogs.isPresented, "Merge needs no dialog")
        XCTAssertEqual(history.entries.first?.plainText, "mint basil\nmint tea")
        _ = try await clipboardEditor(in: fixture)
        let escape = try panelKeyEvent(.escape, keyCode: 53, modifiers: [], in: fixture)
        fixture.panel.sendEvent(escape)
        XCTAssertTrue(fixture.model.clipboardFilter.isEmpty)
        XCTAssertEqual(fixture.pasteboard.changeCount, afterRefresh)
        XCTAssertTrue(fixture.panel.isVisible)
        await fixture.model.clipboardHistory.flushPersistence()
    }

    @MainActor
    func testEscapeClearsClipboardFilterAsSoonAsItsFieldEditorReturns() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let escape = try panelKeyEvent(.escape, keyCode: 53, modifiers: [], in: fixture)
        let before = fixture.pasteboard.changeCount
        try await sendToRestoredClipboardFilter(escape, in: fixture)
        XCTAssertTrue(fixture.model.clipboardFilter.isEmpty)
        XCTAssertTrue(fixture.panel.isVisible)
        XCTAssertEqual(fixture.pasteboard.changeCount, before)
    }

    @MainActor
    func testReturnUsesFilteredSelectionAsSoonAsItsFieldEditorReturns() async throws {
        let fixture = try await makeHostedPanel(snips: [], searchQuery: nil)
        defer { fixture.close() }
        let history = fixture.model.clipboardHistory
        for text in ["mint basil", "ginger"] {
            XCTAssertTrue(history.restore(ClipboardEntry(items: [ClipboardEntry.textPayload(text)])))
        }
        XCTAssertEqual(fixture.pasteboard.string(forType: .string), "ginger")
        let enter = try panelKeyEvent(.return, keyCode: 36, modifiers: [], in: fixture)
        try await sendToRestoredClipboardFilter(enter, in: fixture)
        XCTAssertFalse(fixture.panel.isVisible)
        XCTAssertEqual(fixture.pasteboard.string(forType: .string), "mint basil")
        await history.flushPersistence()
    }

    @MainActor
    private func sendToRestoredClipboardFilter(_ event: NSEvent, in fixture: HostedPanelFixture) async throws {
        fixture.model.showClipboard()
        let editor = try await clipboardEditor(in: fixture)
        let field = try XCTUnwrap(editor.delegate as? NSTextField)
        replaceText(in: editor, with: "mint")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(fixture.panel.makeFirstResponder(nil))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.model.clipboardFilter, "mint")
        XCTAssertTrue(fixture.panel.makeFirstResponder(field))
        let restored = try XCTUnwrap(fixture.panel.firstResponder as? NSTextView)
        XCTAssertTrue((restored.delegate as AnyObject?) === field)
        fixture.panel.sendEvent(event)
    }

    @MainActor
    func testListSelectionHandlesConsecutiveKeysInOrder() async throws {
        let snips = [3.0, 2.0, 1.0].map { time in
            Snip(createdAt: Date(timeIntervalSince1970: time), content: "Snip \(time)", origin: .quickEntry)
        }
        let fixture = try await makeHostedPanel(snips: snips, searchQuery: nil)
        defer { fixture.close() }

        fixture.panel.sendEvent(try panelKeyEvent(.downArrow, keyCode: 125, modifiers: [.numericPad, .function], in: fixture))
        XCTAssertEqual(fixture.model.selection, [snips[0].id])
        fixture.panel.sendEvent(try panelKeyEvent(.downArrow, keyCode: 125, modifiers: [.numericPad, .function, .shift], in: fixture))
        XCTAssertEqual(fixture.model.selection, [snips[0].id, snips[1].id])

        let commandDown = try panelKeyEvent(.downArrow, keyCode: 125, modifiers: [.command, .numericPad, .function], in: fixture)
        let optionDown = try panelKeyEvent(.downArrow, keyCode: 125, modifiers: [.option, .numericPad, .function], in: fixture)
        let commandOptionA = try panelKeyEvent("a", keyCode: 0, modifiers: [.command, .option], in: fixture)
        XCTAssertFalse(fixture.panel.performKeyEquivalent(with: commandDown))
        XCTAssertFalse(fixture.panel.performKeyEquivalent(with: commandOptionA))
        fixture.panel.sendEvent(optionDown)
        XCTAssertEqual(fixture.model.selection, [snips[0].id, snips[1].id])

        let selectAll = try panelKeyEvent("a", keyCode: 0, modifiers: .command, in: fixture)
        XCTAssertTrue(fixture.panel.performKeyEquivalent(with: selectAll))
        XCTAssertEqual(fixture.model.selection, Set(snips.map(\.id)))

        fixture.model.selection = []
        fixture.panel.sendEvent(selectAll)
        XCTAssertEqual(fixture.model.selection, Set(snips.map(\.id)))
    }

    /// Moving between the open snips and the Done section must redraw the row and replace its actions.
    @MainActor
    func testDoneCircleFollowsItsSnipInAndOutOfTheDoneSection() async throws {
        let snip = Snip(content: "Water the plants", origin: .quickEntry, listID: SnipList.inboxID)
        let fixture = try await makeHostedPanel(snips: [snip], searchQuery: nil)
        defer { fixture.close() }
        let accessibility = try MountedAccessibility(root: fixture.hostingView)
        func isDone() -> Bool? { fixture.model.snips.first?.isDone }
        func circle(isDone: Bool) async throws -> AXUIElement {
            let label = SnipCompletionLanguage.menuActionTitle(isDone: isDone)
            let deadline = Date().addingTimeInterval(2)
            while accessibility.buttons(label: label).isEmpty, Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let circles = accessibility.buttons(label: label)
            XCTAssertEqual(circles.count, 1, "The row must offer \(label)")
            let stale = accessibility.buttons(label: SnipCompletionLanguage.menuActionTitle(isDone: !isDone))
            XCTAssertTrue(stale.isEmpty, "The row must not keep its old circle")
            let circle = try XCTUnwrap(circles.first)
            XCTAssertEqual(accessibility.value(of: circle), SnipCompletionLanguage.stateTitle(isDone: isDone))
            return circle
        }

        _ = try await circle(isDone: false)
        // What the circle does for Copy, which would otherwise write the user's clipboard.
        let copied = await fixture.model.copySnipsAndMarkDoneNow([snip], to: fixture.pasteboard)
        XCTAssertTrue(copied)
        XCTAssertEqual(isDone(), true)

        let doneCircle = try await circle(isDone: true)
        XCTAssertTrue(accessibility.press(doneCircle))
        try await settle("the Done circle to mark the snip Not Done") { isDone() == false }

        // These fixtures paste, which writes their private pasteboard.
        let openCircle = try await circle(isDone: false)
        XCTAssertTrue(accessibility.press(openCircle))
        try await settle("the open circle to mark the snip Done") { isDone() == true }
    }

    @MainActor
    func testDoneSectionShowsHiddenSnipsAndCollapsesAmongOpenSnips() async throws {
        let snips = (1...15).map { number in
            var snip = Snip(content: "Snip \(number)", origin: .quickEntry, listID: SnipList.inboxID)
            snip.isDone = number > 3
            return snip
        }
        let fixture = try await makeHostedPanel(snips: snips, searchQuery: nil)
        defer { fixture.close() }
        // Tall enough for the lazy list to build every row.
        fixture.panel.setContentSize(NSSize(width: 560, height: 1500))
        let accessibility = try MountedAccessibility(root: fixture.hostingView)
        func circles(isDone: Bool) -> [AXUIElement] {
            accessibility.buttons(label: SnipCompletionLanguage.menuActionTitle(isDone: isDone))
        }
        func expectRows(open: Int, done: Int, _ when: String) async throws {
            try await settle("\(open) open and \(done) Done rows \(when)") {
                circles(isDone: false).count == open && circles(isDone: true).count == done
            }
        }
        func press(_ identifier: String) async throws {
            let button = try await accessibility.button(identifier: identifier)
            XCTAssertTrue(accessibility.press(button))
        }

        try await expectRows(open: 3, done: 10, "under the default limit")
        try await press("done-section-show-hidden")
        try await expectRows(open: 3, done: 12, "after Show")
        try await press("done-section-header")
        try await expectRows(open: 3, done: 0, "while collapsed")
        try await press("done-section-header")
        try await expectRows(open: 3, done: 10, "after expanding, which applies the limit again")

        let doneCircle = try XCTUnwrap(circles(isDone: true).first)
        XCTAssertTrue(accessibility.press(doneCircle))
        try await expectRows(open: 4, done: 10, "after marking one of them Not Done")
    }

    @MainActor
    func testEditingAnOffScreenSnipScrollsToIt() async throws {
        let snips = overflowingSnips()
        let fixture = try await makeHostedPanel(snips: snips, searchQuery: nil)
        defer { fixture.close() }
        let last = try XCTUnwrap(snips.last)
        XCTAssertNil(visibleRowFrame(last.id, in: fixture))
        let opened = await fixture.model.beginEditing(last.id)
        XCTAssertTrue(opened)
        try await settle("the edited row to scroll into view") { visibleRowFrame(last.id, in: fixture) != nil }
    }

    @MainActor
    func testChangingTheSortScrollsToTheSelectedSnip() async throws {
        let snips = overflowingSnips()
        let fixture = try await makeHostedPanel(snips: snips, searchQuery: nil)
        defer { fixture.close() }
        let newest = snips[0].id
        let next = snips[1].id
        try await settle("the newest snip to start on top") {
            guard let row = visibleRowFrame(newest, in: fixture), let below = visibleRowFrame(next, in: fixture) else { return false }
            return row.minY > below.minY
        }
        fixture.model.selection = [newest]
        fixture.model.setSortMode(.oldestFirst)
        // The rows swap places, so this can't pass on the old order.
        try await settle("the list to follow the selected snip to the end of the open ones") {
            guard let row = visibleRowFrame(newest, in: fixture), let above = visibleRowFrame(next, in: fixture) else { return false }
            return row.minY < above.minY
        }
    }

    /// Newest first, and far more than the panel shows. The last few are Done.
    private func overflowingSnips() -> [Snip] {
        (0..<60).map { number in
            var snip = Snip(
                createdAt: Date(timeIntervalSince1970: Double(1000 - number)),
                content: "Snip \(number)", origin: .quickEntry, listID: SnipList.inboxID
            )
            snip.isDone = number >= 55
            return snip
        }
    }

    /// The row's frame in window coordinates, or nil while it is outside the list's viewport.
    @MainActor
    private func visibleRowFrame(_ id: UUID, in fixture: HostedPanelFixture) -> CGRect? {
        fixture.hostingView.layoutSubtreeIfNeeded()
        guard let scroll = scrollViews(in: fixture.hostingView).max(by: { $0.bounds.height < $1.bounds.height }),
              let row = rowRegion(for: id, in: fixture) else { return nil }
        let frame = row.convert(row.bounds, to: nil)
        return scroll.convert(scroll.bounds, to: nil).intersects(frame) ? frame : nil
    }

    @MainActor
    private func makeHostedPanel(
        snips: [Snip], searchQuery: String?,
        applicationFocus: ApplicationFocus = AppCoordinator.defaultApplicationFocus
    ) async throws -> HostedPanelFixture {
        let defaultsName = "SnipSnapHostedPanelFocus-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        addTeardownBlock { defaults.removePersistentDomain(forName: defaultsName) }
        let pasteboard = NSPasteboard(
            name: .init("world.sree.snipsnap.hosted-panel-focus-tests.\(UUID().uuidString)")
        )
        addTeardownBlock { pasteboard.releaseGlobally() }
        let history = ClipboardHistory(
            pasteboard: pasteboard,
            defaults: defaults,
            storeURL: try storeURL().deletingLastPathComponent().appendingPathComponent("clipboard.json")
        )
        await history.waitForInitialLoad()
        let model = AppModel(
            library: InMemorySnipLibrary(snips: snips),
            defaults: defaults,
            clipboardHistory: history
        )
        await model.waitForInitialLoad()
        if let searchQuery {
            model.enterSearch()
            model.query = searchQuery
        }
        let settings = ShortcutSettings(defaults: defaults)
        // These tests see a delivery by the panel closing, which Paste without a destination does.
        defaults.set(PanelUseAction.paste.rawValue, forKey: PanelUseState.defaultsKey)
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: settings,
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: defaults,
            applicationFocus: applicationFocus
        )
        let fileDropController = PanelFileDropController()
        let dragSessionController = PanelDragSessionController()
        let rootView = ContentView(
            coordinator: coordinator,
            fileDropController: fileDropController,
            dragSessionController: dragSessionController
        )
        .environmentObject(model)
        .environmentObject(settings)
        let hostingView = PanelFileDropHostingView(
            rootView: rootView,
            controller: fileDropController,
            dragSessionController: dragSessionController
        )
        let contentViewController = NSViewController()
        contentViewController.view = hostingView
        let panel = SnipSnapPanel.make(
            contentViewController: contentViewController,
            frameAutosaveName: nil
        )
        coordinator.attachPanelWindow(panel)
        panel.makeKeyAndOrderFront(nil)
        let fixture = HostedPanelFixture(
            model: model, coordinator: coordinator, panel: panel, hostingView: hostingView, pasteboard: pasteboard,
            dragSessionController: dragSessionController
        )
        try await Task.sleep(for: .milliseconds(100))
        return fixture
    }

    @MainActor
    private func openEditor(for snip: Snip, in fixture: HostedPanelFixture) async throws -> NSTextView {
        let opened = await fixture.model.beginEditing(snip.id)
        XCTAssertTrue(opened)
        let editor = try XCTUnwrap(waitForTextField(in: fixture.hostingView, placeholder: "Snip text"))
        XCTAssertTrue(fixture.panel.makeFirstResponder(editor))
        return try XCTUnwrap(fixture.panel.firstResponder as? NSTextView)
    }

    @MainActor
    private func replaceText(in fieldEditor: NSTextView, with text: String) {
        fieldEditor.insertText(
            text,
            replacementRange: NSRange(location: 0, length: fieldEditor.string.utf16.count)
        )
    }

    private enum EditorShortcut {
        case save
        case cancel
    }

    @MainActor
    private func pressEditorShortcut(_ shortcut: EditorShortcut, in fixture: HostedPanelFixture) throws {
        let characters: String
        let modifiers: NSEvent.ModifierFlags
        let keyCode: UInt16
        switch shortcut {
        case .save:
            characters = "s"
            modifiers = .command
            keyCode = 1
        case .cancel:
            characters = String(KeyEquivalent.escape.character)
            modifiers = []
            keyCode = 53
        }
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: fixture.panel.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
        ))
        XCTAssertTrue(fixture.hostingView.performKeyEquivalent(with: event))
    }

    @MainActor
    private func waitForEditorToClose(in fixture: HostedPanelFixture) async throws {
        let deadline = Date().addingTimeInterval(2)
        while fixture.model.editingID != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(fixture.model.editingID, "The shortcut must close the editor.")
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(50))
            fixture.hostingView.layoutSubtreeIfNeeded()
        }
    }

    /// The list's focus target is a SwiftUI `.focusable()` view with no AppKit
    /// view of its own, so the AppKit first responder is the hosting view (or a
    /// private view inside it). Down Arrow, which only the list handles, tells
    /// list focus apart from no focus.
    @MainActor
    private func assertListHasFocus(
        in fixture: HostedPanelFixture,
        listing snip: Snip,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let responder = try XCTUnwrap(
            fixture.panel.firstResponder as? NSView,
            "Focus must land on a view in the panel.",
            file: file, line: line
        )
        XCTAssertFalse(
            responder is NSTextView,
            "Focus must leave the editor and search fields for the list.",
            file: file, line: line
        )
        XCTAssertTrue(responder.isDescendant(of: fixture.hostingView), file: file, line: line)

        fixture.model.selection = []
        // The panel's first responder is the same view before and after SwiftUI focuses the list, so
        // press until the list answers. One that never gets focus still fails.
        let event = try panelKeyEvent(.downArrow, keyCode: 125, modifiers: [.numericPad, .function], in: fixture)
        let deadline = Date().addingTimeInterval(1)
        while fixture.model.selection.isEmpty, Date() < deadline {
            fixture.panel.sendEvent(event)
            if fixture.model.selection.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertEqual(
            fixture.model.selection, [snip.id],
            "Down Arrow must move the list selection when the list has focus.",
            file: file, line: line
        )
    }

    @MainActor
    private func panelKeyEvent(
        _ key: KeyEquivalent,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        in fixture: HostedPanelFixture
    ) throws -> NSEvent {
        let characters = String(key.character)
        return try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: fixture.panel.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
        ))
    }

    @MainActor
    private func scrollViews(in view: NSView) -> [NSScrollView] {
        let current = (view as? NSScrollView).map { [$0] } ?? []
        return current + view.subviews.flatMap(scrollViews)
    }
}

@MainActor
private struct HostedPanelFixture {
    let model: AppModel
    let coordinator: AppCoordinator
    let panel: SnipSnapPanel
    let hostingView: NSView
    let pasteboard: NSPasteboard
    let dragSessionController: PanelDragSessionController

    func close() {
        panel.makeFirstResponder(nil)
        panel.orderOut(nil)
        processLifetimePanelSearchWindows.append(panel)
    }
}
