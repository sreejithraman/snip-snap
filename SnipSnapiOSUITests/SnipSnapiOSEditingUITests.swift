import UIKit
import XCTest

extension SnipSnapiOSUITests {
    func testTappingLongSnipExpandsItAndItsMenuEditsTheFullText() throws {
        continueAfterFailure = false
        let app = launchApp()
        let text = "First line\nSecond line\nThird line\nFourth line\nLast line of the snip"
        let composer = app.descendants(matching: .any)["composer-text"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        composer.tap()
        composer.typeText(text)
        app.buttons["composer-send"].tap()
        let savedRow = row(named: "First line", in: app)
        XCTAssertTrue(savedRow.waitForExistence(timeout: 3))

        let editor = app.descendants(matching: .any)["edit-snip-text"]
        let collapsedHeight = savedRow.frame.height
        // The date under the text belongs to the row, so this also covers taps outside the text.
        let date = savedRow.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.95))
        date.tap()
        let expanded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in savedRow.frame.height > collapsedHeight + 20 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expanded], timeout: 3), .completed)
        XCTAssertFalse(editor.exists, "A tap never edits")
        try visibleTouchCenter(of: savedRow, in: app).tap()
        let collapsed = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in abs(savedRow.frame.height - collapsedHeight) < 1 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [collapsed], timeout: 3), .completed)
        XCTAssertFalse(editor.exists, "A tap never edits")

        chooseEdit(from: try visibleTouchCenter(of: savedRow, in: app), in: app)
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        XCTAssertEqual(editor.value as? String, text)
        XCTAssertTrue((savedRow.value as? String)?.hasPrefix("Editing") == true)
        XCTAssertFalse(app.descendants(matching: .any)["composer-text"].exists)
        XCTAssertFalse(app.buttons["edit-snip-expand"].exists, "Text that fits needs no expansion")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Editing Composer"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        editor.typeText(" edited")
        try visibleTouchCenter(of: app.buttons["edit-snip-cancel"], in: app).tap()
        let discard = app.buttons["Discard Changes"]
        XCTAssertTrue(discard.waitForExistence(timeout: 3))
        // The iPhone popover has no cancel button; tapping outside, by the page's title, keeps editing.
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: app.windows.firstMatch.frame.midX, dy: barBottom(in: app) + 20)).tap()
        XCTAssertTrue(discard.waitForNonExistence(timeout: 3))
        XCTAssertEqual(editor.value as? String, text + " edited")

        try visibleTouchCenter(of: app.buttons["edit-snip-cancel"], in: app).tap()
        confirmDiscardingEdit(in: app)
        XCTAssertTrue(editor.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.descendants(matching: .any)["composer-text"].waitForExistence(timeout: 3))

        chooseEdit(from: try visibleTouchCenter(of: savedRow, in: app), in: app)
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        XCTAssertEqual(editor.value as? String, text, "Discarding keeps the saved text")
        try visibleTouchCenter(of: app.buttons["edit-snip-cancel"], in: app).tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 3))
        XCTAssertFalse(discard.exists, "Cancelling without changes asks nothing")
    }

    func testTappingBelowCopyExpandsALongSearchResult() throws {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("Findable\nSecond line\nThird line\nFourth line\nFifth line", in: app)
        let search = openSearch(in: app)
        search.typeText("Findable")
        let result = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "search-snip-"
        )).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 3))
        let collapsedHeight = result.frame.height
        let copy = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "copy-search-snip-"
        )).firstMatch
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: copy.frame.midX, dy: result.frame.maxY - 8)).tap()
        let expanded = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in result.frame.height > collapsedHeight + 20 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expanded], timeout: 3), .completed)
        XCTAssertFalse(app.descendants(matching: .any)["edit-snip-text"].exists)
    }

    func testEditingTextLongerThanTheFieldCanExpandAboveTheKeyboard() throws {
        continueAfterFailure = false
        let app = launchApp()
        let text = (1...16).map { "Line \($0)" }.joined(separator: "\n")
        let composer = app.descendants(matching: .any)["composer-text"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        composer.tap()
        composer.typeText(text)
        app.buttons["composer-send"].tap()
        let savedRow = row(named: "Line 1", in: app)
        XCTAssertTrue(savedRow.waitForExistence(timeout: 3))

        chooseEdit(from: try visibleTouchCenter(of: savedRow, in: app), in: app)
        let editor = app.descendants(matching: .any)["edit-snip-text"]
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        let expand = app.buttons["edit-snip-expand"]
        XCTAssertTrue(expand.waitForExistence(timeout: 3))
        XCTAssertEqual(expand.label, "Expand Editor")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let collapsedHeight = editor.frame.height

        expand.tap()
        XCTAssertTrue(expand.wait(for: \.label, toEqual: "Collapse Editor", timeout: 3))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Expanded Editing Composer"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let keyboardTop = app.keyboards.firstMatch.frame.minY
        let expandedFrame = editor.frame
        XCTAssertGreaterThan(expandedFrame.height, collapsedHeight + 80)
        XCTAssertLessThanOrEqual(expandedFrame.maxY, keyboardTop)
        XCTAssertGreaterThanOrEqual(expandedFrame.minY, barBottom(in: app))
        XCTAssertTrue(app.buttons["edit-snip-cancel"].isHittable)

        expand.tap()
        XCTAssertTrue(expand.wait(for: \.label, toEqual: "Expand Editor", timeout: 3))
        XCTAssertEqual(editor.frame.height, collapsedHeight, accuracy: 1)

        expand.tap()
        XCTAssertTrue(expand.wait(for: \.label, toEqual: "Collapse Editor", timeout: 3))
        // The expanded text covers the list, so drag the keyboard down from the text.
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99)))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        XCTAssertTrue(expand.wait(for: \.label, toEqual: "Expand Editor", timeout: 3),
                      "Without the keyboard the editor collapses")
        expand.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), "Expanding brings the keyboard back")
        XCTAssertTrue(expand.wait(for: \.label, toEqual: "Collapse Editor", timeout: 3))
        try saveSnipEdit(in: app)
        XCTAssertTrue(editor.waitForNonExistence(timeout: 3))
    }

    func testEditingWithLargeTextInLandscapeStaysBelowTheNavigationBar() throws {
        continueAfterFailure = false
        let app = launchApp(contentSizeCategory: .accessibilityLarge)
        try requireCompactSelector(in: app)
        let text = (1...16).map { "Line \($0)" }.joined(separator: "\n")
        let composer = app.descendants(matching: .any)["composer-text"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        composer.tap()
        composer.typeText(text)
        app.buttons["composer-send"].tap()
        let savedRow = row(named: "Line 1", in: app)
        XCTAssertTrue(savedRow.waitForExistence(timeout: 3))

        chooseEdit(from: try visibleTouchCenter(of: savedRow, in: app), in: app)
        let editor = app.descendants(matching: .any)["edit-snip-text"]
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        // Drag the visible part of the saved row, between the navigation bar and the editor, to
        // dismiss the keyboard, which brings back the list selector.
        let cancel = app.buttons["edit-snip-cancel"]
        let barEdge = barBottom(in: app)
        XCTAssertLessThan(barEdge + 8, cancel.frame.minY - 8, "The list shows between the bar and the editor")
        let dragY = min(max(savedRow.frame.midY, barEdge + 8), cancel.frame.minY - 8)
        let dragStart = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: savedRow.frame.midX, dy: dragY))
        dragStart.press(forDuration: 0.1, thenDragTo: dragStart.withOffset(CGVector(dx: 0, dy: 300)))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))

        XCUIDevice.shared.orientation = .landscapeLeft
        let window = app.windows.firstMatch
        let landscape = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in window.frame.width > window.frame.height }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 3), .completed)
        try requireCompactSelector(in: app)
        XCTAssertTrue(editor.exists)
        XCTAssertGreaterThanOrEqual(cancel.frame.minY, barBottom(in: app))
        XCTAssertTrue(cancel.isHittable)
    }

    func testEditingCardScrollsBelowTheBarWithLargeTextAndTheKeyboardInLandscape() throws {
        continueAfterFailure = false
        for size in [UIContentSizeCategory.accessibilityLarge, .accessibilityExtraExtraExtraLarge] {
            XCUIDevice.shared.orientation = .portrait
            let app = launchApp(contentSizeCategory: size)
            try requireCompactSelector(in: app)
            let composer = app.descendants(matching: .any)["composer-text"].firstMatch
            XCTAssertTrue(composer.waitForExistence(timeout: 3))
            composer.tap()
            composer.typeText("Line 1")
            app.buttons["composer-send"].tap()
            let savedRow = row(named: "Line 1", in: app)
            XCTAssertTrue(savedRow.waitForExistence(timeout: 3))
            chooseEdit(from: try visibleTouchCenter(of: savedRow, in: app), in: app)
            let editor = app.descendants(matching: .any)["edit-snip-text"]
            XCTAssertTrue(editor.waitForExistence(timeout: 3))

            XCUIDevice.shared.orientation = .landscapeLeft
            let window = app.windows.firstMatch
            let landscape = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in window.frame.width > window.frame.height }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 3), .completed)
            if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { editor.tap() }
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))

            let card = app.scrollViews["edit-snip-card"]
            let keepsClear = XCTNSPredicateExpectation(
                predicate: NSPredicate { [self] _, _ in card.frame.minY >= barBottom(in: app) }, object: nil)
            let result = XCTWaiter.wait(for: [keepsClear], timeout: 3)
            keepScreenshot(of: app, named: "Card With Keyboard \(size.rawValue)")
            XCTAssertEqual(result, .completed, "The card's top is \(card.frame.minY); the bar ends at \(barBottom(in: app))")
            // The scroll view's own frame continues under the keyboard, so check what it shows.
            let save = app.buttons["edit-snip-save"]
            XCTAssertTrue(save.isHittable, "Save shows first")
            XCTAssertLessThanOrEqual(save.frame.maxY, app.keyboards.firstMatch.frame.minY)

            let cancel = app.buttons["edit-snip-cancel"]
            // Save can be taller than the card, so start inside the card's visible top.
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: save.frame.midX, dy: card.frame.minY + 20))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 240)))
            keepScreenshot(of: app, named: "Card Scrolled To Its Header \(size.rawValue)")
            XCTAssertTrue(cancel.isHittable, "Scrolling the card reaches Cancel")
            XCTAssertTrue(app.keyboards.firstMatch.exists, "Scrolling the card keeps the keyboard")
            cancel.tap()
            XCTAssertTrue(editor.waitForNonExistence(timeout: 3))
            app.terminate()
        }
    }

    func testMarkdownSnipRendersAndPreservesSourceForEditingAndCopying() throws {
        continueAfterFailure = false
        let storeName = "markdown-\(UUID().uuidString)"
        var app = launchApp(storeName: storeName)
        let source = "# Release plan\n**Rename Hot to Botto throughout.** Update `HotCore`.\n- Update the app\n- Update tests\n> Keep the install fresh\n```swift\nlet name = \"Botto\"\n```\n[Release notes](https://example.com)"
        let composer = app.descendants(matching: .any)["composer-text"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: composer, in: app).tap()
        composer.typeText(source)
        XCTAssertEqual(composer.value as? String, source)
        try visibleTouchCenter(of: app.buttons["composer-send"], in: app).tap()
        dismissComposerKeyboard(in: app)

        let savedRow = row(named: "Release plan", in: app)
        XCTAssertTrue(savedRow.waitForExistence(timeout: 3))
        XCTAssertFalse(savedRow.label.contains("**"))
        XCTAssertFalse(savedRow.label.contains("```"))
        XCTAssertTrue(savedRow.label.contains("Release notes"))
        XCTAssertFalse(savedRow.label.contains("https://example.com"))
        let rendered = XCTAttachment(screenshot: app.screenshot())
        rendered.name = "Compact Markdown Snip"
        rendered.lifetime = .keepAlways
        add(rendered)

        chooseEdit(from: try visibleTouchCenter(of: savedRow, in: app), in: app)
        let editor = app.descendants(matching: .any)["edit-snip-text"]
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        XCTAssertEqual(editor.value as? String, source)
        try visibleTouchCenter(of: app.buttons["edit-snip-cancel"], in: app).tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 3))

        try visibleTouchCenter(of: savedRow, in: app).press(forDuration: 1)
        try visibleTouchCenter(of: app.buttons["copy-snip"], in: app).tap()
        assertCopyStatus("Snapped", in: app)
        try visibleTouchCenter(of: composer, in: app).tap()
        try visibleTouchCenter(of: composer, in: app).press(forDuration: 1)
        app.menuItems["Paste"].tap()
        XCTAssertEqual(composer.value as? String, source)

        app.terminate()
        app = launchApp(storeName: storeName)
        let persistedRow = row(named: "Release plan", in: app)
        XCTAssertTrue(persistedRow.waitForExistence(timeout: 3))
        chooseEdit(from: try visibleTouchCenter(of: persistedRow, in: app), in: app)
        XCTAssertTrue(app.descendants(matching: .any)["edit-snip-text"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.descendants(matching: .any)["edit-snip-text"].value as? String, source)
    }

    func testContextActionsPublishHapticOutcomes() throws {
        continueAfterFailure = false
        let app = launchApp(withHapticsTrace: true)
        func expectHaptic(_ kind: String) {
            let trace = app.staticTexts["haptic-event"]
            let expected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label BEGINSWITH %@", kind + ":"), object: trace
            )
            XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 4), .completed)
        }
        createSnip("Menu feedback", in: app)
        expectHaptic("saved")
        let menuRow = row(named: "Menu feedback", in: app)
        menuRow.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.2)).tap()
        expectHaptic("markedDone")
        try visibleTouchCenter(of: menuRow, in: app).press(forDuration: 1)
        app.buttons["copy-snip"].tap()
        expectHaptic("copied")
        try visibleTouchCenter(of: menuRow, in: app).press(forDuration: 1)
        app.buttons["delete-context-snip"].tap()
        XCTAssertTrue(menuRow.waitForNonExistence(timeout: 4))
        expectHaptic("deleted")
    }

    func testUnavailableAttachmentOffersOnlyCopyTextOrCancel() throws {
        continueAfterFailure = false
        let app = launchApp(withCopyShareFixtures: true)

        try openCopyShareFixture(matching: "Copy unavailable fixture", in: app)
        chooseDetailAction("copy-snip", in: app)
        XCTAssertTrue(app.alerts["Some Files Are Unavailable"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Copy Text Only"].exists)
        XCTAssertTrue(app.buttons["Cancel"].exists)
        app.buttons["Copy Text Only"].tap()
        assertCopyStatus("Copied Text", in: app)
        let copied = collectionRow(named: "Copy unavailable fixture", in: app)
        let done = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Done"), object: copied
        )
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 3), .completed)

        let composer = app.descendants(matching: .any)["composer-text"].firstMatch
        composer.tap()
        composer.press(forDuration: 1)
        app.menuItems["Paste"].tap()
        XCTAssertEqual(composer.value as? String, "Copy unavailable fixture")
    }

    func testContextEditUsesInlineDraftAndPreservesAttachmentsOnCancel() throws {
        continueAfterFailure = false
        let storeName = "inline-edit-\(UUID().uuidString)"
        var app = launchApp(storeName: storeName, withCopyShareFixtures: true)
        let original = row(named: "Copy mixed fixture", in: app)
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        try visibleTouchCenter(of: original, in: app).press(forDuration: 1)
        app.buttons["edit-snip"].tap()

        let editor = app.descendants(matching: .any)["edit-snip-text"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        try visibleTouchCenter(of: app.buttons["remove-attachment-sample.png"], in: app).tap()
        try visibleTouchCenter(of: editor, in: app).tap()
        editor.typeText(" discarded")
        try visibleTouchCenter(of: app.buttons["edit-snip-cancel"], in: app).tap()
        confirmDiscardingEdit(in: app)

        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["compact-attachment-preview-sample.png"].exists)
        try visibleTouchCenter(of: original, in: app).press(forDuration: 1)
        app.buttons["edit-snip"].tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, "Copy mixed fixture")
        XCTAssertTrue(app.buttons["remove-attachment-sample.png"].exists)
        try visibleTouchCenter(of: editor, in: app).tap()
        editor.typeText(" saved")
        try saveSnipEdit(in: app)
        XCTAssertTrue(row(named: "Copy mixed fixture saved", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["compact-attachment-preview-sample.png"].exists)
        app.terminate()
        app = launchApp(storeName: storeName, withCopyShareFixtures: true)
        XCTAssertTrue(row(named: "Copy mixed fixture saved", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["compact-attachment-preview-sample.png"].exists)
    }

    func testRowMenuClosesAnUnchangedEditAndWaitsForAChangedOne() throws {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("Stays here", in: app)
        createSnip("Goes away", in: app)
        let editor = app.descendants(matching: .any)["edit-snip-text"]
        let leaving = row(named: "Goes away", in: app)
        let staying = row(named: "Stays here", in: app)

        chooseEdit(from: try visibleTouchCenter(of: leaving, in: app), in: app)
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: leaving, in: app).press(forDuration: 1)
        XCTAssertTrue(app.buttons["delete-context-snip"].waitForExistence(timeout: 3))
        app.buttons["delete-context-snip"].tap()
        XCTAssertTrue(leaving.waitForNonExistence(timeout: 4))
        XCTAssertTrue(editor.waitForNonExistence(timeout: 3), "Deleting the open snip closes its unchanged edit")

        chooseEdit(from: try visibleTouchCenter(of: staying, in: app), in: app)
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: editor, in: app).tap()
        editor.typeText(" edited")
        try visibleTouchCenter(of: staying, in: app).press(forDuration: 1)
        let edit = app.buttons["edit-snip"]
        XCTAssertTrue(edit.waitForExistence(timeout: 3), "The menu still leads back to the changed edit")
        XCTAssertFalse(app.buttons["delete-context-snip"].exists)
        edit.tap()
        XCTAssertTrue(edit.waitForNonExistence(timeout: 3))
        XCTAssertTrue((editor.value as? String)?.contains("edited") == true, "Reopening keeps the changes")
        let completion = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "completion-")).firstMatch
        let state = completion.value as? String
        completion.tap()
        XCTAssertFalse(editor.waitForNonExistence(timeout: 1))
        XCTAssertEqual(completion.value as? String, state, "Done waits for the changed edit")
        XCTAssertTrue((editor.value as? String)?.contains("edited") == true, "The changed edit stays open")
    }

    func testCreatesAndEditsTextSnip() throws {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("A useful thought", in: app)

        let savedText = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "A useful thought")
        ).firstMatch
        XCTAssertTrue(savedText.waitForExistence(timeout: 3))
        let composer = app.descendants(matching: .any)["composer-text"]
        expectation(
            for: NSPredicate(format: "value == %@ OR value == %@", "Add to Inbox…", ""),
            evaluatedWith: composer
        )
        waitForExpectations(timeout: 5)

        let snipRow = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "A useful thought")
        ).firstMatch
        XCTAssertTrue(snipRow.waitForExistence(timeout: 3))
        let touch = try visibleTouchCenter(of: snipRow, clippedTo: app.frame, in: app)
        chooseEdit(from: touch, in: app)
        let editor = app.descendants(matching: .any)["edit-snip-text"]
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        let inlineEditorScreenshot = XCTAttachment(screenshot: app.screenshot())
        inlineEditorScreenshot.name = "Inline Snip Editor"
        inlineEditorScreenshot.lifetime = .keepAlways
        add(inlineEditorScreenshot)
        try visibleTouchCenter(of: editor, clippedTo: app.frame, in: app).tap()
        editor.typeText(" updated")
        try visibleTouchCenter(of: app.buttons["edit-snip-save"], clippedTo: app.frame, in: app).tap()

        let updatedText = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "updated")
        ).firstMatch
        XCTAssertTrue(updatedText.waitForExistence(timeout: 3))
    }

    func testSearchKeepsTheEditingDraft() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createSnip("Inline draft", in: app)
        chooseEdit(from: row(named: "Inline draft", in: app)
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), in: app)
        let editor = app.descendants(matching: .any)["edit-snip-text"]
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        editor.typeText(" unsaved")
        let draft = "Inline draft unsaved"
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", draft), object: editor
        )], timeout: 5), .completed, "Actual text: \(String(describing: editor.value))")
        app.swipeDown()

        let search = openSearch(in: app)
        search.typeText("Missing entry")
        closeSearch(in: app)

        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        XCTAssertEqual(editor.value as? String, draft)

        let matchingSearch = openSearch(in: app)
        matchingSearch.typeText("Inline draft")
        let result = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "search-snip-"
        )).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 3))
        chooseEdit(from: result.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), in: app)
        XCTAssertTrue(result.waitForNonExistence(timeout: 3), "Opening a result closes search")
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        XCTAssertEqual(editor.value as? String, draft)
        editor.typeText(" from search")
        let sharedDraft = "Inline draft unsaved from search"
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", sharedDraft), object: editor
        )], timeout: 5), .completed, "Actual text: \(String(describing: editor.value))")
        app.buttons["edit-snip-save"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let saved = row(named: "Inline draft unsaved from search", in: app)
        dismissComposerKeyboard(in: app)
        enterSelection(in: app)
        saved.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["selection-actions"].isEnabled)
        let selectionSearch = openSearch(in: app)
        selectionSearch.typeText("Inline draft")
        XCTAssertTrue(result.waitForExistence(timeout: 3))
        chooseEdit(from: result.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), in: app)
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["selection-actions"].exists)
        app.buttons["edit-snip-cancel"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 3))
        XCTAssertTrue(saved.waitForExistence(timeout: 3))
    }

    func testSearchResultOpensInItsOwnListForEditing() throws {
        continueAfterFailure = false
        let app = launchApp(withCopyShareFixtures: true)
        createList("Work", in: app)
        let search = openSearch(in: app)
        search.typeText("Copy mixed fixture")
        let result = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@",
            "search-snip-", "Copy mixed fixture"
        )).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 3))
        chooseEdit(from: try visibleSearchResultTouchCenter(identifiedBy: result.identifier, in: app), in: app)
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        let editor = app.descendants(matching: .any)["edit-snip-text"]
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        XCTAssertEqual(editor.value as? String, "Copy mixed fixture")
        try visibleTouchCenter(of: app.buttons["remove-attachment-sample.png"], in: app).tap()
        editor.typeText(" unsaved")
        let text = "Copy mixed fixture unsaved"
        XCTAssertEqual(editor.value as? String, text)
        try visibleTouchCenter(of: app.buttons["edit-snip-save"], in: app).tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 3))

        let saved = row(named: text, in: app)
        chooseEdit(from: try visibleTouchCenter(of: saved, in: app), in: app)
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        XCTAssertEqual(editor.value as? String, text)
        XCTAssertFalse(app.buttons["remove-attachment-sample.png"].exists)
        try visibleTouchCenter(of: app.buttons["edit-snip-cancel"], in: app).tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 3))
        XCTAssertTrue(saved.waitForExistence(timeout: 3))
    }

    func testContextMoveSendsSnipToAnExistingList() throws {
        continueAfterFailure = false
        let app = launchApp()
        openNewList(in: app)
        let name = app.textFields["list-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 3))
        name.tap()
        name.typeText("Work")
        app.buttons["save-list"].tap()

        let workList = listControl(named: "Work", in: app)
        if workList.waitForExistence(timeout: 1) {
            if !workList.isSelected { workList.tap() }
        } else {
            XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
        }
        createSnip("Move this", in: app)

        let moveRow = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Move this")
        ).firstMatch
        XCTAssertTrue(moveRow.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: moveRow, in: app).press(forDuration: 1)
        app.buttons["move-snip"].tap()
        let inboxDestination = app.collectionViews.buttons.matching(
            NSPredicate(format: "label == %@", "Inbox")
        ).element
        XCTAssertTrue(inboxDestination.waitForExistence(timeout: 3))
        inboxDestination.tap()
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(listControl(named: "Inbox", in: app).isSelected)
        let inboxContents = selectedListContents(in: app)
        let moved = inboxContents.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'snip-' AND NOT identifier BEGINSWITH 'snip-text-' AND label BEGINSWITH %@",
            "Move this"
        )).element
        XCTAssertTrue(moved.waitForExistence(timeout: 3))
    }

    func testDeleteToastUndoRestoresSnip() throws {
        continueAfterFailure = false
        let app = launchApp(darkMode: true)
        createSnip("Undo this", in: app)
        let presentation = try deleteSnipAndCaptureToast(named: "Undo this", in: app)
        let action = try capturedSnapshot(identifiedBy: "toast-action", in: presentation.state)
        XCTAssertEqual(action.label, "Undo deletion")
        XCTAssertTrue(action.isEnabled)
        XCTAssertTrue(presentation.state.frame.contains(action.frame))
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: action.frame.midX - presentation.state.frame.minX,
            dy: action.frame.minY + action.frame.height * 0.1 - presentation.state.frame.minY
        )).tap()
        XCTAssertTrue(row(named: "Undo this", in: app).waitForExistence(timeout: 3))
    }

    func testDeleteToastPresentationInDarkMode() throws {
        continueAfterFailure = false
        let size = CGSize(width: 100, height: 60)
        for color in [UIColor.black, UIColor.white] {
            let blank = UIGraphicsImageRenderer(size: size).image { context in
                context.cgContext.setFillColor(color.cgColor)
                context.cgContext.fill(CGRect(origin: .zero, size: size))
            }
            XCTAssertFalse(
                hasDarkLabelOnLightBackground(blank),
                "A blank image cannot prove the filled Undo button and contrasting label."
            )
        }
        let app = launchApp(darkMode: true)
        createSnip("Inspect delete feedback", in: app)
        let presentation = try deleteSnipAndCaptureToast(named: "Inspect delete feedback", in: app)
        let state = presentation.state
        let toast = try capturedSnapshot(identifiedBy: "app-toast", in: state)
        let action = try capturedSnapshot(identifiedBy: "toast-action", in: state)
        let composer = try capturedSnapshot(identifiedBy: "composer-text", in: state)
        let screenshot = presentation.screenshot
        let source = try XCTUnwrap(screenshot.image.cgImage)
        let scale = CGAffineTransform(
            scaleX: CGFloat(source.width) / state.frame.width,
            y: CGFloat(source.height) / state.frame.height
        )
        let actionRect = action.frame
            .offsetBy(dx: -state.frame.minX, dy: -state.frame.minY)
            .applying(scale).integral
        let actionImage = UIImage(cgImage: try XCTUnwrap(source.cropping(to: actionRect)))

        XCTAssertLessThan(toast.frame.width, state.frame.width - 48)
        XCTAssertLessThanOrEqual(toast.frame.height, 60)
        XCTAssertLessThanOrEqual(toast.frame.maxY, composer.frame.minY)
        XCTAssertGreaterThanOrEqual(action.frame.height, 44)
        XCTAssertEqual(action.label, "Undo deletion")
        XCTAssertTrue(
            hasDarkLabelOnLightBackground(actionImage),
            "The Undo label must contrast with its light button background in dark mode."
        )
        let actionAttachment = XCTAttachment(
            data: try XCTUnwrap(actionImage.pngData()), uniformTypeIdentifier: "public.png"
        )
        actionAttachment.name = "Filled toast action"
        actionAttachment.lifetime = .keepAlways
        add(actionAttachment)
        let proof = XCTAttachment(screenshot: screenshot)
        proof.name = "Delete toast above compact controls"
        proof.lifetime = .keepAlways
        add(proof)
    }

    private func deleteSnipAndCaptureToast(
        named text: String, in app: XCUIApplication
    ) throws -> (state: any XCUIElementSnapshot, screenshot: XCUIScreenshot) {
        let snip = row(named: text, in: app)
        XCTAssertTrue(snip.waitForExistence(timeout: 3))
        let snipID = snip.identifier
        try visibleTouchCenter(of: snip, in: app).press(forDuration: 1)
        app.buttons["delete-context-snip"].tap()
        // Capture once the toast is up, so the capture does not race the menu's dismissal.
        // Read it from one snapshot after that: live AX queries can outlast transient feedback.
        XCTAssertTrue(app.descendants(matching: .any)["app-toast"].waitForExistence(timeout: 3))
        let screenshot = XCUIScreen.main.screenshot()
        let state = try app.snapshot()
        XCTAssertTrue(matchingSnapshots(identifiedBy: snipID, in: state).isEmpty)
        _ = try capturedSnapshot(identifiedBy: "app-toast", in: state)
        return (state, screenshot)
    }

    private func capturedSnapshot(
        identifiedBy identifier: String, in state: any XCUIElementSnapshot
    ) throws -> any XCUIElementSnapshot {
        let matches = matchingSnapshots(identifiedBy: identifier, in: state)
        XCTAssertEqual(matches.count, 1, "The captured interface must contain one \(identifier).")
        return try XCTUnwrap(matches.first)
    }

    func testDeleteToastKeepsUndoReachableDuringSearch() throws {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("Search after deleting", in: app)
        let hasSidebar = app.buttons["clipboard-sidebar"].exists

        let snip = row(named: "Search after deleting", in: app)
        XCTAssertTrue(snip.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: snip, in: app).press(forDuration: 1)
        app.buttons["delete-context-snip"].tap()

        let toast = app.descendants(matching: .any)["app-toast"]
        XCTAssertTrue(toast.waitForExistence(timeout: 3))
        app.buttons["Search"].tap()
        let search = app.searchFields["Search"]
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        XCTAssertTrue(toast.exists)
        let toastFrame = toast.frame
        let searchFrame = search.frame
        if hasSidebar {
            XCTAssertLessThanOrEqual(searchFrame.maxY, toastFrame.minY, "Sidebar layout places Search at the top.")
        } else {
            XCTAssertLessThanOrEqual(toastFrame.maxY, searchFrame.minY, "Compact layout places Search at the bottom.")
        }
        XCTAssertGreaterThanOrEqual(toastFrame.minY, 0)
        XCTAssertTrue(app.buttons["toast-action"].isHittable)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Delete toast beside active search"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["toast-action"].tap()
        if hasSidebar {
            XCTAssertTrue(search.waitForNonExistence(timeout: 3), "Tapping Undo outside native Search dismisses it.")
        } else {
            closeSearch(in: app)
        }
        XCTAssertTrue(row(named: "Search after deleting", in: app).waitForExistence(timeout: 3))
    }

    func testSearchDoesNotExtendDeleteUndoWindow() throws {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("Undo expires", in: app)

        let snip = row(named: "Undo expires", in: app)
        try visibleTouchCenter(of: snip, in: app).press(forDuration: 1)
        app.buttons["delete-context-snip"].tap()
        let latestExpiry = ProcessInfo.processInfo.systemUptime + 7
        let toast = app.descendants(matching: .any).matching(identifier: "app-toast").firstMatch
        XCTAssertTrue(toast.waitForExistence(timeout: 3), "Delete must offer Undo before Search opens.")
        XCTAssertFalse(snip.exists, "The delete must remove the snip before Search opens.")
        app.buttons["Search"].tap()
        XCTAssertTrue(app.searchFields["Search"].waitForExistence(timeout: 3))
        let remaining = max(0, latestExpiry - ProcessInfo.processInfo.systemUptime)
        XCTAssertTrue(toast.waitForNonExistence(timeout: remaining), "Search extended the delete Undo window.")
    }

    private func hasDarkLabelOnLightBackground(_ image: UIImage) -> Bool {
        guard let source = image.cgImage else { return false }
        let crop = CGRect(
            x: CGFloat(source.width) * 0.2,
            y: CGFloat(source.height) * 0.25,
            width: CGFloat(source.width) * 0.6,
            height: CGFloat(source.height) * 0.5
        ).integral
        guard let labelArea = source.cropping(to: crop) else { return false }

        let width = labelArea.width
        let height = labelArea.height
        var pixels = [UInt8](repeating: 255, count: width * height)
        return pixels.withUnsafeMutableBytes { pointer in
            guard let context = CGContext(
                data: pointer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }

            context.draw(labelArea, in: CGRect(x: 0, y: 0, width: width, height: height))
            let darkPixels = pointer.lazy.filter { $0 < 128 }.count
            return darkPixels > 0 && darkPixels * 2 < pointer.count
        }
    }

    func testDoneSnackbarUndoReopensTheSnip() {
        let app = launchApp()
        createSnip("Undo marking Done", in: app)
        let snipID = row(named: "Undo marking Done", in: app).identifier
        let snip = activeSnipRows(in: app).matching(identifier: snipID).firstMatch
        snip.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.2)).tap()
        let done = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Done"), object: snip
        )
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 3), .completed)
        let action = app.buttons["toast-action"]
        XCTAssertTrue(action.waitForExistence(timeout: 3))
        XCTAssertEqual(action.label, "Undo marking Done")
        action.tap()
        let reopened = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Not Done"), object: snip
        )
        XCTAssertEqual(XCTWaiter.wait(for: [reopened], timeout: 3), .completed)
        XCTAssertFalse(action.exists)
    }

    func testDoneUndoRemainsActionableInSettings() {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("Undo while Settings is open", in: app)
        let snipID = row(named: "Undo while Settings is open", in: app).identifier
        activeSnipRows(in: app).matching(identifier: snipID).firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.2)).tap()

        openSettings(in: app)

        let undo = app.buttons["toast-action"]
        XCTAssertTrue(undo.waitForExistence(timeout: 2))
        XCTAssertEqual(app.buttons.matching(identifier: "toast-action").count, 1)
        XCTAssertTrue(undo.isHittable)
        XCTAssertEqual(undo.label, "Undo marking Done")
        undo.tap()
        XCTAssertTrue(undo.waitForNonExistence(timeout: 2))
        XCTAssertTrue(app.switches["haptics-toggle"].exists)
        app.navigationBars.buttons["Done"].tap()
        let reopened = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Not Done"), object: activeSnipRows(in: app).matching(identifier: snipID).firstMatch
        )
        XCTAssertEqual(XCTWaiter.wait(for: [reopened], timeout: 3), .completed)
    }

    func testTappingCompletionCircleTogglesWithoutEditingOrSelecting() throws {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("Tap the completion circle", in: app)
        let snip = row(named: "Tap the completion circle", in: app)
        snip.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.2)).tap()
        let becameDone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Done"), object: snip
        )
        XCTAssertEqual(XCTWaiter.wait(for: [becameDone], timeout: 3), .completed)
        XCTAssertFalse(app.buttons["selection-actions"].exists)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Tappable completion circle"
        proof.lifetime = .keepAlways
        add(proof)
        snip.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.2)).tap()
        let becameNotDone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Not Done"), object: snip
        )
        XCTAssertEqual(XCTWaiter.wait(for: [becameNotDone], timeout: 3), .completed)
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Tap the completion circle", in: app), in: app).tap()
        XCTAssertTrue(app.buttons["selection-actions"].isEnabled)
        XCTAssertTrue(collectionRow(named: "Tap the completion circle", in: app).waitForNonExistence(timeout: 3))
        XCTAssertEqual(app.buttons["gathered-stack"].value as? String, "1 item")
        app.buttons["finish-selecting"].tap()
        XCTAssertTrue(collectionRow(named: "Tap the completion circle", in: app).waitForExistence(timeout: 3))
        XCTAssertEqual(row(named: "Tap the completion circle", in: app).value as? String, "Not Done")
    }
}
