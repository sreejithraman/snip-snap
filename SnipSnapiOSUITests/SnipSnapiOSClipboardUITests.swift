import UIKit
import XCTest

extension SnipSnapiOSUITests {
    func testComposerPastesCopiedPhotoSnipAsAttachment() throws {
        continueAfterFailure = false
        let storeName = "composer-photo-\(UUID().uuidString)"
        var app = launchApp(storeName: storeName, withCopyShareFixtures: true)
        let source = row(named: "Copy mixed fixture", in: app)
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        let sourceID = source.identifier
        try visibleTouchCenter(of: source, in: app).press(forDuration: 1)
        app.buttons["copy-snip"].tap()
        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        composer.tap()
        composer.press(forDuration: 1)
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 3))
        paste.tap()

        let attachment = app.buttons["composer-attachment-sample.png"]
        XCTAssertTrue(attachment.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "Copy mixed fixture")
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Copied photo snip pasted into composer"
        proof.lifetime = .keepAlways
        add(proof)

        try visibleTouchCenter(of: attachment, in: app).tap()
        let preview = app.images["Image preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        keepScreenshot(of: app, named: "Composer photo draft preview")
        app.buttons["dismiss-attachment-image"].tap()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 3))

        try visibleTouchCenter(of: app.buttons["composer-remove-attachment-sample.png"], in: app).tap()
        XCTAssertTrue(attachment.waitForNonExistence(timeout: 3))
        XCTAssertEqual(composer.value as? String, "Copy mixed fixture")
        keepScreenshot(of: app, named: "Removing the composer photo preserves text")

        try visibleTouchCenter(of: composer, in: app).tap()
        try visibleTouchCenter(of: composer, in: app).press(forDuration: 1)
        XCTAssertTrue(paste.waitForExistence(timeout: 3))
        paste.tap()
        XCTAssertTrue(attachment.waitForExistence(timeout: 5))
        let savedMarker = "Composer image acceptance"
        composer.typeText(" — \(savedMarker)")
        keepScreenshot(of: app, named: "Restored photo draft ready to send")
        try visibleTouchCenter(of: app.buttons["composer-send"], in: app).tap()
        XCTAssertTrue(attachment.waitForNonExistence(timeout: 5))
        let cleared = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", ""), object: composer
        )
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 3), .completed)
        dismissComposerKeyboard(in: app)

        let savedRows = activeSnipRows(in: app).matching(NSPredicate(format: "label CONTAINS %@", savedMarker))
        let saved = savedRows.firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertEqual(savedRows.count, 1)
        let savedID = saved.identifier
        XCTAssertNotEqual(savedID, sourceID)
        XCTAssertTrue(saved.label.contains("Copy mixed fixture"))
        XCTAssertTrue(saved.label.contains("sample.png"))

        app.terminate()
        app = launchApp(storeName: storeName)
        let persisted = activeSnipRows(in: app).matching(identifier: savedID).firstMatch
        XCTAssertTrue(persisted.waitForExistence(timeout: 5))
        XCTAssertTrue(persisted.label.contains(savedMarker))
        let savedImage = persisted.buttons["compact-attachment-preview-sample.png"]
        XCTAssertTrue(savedImage.waitForExistence(timeout: 5))
        try visibleTouchCenter(of: savedImage, in: app).tap()
        let persistedPreview = app.images["Image preview"]
        XCTAssertTrue(persistedPreview.waitForExistence(timeout: 5))
        keepScreenshot(of: app, named: "Sent composer photo opens after relaunch")
        app.buttons["dismiss-attachment-image"].tap()
        XCTAssertTrue(persistedPreview.waitForNonExistence(timeout: 3))
    }

    func testLeadingPasteSavesToSelectedListWithoutChangingDraft() throws {
        continueAfterFailure = false
        let app = launchApp()
        let paste = app.buttons["paste-to-clipboard"]
        XCTAssertTrue(paste.waitForExistence(timeout: 3))
        // The sidebar layout puts Paste in the toolbar. On the iPhone Duo's inner panel,
        // app.frame stays portrait while elements use the landscape window, so a native
        // toolbar button is checked by its own hit point rather than by app.frame.
        let usesToolbarPaste = !app.descendants(matching: .any)["list-selector"].exists
        func pasteIsReachable() -> Bool {
            usesToolbarPaste ? paste.isHittable && paste.isEnabled : hasVisibleTouchTarget(paste, in: app)
        }
        XCTAssertTrue(pasteIsReachable())
        XCTAssertTrue(paste.isEnabled)

        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: composer, in: app).tap()
        composer.typeText("Quick paste fixture")
        app.buttons["composer-send"].tap()
        try visibleTouchCenter(of: row(named: "Quick paste fixture", in: app), in: app).press(forDuration: 1)
        app.buttons["copy-snip"].tap()
        createList("Work", in: app)
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: composer, in: app).tap()
        composer.typeText("Prefix: ")
        if usesToolbarPaste {
            // The toolbar keeps Paste in place but turns it off while the composer is focused.
            let disabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false"), object: paste)
            XCTAssertEqual(XCTWaiter.wait(for: [disabled], timeout: 3), .completed)
            XCTAssertTrue(paste.exists)
        } else {
            XCTAssertTrue(paste.waitForNonExistence(timeout: 3))
        }
        dismissComposerKeyboard(in: app)
        XCTAssertTrue(paste.waitForExistence(timeout: 3))
        if usesToolbarPaste {
            let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: paste)
            XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 3), .completed)
        }
        XCTAssertTrue(pasteIsReachable())
        if usesToolbarPaste {
            paste.tap()
        } else {
            try visibleTouchCenter(of: paste, in: app).tap()
        }
        XCTAssertTrue(row(named: "Quick paste fixture", in: app).exists)
        XCTAssertEqual(composer.value as? String, "Prefix: ")
        XCTAssertFalse(collectionRow(named: "Prefix: Quick paste fixture", in: app).exists)

        selectList(named: "Inbox", in: app)
        XCTAssertFalse(collectionRow(named: "Prefix: Quick paste fixture", in: app).exists)
        listControl(named: "Work", in: app).tap()
        XCTAssertTrue(row(named: "Quick paste fixture", in: app).exists)
        XCTAssertEqual(composer.value as? String, "Prefix: ")
        XCTAssertTrue(pasteIsReachable())
    }

    func testPasteAndSaveWithAnEmptyClipboardSaysSoAndAddsNoSnip() throws {
        continueAfterFailure = false
        UIPasteboard.general.items = []
        let app = launchApp()
        let paste = app.buttons["paste-to-clipboard"]
        XCTAssertTrue(paste.waitForExistence(timeout: 3))
        if app.descendants(matching: .any)["list-selector"].exists {
            try visibleTouchCenter(of: paste, in: app).tap()
        } else {
            paste.tap()
        }

        let message = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "There’s nothing to paste")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertFalse(
            app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pending-snip-'")).firstMatch.exists,
            "The pasting row goes away"
        )
        XCTAssertEqual(activeSnipRows(in: app).count, 0)
    }

    func testLeadingClipboardPasteCapturesCopiedText() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createSnip("Paste button fixture", in: app)
        try visibleTouchCenter(of: row(named: "Paste button fixture", in: app), in: app).press(forDuration: 1)
        app.buttons["copy-snip"].tap()
        app.buttons["clipboard-tab"].tap()
        let paste = app.buttons["paste-to-clipboard"]
        XCTAssertTrue(paste.waitForExistence(timeout: 3))
        XCTAssertTrue(paste.isEnabled)
        paste.tap()
        let entry = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "clipboard-entry-")
        ).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Paste button fixture"].exists)
        let selector = app.descendants(matching: .any)["list-selector"]
        XCTAssertEqual(paste.frame.midY, selector.frame.midY, accuracy: 2)
        XCTAssertLessThan(paste.frame.maxX, selector.frame.minX)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Leading native Paste button"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testClipboardFilterAndPreviewLeaveCapturedTextAlone() throws {
        continueAfterFailure = false
        let app = launchApp(withClipboardEntry: true)
        let phrase = "Clipboard swipe fixture"
        let sidebar = app.buttons["clipboard-sidebar"]
        if sidebar.exists {
            sidebar.tap()
        } else {
            try requireCompactSelector(in: app)
            try visibleTouchCenter(of: app.buttons["clipboard-tab"], in: app).tap()
        }
        let preview = app.buttons.matching(NSPredicate(format: "label == %@", "Preview " + phrase)).firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        let entryID = preview.identifier
        app.buttons["workflow-options"].tap()
        app.buttons["Links"].tap()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 3))
        app.buttons["clear-clipboard-content-type"].tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 3))
        preview.tap()
        XCTAssertTrue(app.navigationBars["Clipboard Preview"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts[phrase].exists)
        app.navigationBars["Clipboard Preview"].buttons["Done"].tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 3))
        XCTAssertEqual(preview.identifier, entryID)
    }

    func testSidebarClipboardPasteCapturesCopiedText() throws {
        continueAfterFailure = false
        let app = launchApp()
        if app.descendants(matching: .any)["list-selector"].waitForExistence(timeout: 3) {
            throw XCTSkip("This check needs the regular-width rail.")
        }
        // On the iPhone Duo's inner panel, app.frame stays portrait while elements use the
        // landscape window, so XCTest can't type or tap by coordinates there.
        if app.windows.firstMatch.frame.width != app.frame.width {
            throw XCTSkip("XCTest can't type into the iPhone Duo's inner panel.")
        }
        // Copy inside the app: the app can't read pasteboard items from another process.
        createSnip("Sidebar paste fixture", in: app)
        try visibleTouchCenter(of: row(named: "Sidebar paste fixture", in: app), in: app).press(forDuration: 1)
        app.buttons["copy-snip"].tap()
        let paste = app.buttons["paste-to-clipboard"]
        waitForHittable(paste)
        XCTAssertEqual(paste.label, "Paste and Save")
        let listPageFrame = paste.frame

        let clipboard = app.buttons["clipboard-sidebar"]
        XCTAssertTrue(clipboard.waitForExistence(timeout: 3))
        clipboard.tap()
        XCTAssertTrue(app.navigationBars["Clipboard"].waitForExistence(timeout: 3))
        waitForHittable(paste)
        XCTAssertEqual(paste.label, "Paste")
        XCTAssertEqual(paste.frame.midX, listPageFrame.midX, accuracy: 2)
        XCTAssertEqual(paste.frame.midY, listPageFrame.midY, accuracy: 2)
        paste.tap()
        let entry = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "clipboard-entry-")
        ).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Sidebar paste fixture"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Sidebar toolbar Paste on Clipboard"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testOpenDuoGroupsTopActionsAndAnchorsPasteAndSearchAtBottom() throws {
        continueAfterFailure = false
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("This check requires the open iPhone Duo regular layout.")
        }
        let app = launchApp()
        if app.descendants(matching: .any)["list-selector"].waitForExistence(timeout: 3) {
            throw XCTSkip("This check requires the open iPhone Duo regular layout.")
        }
        let windowFrame = app.windows.firstMatch.frame
        guard abs(windowFrame.width - DuoPose.open.windowWidth) <= 1,
              windowFrame.width > windowFrame.height else {
            throw XCTSkip("This check requires the open iPhone Duo landscape pose with its vertical trailing bar.")
        }

        let options = app.buttons["workflow-options"]
        let actions = app.buttons["library-actions"]
        let paste = app.buttons["paste-to-clipboard"]
        let search = app.buttons["Search"]
        let windowMidY = windowFrame.midY

        func assertVerticalBarLayout() {
            waitForHittable(options)
            waitForHittable(actions)
            waitForHittable(paste)
            waitForHittable(search)
            XCTAssertEqual(options.frame.midX, actions.frame.midX, accuracy: 2)
            XCTAssertLessThan(options.frame.maxY, actions.frame.minY)
            XCTAssertLessThan(actions.frame.maxY, windowMidY, "Top actions should stay in the upper half.")
            XCTAssertEqual(paste.frame.midX, options.frame.midX, accuracy: 2)
            XCTAssertEqual(search.frame.midX, options.frame.midX, accuracy: 2)
            XCTAssertLessThan(paste.frame.maxY, search.frame.minY)
            XCTAssertGreaterThan(paste.frame.minY, windowMidY, "Paste and Search should anchor at the bottom right.")

            // Top actions share one vertical pill just like Paste and Search; a fixed spacer
            // between separate circles widens this vertical gap noticeably.
            let topActionsGap = actions.frame.minY - options.frame.maxY
            let bottomActionsGap = search.frame.minY - paste.frame.maxY
            XCTAssertEqual(topActionsGap, bottomActionsGap, accuracy: 4,
                           "Filter and Library Actions should share one grouped vertical pill.")
        }

        assertVerticalBarLayout()
        let inboxPasteFrame = paste.frame
        let inboxSearchFrame = search.frame

        search.tap()
        let searchField = app.searchFields["Search"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 3))
        XCTAssertTrue(paste.waitForNonExistence(timeout: 3))
        closeSearch(in: app)
        assertVerticalBarLayout()
        XCTAssertEqual(paste.frame.midY, inboxPasteFrame.midY, accuracy: 2)
        XCTAssertEqual(search.frame.midY, inboxSearchFrame.midY, accuracy: 2)

        let clipboard = app.buttons["clipboard-sidebar"]
        XCTAssertTrue(clipboard.waitForExistence(timeout: 3))
        clipboard.tap()
        XCTAssertTrue(app.navigationBars["Clipboard"].waitForExistence(timeout: 3))
        assertVerticalBarLayout()
        XCTAssertEqual(paste.label, "Paste")
        XCTAssertEqual(paste.frame.midY, inboxPasteFrame.midY, accuracy: 2)
        XCTAssertEqual(search.frame.midY, inboxSearchFrame.midY, accuracy: 2)
    }

    func testClipboardContextMenuKeepsPinAndDeleteAvailable() throws {
        continueAfterFailure = false
        let app = launchApp(withClipboardEntry: true)
        try requireCompactSelector(in: app)
        let selector = app.descendants(matching: .any)["list-selector"]
        let clipboard = app.buttons["clipboard-tab"]
        XCTAssertGreaterThanOrEqual(clipboard.frame.minX, selector.frame.minX - 1)
        XCTAssertLessThanOrEqual(clipboard.frame.maxX, selector.frame.maxX + 1)
        try visibleTouchCenter(of: clipboard, clippedTo: selector.frame, in: app).tap()

        let entry = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "clipboard-entry-")
        ).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        try visibleTouchCenter(
            of: entry, clippedTo: app.collectionViews.firstMatch.frame, in: app
        ).press(forDuration: 1)
        app.buttons["Pin"].tap()
        XCTAssertEqual(entry.value as? String, "Pinned")
        try visibleTouchCenter(
            of: entry, clippedTo: app.collectionViews.firstMatch.frame, in: app
        ).press(forDuration: 1)
        app.buttons["Unpin"].tap()
        XCTAssertNotEqual(entry.value as? String, "Pinned")
        try visibleTouchCenter(
            of: entry, clippedTo: app.collectionViews.firstMatch.frame, in: app
        ).press(forDuration: 1)
        app.buttons["Delete"].tap()
        XCTAssertTrue(entry.waitForNonExistence(timeout: 3))
    }

    func testClipboardUsesListScreenControls() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        let restingSelector = app.descendants(matching: .any)["list-selector"].frame
        let restingSelectorWidth = restingSelector.width
        XCTAssertEqual(restingSelector.midX, compactControlsRow(in: app).midX, accuracy: 2)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Search'")).count, 1)
        XCTAssertFalse(app.searchFields["Search"].exists)
        app.buttons["clipboard-tab"].tap()
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(app.searchFields["Search"].exists || app.buttons["Search"].exists)
        XCTAssertTrue(app.buttons["workflow-options"].exists)
        XCTAssertTrue(app.buttons["library-actions"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["empty-clipboard"].exists)
        let paste = app.buttons["paste-to-clipboard"]
        XCTAssertTrue(paste.exists)
        let selector = app.descendants(matching: .any)["list-selector"]
        XCTAssertEqual(paste.frame.midY, selector.frame.midY, accuracy: 2)
        XCTAssertLessThan(paste.frame.maxX, selector.frame.minX)
        app.buttons["workflow-options"].tap()
        app.buttons["Pinned"].tap()
        XCTAssertTrue(app.staticTexts["No pinned entries"].waitForExistence(timeout: 3))
        let search = openSearch(in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        XCTAssertEqual(search.placeholderValue, "Search")
        search.typeText("Missing entry")
        XCTAssertTrue(app.staticTexts["No results"].waitForExistence(timeout: 3))
        closeSearch(in: app)
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(app.searchFields["Search"].waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["No pinned entries"].waitForExistence(timeout: 3))
        app.buttons["workflow-options"].tap()
        app.buttons.matching(identifier: "All").firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Nothing captured yet"].waitForExistence(timeout: 3))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Clipboard with shared list screen controls"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertEqual(selector.frame.width, restingSelectorWidth, accuracy: 2)
        XCTAssertEqual(selector.frame.midX, compactControlsRow(in: app).midX, accuracy: 2)
        XCTAssertLessThan(selector.frame.maxX, app.buttons["Search"].frame.minX)
        compactListTab(named: "Inbox", in: app).tap()
        XCTAssertTrue(compactListTab(named: "Inbox", in: app).isSelected)
        XCTAssertTrue(paste.isEnabled)
        XCTAssertEqual(selector.frame.width, restingSelectorWidth, accuracy: 2)
        XCTAssertEqual(selector.frame.midX, restingSelector.midX, accuracy: 2)
        app.buttons["clipboard-tab"].tap()
        XCTAssertTrue(paste.waitForExistence(timeout: 3))
        app.buttons["library-actions"].tap()
        XCTAssertTrue(app.buttons["settings"].waitForExistence(timeout: 3))
    }

    func testNewListFromClipboardOpensWhenButtonBecomesAvailable() async throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        let clipboard = app.buttons["clipboard-tab"]
        clipboard.tap()
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        clipboard.tap()
        let newList = app.buttons["list-management-new"]
        let deadline = ContinuousClock.now + .seconds(3)
        while !newList.exists && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(newList.exists)
        newList.tap()
        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 4))
        app.buttons["save-list"].tap()
        XCTAssertTrue(libraryPage(named: "New List", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(compactListTab(named: "New List", in: app).isSelected)
    }

    func testClipboardHidesSavedListActionsOnIPad() throws {
        continueAfterFailure = false
        let app = launchApp()
        if app.descendants(matching: .any)["list-selector"].waitForExistence(timeout: 3) {
            throw XCTSkip("This check needs the regular-width rail.")
        }
        createList("Work", in: app)
        let clipboard = app.buttons["clipboard-sidebar"]
        XCTAssertTrue(clipboard.waitForExistence(timeout: 3))
        clipboard.tap()
        XCTAssertTrue(app.navigationBars["Clipboard"].waitForExistence(timeout: 3))
        XCTAssertTrue(clipboard.isSelected)

        // The rail has no actions menu of its own, so this is the page's.
        let actions = app.buttons["library-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 3))
        actions.tap()
        XCTAssertFalse(app.buttons["select-snips"].exists)
        XCTAssertFalse(app.menuItems["Edit List…"].exists)
        XCTAssertFalse(app.menuItems["Delete List"].exists)
        XCTAssertTrue(app.buttons["settings"].exists)
    }
}
