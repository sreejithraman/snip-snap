import UIKit
import XCTest

extension SnipSnapiOSUITests {
    func testClipboardAndSelectorPreserveNavigationAndDraft() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createSnip("Selection fixture", in: app)
        let composer = app.textViews["composer-text"]
        try visibleTouchCenter(of: composer, in: app).tap()
        composer.typeText("Unsent draft")
        dismissComposerKeyboard(in: app)
        let clipboard = app.buttons["clipboard-tab"]
        tapVisibleSelectorTab(clipboard, in: app)
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(composer.exists)
        let inbox = compactListTab(named: "Inbox", in: app)
        XCTAssertFalse(inbox.isSelected)
        tapVisibleSelectorTab(inbox, in: app)
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        XCTAssertEqual(composer.value as? String, "Unsent draft")
        XCTAssertTrue(inbox.isSelected)
        let search = openSearch(in: app)
        search.typeText("Draft search")
        closeSearch(in: app)
        _ = try visibleTouchCenter(of: composer, in: app)
        XCTAssertEqual(composer.value as? String, "Unsent draft")
        dismissComposerKeyboard(in: app)
        let selectorBeforeSelection = app.descendants(matching: .any)["list-selector"].frame
        enterSelection(in: app)
        XCTAssertTrue(composer.waitForNonExistence(timeout: 3))
        XCTAssertEqual(app.descendants(matching: .any)["list-selector"].frame.midY,
                       selectorBeforeSelection.midY, accuracy: 2)
        app.buttons["finish-selecting"].tap()
        _ = try visibleTouchCenter(of: composer, in: app)
        XCTAssertEqual(composer.value as? String, "Unsent draft")
        tapVisibleSelectorTab(clipboard, in: app)
        XCTAssertTrue(clipboard.isSelected)
        let selector = app.descendants(matching: .any)["list-selector"]
        XCTAssertEqual(clipboard.frame.midX, selector.frame.midX, accuracy: 2)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Clipboard selected inside list strip"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        tapVisibleSelectorTab(clipboard, in: app, reselect: true)
        let newList = app.buttons["list-management-new"]
        XCTAssertTrue(newList.waitForExistence(timeout: 3))
        newList.tap()
        let field = app.textFields["list-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        field.tap()
        field.typeText("From Clipboard")
        app.buttons["save-list"].tap()
        XCTAssertTrue(libraryPage(named: "From Clipboard", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(compactListTab(named: "From Clipboard", in: app).isSelected)
    }

    func testSelectorSwipeReturnsToCompactWidth() throws {
        continueAfterFailure = false
        let app = launchApp(withHapticsTrace: true)
        try requireCompactSelector(in: app)
        let restingFrame = app.descendants(matching: .any)["list-selector"].frame
        XCTAssertEqual(restingFrame.midX, compactControlsRow(in: app).midX, accuracy: 2)
        app.buttons["clipboard-tab"].tap()
        let initialEvent = app.staticTexts["haptic-event"].label
        XCTAssertTrue(initialEvent.hasPrefix("selection:"))
        let selector = app.descendants(matching: .any)["list-selector"]
        let restingWidth = selector.frame.width
        XCTAssertEqual(restingWidth, restingFrame.width, accuracy: 2)
        XCTAssertEqual(selector.frame.midX, restingFrame.midX, accuracy: 2)
        let start = selector.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(
            forDuration: 0.05,
            thenDragTo: start.withOffset(CGVector(dx: -20, dy: 0)),
            withVelocity: XCUIGestureVelocity(rawValue: 80),
            thenHoldForDuration: 0.5
        )
        XCTAssertEqual(app.staticTexts["haptic-event"].label, initialEvent)
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).exists)
        start.press(
            forDuration: 0.05,
            thenDragTo: start.withOffset(CGVector(dx: -130, dy: 0)),
            withVelocity: XCUIGestureVelocity(rawValue: 80),
            thenHoldForDuration: 1
        )
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        XCTAssertEqual(selector.frame.width, restingWidth, accuracy: 2)
        XCTAssertEqual(selector.frame.midX, restingFrame.midX, accuracy: 2)
        XCTAssertLessThan(selector.frame.maxX, app.buttons["Search"].frame.minX)
        XCTAssertTrue(compactListTab(named: "Inbox", in: app).isSelected)
        XCTAssertTrue(app.buttons["paste-to-clipboard"].isEnabled)
        let switchedEvent = app.staticTexts["haptic-event"].label
        XCTAssertTrue(switchedEvent.hasPrefix("selection:"))
        XCTAssertNotEqual(switchedEvent, initialEvent)
        let back = selector.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        back.press(
            forDuration: 0.05,
            thenDragTo: back.withOffset(CGVector(dx: 130, dy: 0)),
            withVelocity: XCUIGestureVelocity(rawValue: 80),
            thenHoldForDuration: 1
        )
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["paste-to-clipboard"].waitForExistence(timeout: 3))
        XCTAssertEqual(selector.frame.width, restingWidth, accuracy: 2)
        XCTAssertEqual(selector.frame.midX, restingFrame.midX, accuracy: 2)
        XCTAssertTrue(app.staticTexts["haptic-event"].label.hasPrefix("selection:"))
        XCTAssertNotEqual(app.staticTexts["haptic-event"].label, switchedEvent)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Compact centered selector after swiping"
        proof.lifetime = .keepAlways
        add(proof)
    }

    func testTabDragKeepsEachListsContentDraftAndContextActions() throws {
        continueAfterFailure = false
        let app = launchApp(darkMode: true)
        try requireCompactSelector(in: app)
        createSnip("Inbox page note", in: app)
        let composer = app.textViews["composer-text"]
        try visibleTouchCenter(of: composer, in: app).tap()
        composer.typeText("Inbox unsent draft")
        dismissComposerKeyboard(in: app)
        createList("Work", in: app)
        createSnip("Work page note", in: app)
        try visibleTouchCenter(of: composer, in: app).tap()
        composer.typeText("Work unsent draft")
        dismissComposerKeyboard(in: app)

        func dragTabs(_ distance: CGFloat) throws {
            let selector = app.descendants(matching: .any)["list-selector"]
            _ = try visibleTouchCenter(of: app.buttons["Search"], in: app)
            let start = selector.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(
                forDuration: 0.05,
                thenDragTo: start.withOffset(CGVector(dx: distance, dy: 0)),
                withVelocity: XCUIGestureVelocity(rawValue: 100),
                thenHoldForDuration: 0.2
            )
        }

        try dragTabs(20)
        XCTAssertTrue(compactListTab(named: "Work", in: app).isSelected)
        XCTAssertEqual(composer.value as? String, "Work unsent draft")
        try dragTabs(140)
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        _ = try visibleTouchCenter(of: row(named: "Inbox page note", in: app), in: app)
        // Visited pages stay mounted to preserve native scroll and navigation state.
        // Their rows must stop accepting input when another list becomes active.
        XCTAssertFalse(collectionRow(named: "Work page note", in: app).isHittable)
        XCTAssertFalse(collectionRow(named: "Work page note", in: app).isEnabled)
        // Pages move by layer translation; accessibility frames must follow it.
        XCTAssertTrue(collectionRow(named: "Work page note", in: app).frame.intersection(app.frame).isEmpty)
        _ = try visibleTouchCenter(of: composer, in: app)
        XCTAssertEqual(composer.value as? String, "Inbox unsent draft")

        try dragTabs(-140)
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
        _ = try visibleTouchCenter(of: row(named: "Work page note", in: app), in: app)
        XCTAssertFalse(collectionRow(named: "Inbox page note", in: app).isHittable)
        XCTAssertFalse(collectionRow(named: "Inbox page note", in: app).isEnabled)
        XCTAssertTrue(collectionRow(named: "Inbox page note", in: app).frame.intersection(app.frame).isEmpty)
        _ = try visibleTouchCenter(of: composer, in: app)
        XCTAssertEqual(composer.value as? String, "Work unsent draft")

        let workRow = row(named: "Work page note", in: app)
        try visibleTouchCenter(of: workRow, in: app).press(forDuration: 1)
        app.buttons["Pin"].tap()
        XCTAssertTrue(compactListTab(named: "Work", in: app).isSelected)
        XCTAssertEqual(composer.value as? String, "Work unsent draft")

        func dragAcrossTabs(_ distance: CGFloat) throws {
            let selector = app.descendants(matching: .any)["list-selector"]
            _ = try visibleTouchCenter(of: app.buttons["Search"], in: app)
            let start = selector.coordinate(withNormalizedOffset: CGVector(
                dx: distance > 0 ? 0.05 : 0.95, dy: 0.5
            ))
            start.press(
                forDuration: 0.05,
                thenDragTo: start.withOffset(CGVector(dx: distance, dy: 0)),
                withVelocity: XCUIGestureVelocity(rawValue: 100),
                thenHoldForDuration: 0.3
            )
        }
        try dragAcrossTabs(260)
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(composer.exists)
        try dragAcrossTabs(-260)
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
        _ = try visibleTouchCenter(of: composer, in: app)
        let title = pageTitle(named: "Work", in: app)
        XCTAssertTrue(title.exists)
        XCTAssertFalse(title.frame.intersection(libraryPage(named: "Work", in: app).frame).intersection(app.frame).isEmpty)
        XCTAssertTrue(
            hasVisibleTitlePixels(title.screenshot()),
            "The page title must be drawn after returning across several tabs."
        )
        XCTAssertEqual(composer.value as? String, "Work unsent draft")
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Work page and draft after tab drag and row action"
        proof.lifetime = .keepAlways
        add(proof)
    }

    private func hasVisibleTitlePixels(_ screenshot: XCUIScreenshot) -> Bool {
        guard let image = screenshot.image.cgImage else { return false }
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        return pixels.withUnsafeMutableBytes { pointer in
            guard let context = CGContext(
                data: pointer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            // Compare with the background rather than a brightness cutoff: a tinted title
            // on a dark bar is darker than any fixed cutoff, and a light bar is brighter.
            var histogram = [Int](repeating: 0, count: 256)
            for value in pointer { histogram[Int(value)] += 1 }
            let background = histogram.indices.max { histogram[$0] < histogram[$1] } ?? 0
            return pointer.filter { abs(Int($0) - background) > 40 }.count > 100
        }
    }

    func testSelectorFitsBesideControlsAtLargestTextSize() throws {
        continueAfterFailure = false
        let app = launchApp(contentSizeCategory: .accessibilityExtraExtraExtraLarge)
        try requireCompactSelector(in: app)
        let selector = app.descendants(matching: .any)["list-selector"]
        let start = selector.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 130, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        let paste = app.buttons["paste-to-clipboard"]
        let search = app.buttons["Search"]
        XCTAssertGreaterThan(paste.frame.width, 48)
        let row = compactControlsRow(in: app)
        XCTAssertEqual(selector.frame.midX, row.midX, accuracy: 2)
        XCTAssertEqual(selector.frame.width, min(256, row.width + 32 - 168), accuracy: 2)
        XCTAssertGreaterThanOrEqual(selector.frame.minX - paste.frame.maxX, 7)
        XCTAssertGreaterThanOrEqual(search.frame.minX - selector.frame.maxX, 7)
        XCTAssertFalse(app.searchFields["Search"].exists)
    }

    func testSelectorPullThresholdCancelAndCreate() throws {
        continueAfterFailure = false
        let app = launchApp(withHapticsTrace: true)
        try requireCompactSelector(in: app)
        let inbox = compactListTab(named: "Inbox", in: app)
        XCTAssertTrue(inbox.waitForExistence(timeout: 5))
        let edge = app.descendants(matching: .any)["list-selector"]
            .coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        edge.press(
            forDuration: 0.05,
            thenDragTo: edge.withOffset(CGVector(dx: -80, dy: 0)),
            withVelocity: XCUIGestureVelocity(rawValue: 40),
            thenHoldForDuration: 0.6
        )
        XCTAssertFalse(app.textFields["list-name"].exists)
        XCTAssertTrue(inbox.isSelected)
        XCTAssertEqual(app.staticTexts["haptic-event"].label, "none")

        edge.press(
            forDuration: 0.05,
            thenDragTo: edge.withOffset(CGVector(dx: -175, dy: 0)),
            withVelocity: XCUIGestureVelocity(rawValue: 40),
            thenHoldForDuration: 1
        )
        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["composer-text"].exists)
        XCTAssertTrue(app.buttons["cancel-new-list"].exists)
        let field = app.textFields["list-name"]
        field.tap()
        field.typeText("Travel")
        app.buttons["save-list"].tap()
        let travel = compactListTab(named: "Travel", in: app)
        XCTAssertTrue(travel.waitForExistence(timeout: 4))
        XCTAssertTrue(travel.isSelected)
        XCTAssertTrue(libraryPage(named: "Travel", in: app).exists)
        let center = travel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 140, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(inbox.isSelected)
    }

    func testSelectorPullFromClipboardCreatesList() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        let clipboard = app.buttons["clipboard-tab"]
        clipboard.tap()
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))

        let edge = app.descendants(matching: .any)["list-selector"]
            .coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.5))
        edge.press(
            forDuration: 0.05,
            thenDragTo: edge.withOffset(CGVector(dx: -min(300, edge.screenPoint.x - 4), dy: 0)),
            withVelocity: XCUIGestureVelocity(rawValue: 40),
            thenHoldForDuration: 0.8
        )
        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
    }

    func testSelectorDeleteListKeepsItsSnips() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createList("Work", color: "blue", in: app)
        createSnip("Keep this note", in: app)
        createList("Travel", color: "violet", in: app)
        createSnip("Keep the travel note", in: app)
        let work = compactListTab(named: "Work", in: app)
        work.tap()
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
        work.press(forDuration: 0.7)
        XCTAssertTrue(app.buttons["Delete Travel"].waitForExistence(timeout: 3))
        let managerProof = XCTAttachment(screenshot: app.screenshot())
        managerProof.name = "Colored list titles and leading reorder handles"
        managerProof.lifetime = .keepAlways
        add(managerProof)
        app.buttons["Delete Travel"].tap()
        let travelDialog = app.alerts["Delete Travel?"]
        XCTAssertTrue(travelDialog.waitForExistence(timeout: 3))
        travelDialog.buttons["Cancel"].tap()
        XCTAssertTrue(compactListTab(named: "Travel", in: app).exists)
        app.buttons["Delete Travel"].tap()
        XCTAssertTrue(travelDialog.waitForExistence(timeout: 3))
        let dialogProof = XCTAttachment(screenshot: app.screenshot())
        dialogProof.name = "Centered list deletion dialog"
        dialogProof.lifetime = .keepAlways
        add(dialogProof)
        travelDialog.buttons["Delete List"].tap()
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3), "Deleting another list must preserve the current page.")
        XCTAssertTrue(work.isSelected)
        XCTAssertFalse(compactListTab(named: "Travel", in: app).exists)
        work.press(forDuration: 0.7)
        XCTAssertTrue(app.buttons["Delete Work"].waitForExistence(timeout: 3))
        app.buttons["Delete Work"].tap()
        XCTAssertTrue(app.alerts["Delete Work?"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["The snips in this list will move to Inbox."].waitForExistence(timeout: 3))
        app.buttons["Delete List"].tap()
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(row(named: "Keep this note", in: app).exists)
        XCTAssertTrue(row(named: "Keep the travel note", in: app).exists)
        XCTAssertFalse(work.exists)
    }

    func testSelectorLongPressReordersListsAndHidesWhileEditing() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        for name in ["Work", "Travel", "Reading"] { createList(name, in: app) }
        let readingTab = compactListTab(named: "Reading", in: app)
        let workTab = compactListTab(named: "Work", in: app)
        let readingID = String(readingTab.identifier.dropFirst("list-tab-".count))
        let workID = String(workTab.identifier.dropFirst("list-tab-".count))
        readingTab.press(forDuration: 0.7)
        let close = app.buttons["list-management-close"]
        XCTAssertTrue(close.waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Lists"].exists)
        let clipboard = app.buttons["list-management-select-clipboard"]
        let inbox = app.buttons["list-management-select-00000000-0000-0000-0000-000000000001"]
        XCTAssertFalse(clipboard.exists)
        XCTAssertFalse(inbox.exists)
        XCTAssertFalse(app.buttons["Reorder Clipboard"].exists)
        XCTAssertFalse(app.buttons["Reorder Inbox"].exists)
        let reading = app.buttons["list-management-select-" + readingID]
        let work = app.buttons["list-management-select-" + workID]
        let source = app.cells.containing(.button, identifier: reading.identifier).firstMatch
        let destination = app.cells.containing(.button, identifier: work.identifier).firstMatch
        XCTAssertTrue(source.exists)
        XCTAssertTrue(destination.exists)
        let grabber = app.buttons["Reorder Reading"]
        XCTAssertTrue(grabber.exists)
        grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.4, thenDragTo:
                destination.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.1)))
        let reordered = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in reading.frame.minY < work.frame.minY }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reordered], timeout: 4), .completed)
        XCTAssertTrue(close.exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Glass manager after dragging Reading before Work"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 3))
        readingTab.press(forDuration: 0.7)
        XCTAssertTrue(close.waitForExistence(timeout: 3))
        app.buttons["list-management-edit-" + readingID].tap()
        let name = app.textFields["list-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 3))
        name.tap()
        name.typeText(" draft")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
        XCTAssertEqual(name.value as? String, "Reading draft")
        app.buttons["save-list"].tap()
        XCTAssertTrue(libraryPage(named: "Reading draft", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        let renamedTab = compactListTab(named: "Reading draft", in: app)
        XCTAssertTrue(renamedTab.waitForExistence(timeout: 3))
        renamedTab.press(forDuration: 0.7)
        XCTAssertTrue(close.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Edit Reading draft"].exists)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 3))
    }

    func testSelectorManyListsAndSelectedMenu() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        for name in ["Work", "Travel", "Reading", "Ideas", "A long list name for later"] {
            createList(name, in: app)
            XCTAssertTrue(libraryPage(named: name, in: app).waitForExistence(timeout: 3))
        }
        let last = compactListTab(named: "A long list name for later", in: app)
        XCTAssertTrue(last.isSelected)
        let selector = app.descendants(matching: .any)["list-selector"]
        XCTAssertEqual(last.frame.midX, selector.frame.midX, accuracy: 2)
        last.press(forDuration: 0.7)
        XCTAssertTrue(app.buttons["list-management-new"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Edit A long list name for later"].exists)
        XCTAssertTrue(app.buttons["Delete A long list name for later"].exists)
        let panelScreenshot = XCTAttachment(screenshot: app.screenshot())
        panelScreenshot.name = "Floating glass list manager"
        panelScreenshot.lifetime = .keepAlways
        add(panelScreenshot)
        app.buttons["list-management-new"].tap()
        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 3))
        app.buttons["save-list"].tap()
        last.tap()
        XCTAssertTrue(last.waitForExistence(timeout: 3))
        XCTAssertTrue(last.isSelected)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Content-sized selector with long name"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testNewListFromClipboardWithSeveralListsCanCancelBackToClipboard() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        for name in ["Work", "Travel", "Reading"] {
            createList(name, in: app)
        }
        func swipeToPreviousPage(_ expectedTitle: String) {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 180, dy: 0)))
            XCTAssertTrue(libraryPage(named: expectedTitle, in: app).waitForExistence(timeout: 3))
        }
        for title in ["Travel", "Work", "Inbox", "Clipboard"] {
            swipeToPreviousPage(title)
        }
        let clipboard = app.descendants(matching: .any)["clipboard-tab"]
        XCTAssertTrue(clipboard.waitForExistence(timeout: 3))
        clipboard.tap()
        let newList = app.buttons["list-management-new"]
        XCTAssertTrue(newList.waitForExistence(timeout: 3))
        newList.tap()
        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
        app.buttons["cancel-new-list"].tap()
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(compactListTab(named: "New List", in: app).exists)
    }

    func testTrailingPagePullCreatesListAfterEditingAnotherPage() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        createList("Travel", in: app)
        openListEditor(named: "Work", in: app)
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.textFields["list-name"].value as? String, "Work")
        app.buttons["save-list"].tap()
        XCTAssertTrue(app.textFields["list-name"].waitForNonExistence(timeout: 3))
        let nextPage = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.7))
        nextPage.press(forDuration: 0.05, thenDragTo: nextPage.withOffset(CGVector(dx: -180, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Travel", in: app).waitForExistence(timeout: 3))

        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.55))
        start.press(
            forDuration: 0.05,
            thenDragTo: start.withOffset(CGVector(dx: -240, dy: 0)),
            withVelocity: XCUIGestureVelocity(rawValue: 40),
            thenHoldForDuration: 0.4
        )

        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
    }

    /// Runs on both layouts: compact list tabs on iPhone, sidebar or rail rows on iPad.
    func testCompactListTabsCreateAndSwitchLists() throws {
        continueAfterFailure = false
        let app = launchApp()
        let listsShown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.buttons["list-Inbox"].exists || app.descendants(matching: .any)["list-selector"].exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [listsShown], timeout: 5), .completed)

        let inbox = listControl(named: "Inbox", in: app)
        XCTAssertTrue(inbox.waitForExistence(timeout: 3))
        XCTAssertTrue(inbox.isSelected)

        createList("Work", in: app)
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
        let work = listControl(named: "Work", in: app)
        XCTAssertTrue(work.waitForExistence(timeout: 3))
        XCTAssertTrue(work.isSelected)

        inbox.tap()
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(inbox.isSelected)
    }

    func testNewListNameCollisionStillOpensEditorAndExplainsRenameConflict() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        openNewList(in: app)
        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 3))
        try visibleTouchCenter(of: app.buttons["save-list"], in: app).tap()
        XCTAssertTrue(libraryPage(named: "New List", in: app).waitForExistence(timeout: 3))

        openNewList(in: app)
        let field = app.textFields["list-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
        let createButtonHeight = app.buttons["save-list"].frame.height
        XCTAssertGreaterThanOrEqual(createButtonHeight, 44)
        XCTAssertLessThanOrEqual(createButtonHeight, 50)
        let editor = XCTAttachment(screenshot: app.screenshot())
        editor.name = "Add List with an existing New List"
        editor.lifetime = .keepAlways
        add(editor)

        field.tap()
        field.typeText("New List")
        try visibleTouchCenter(of: app.buttons["save-list"], in: app).tap()
        let inlineError = app.descendants(matching: .any)["inline-operation-error"]
        XCTAssertTrue(inlineError.waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["A list with that name already exists. Choose another name."].exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        let error = XCTAttachment(screenshot: app.screenshot())
        error.name = "Clear duplicate list name error"
        error.lifetime = .keepAlways
        add(error)
        XCTAssertTrue(field.exists)
        XCTAssertEqual(field.value as? String, "New List")
        field.tap()
        field.typeText(" for Work")
        try visibleTouchCenter(of: app.buttons["save-list"], in: app).tap()
        XCTAssertTrue(libraryPage(named: "New List for Work", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(compactListTab(named: "New List", in: app).exists)
    }

    func testListEditorLetsTheUserChooseAnIcon() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)

        openNewList(in: app)
        let field = app.textFields["list-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.tap()
        XCTAssertFalse(app.descendants(matching: .any)["composer-text"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
        XCTAssertTrue(app.buttons["cancel-new-list"].exists)
        field.typeText("Starred")
        let tabs = app.segmentedControls["list-appearance-picker"]
        XCTAssertTrue(tabs.buttons["Color"].isSelected)
        app.buttons["list-color-yellow"].tap()
        app.buttons["list-icon-preview"].tap()
        XCTAssertTrue(tabs.buttons["Icon"].isSelected)
        let initials = app.buttons["list-icon-none"]
        let star = app.buttons["list-icon-star.fill"].firstMatch
        XCTAssertTrue(initials.waitForExistence(timeout: 5))
        XCTAssertTrue(initials.isSelected)
        XCTAssertGreaterThanOrEqual(initials.frame.width, 44)
        XCTAssertGreaterThanOrEqual(initials.frame.height, 44)
        // Recent icons come before the star, so compare with whichever symbol is first.
        let firstSymbol = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'list-icon-' AND NOT identifier IN %@", ["list-icon-none", "list-icon-preview"]
        )).firstMatch
        XCTAssertEqual(initials.frame.midY, firstSymbol.frame.midY, accuracy: 1)
        keepScreenshot(of: app, named: "Yellow initials")
        star.tap()
        XCTAssertTrue(star.isSelected)
        XCTAssertFalse(initials.isSelected)
        keepScreenshot(of: app, named: "Yellow star")
        let save = app.buttons["save-list"]
        XCTAssertTrue(save.waitForExistence(timeout: 3))
        save.tap()

        let starred = compactListTab(named: "Starred", in: app)
        XCTAssertTrue(starred.waitForExistence(timeout: 5))
        XCTAssertTrue(starred.isSelected)
        XCTAssertTrue(libraryPage(named: "Starred", in: app).exists)
        XCTAssertTrue(app.descendants(matching: .any)["composer-text"].waitForExistence(timeout: 3))
    }

    func testListEditorCanRestoreInitialsFromSearch() throws {
        continueAfterFailure = false
        let app = launchApp()

        func assertEmptyStateVisible(_ expected: Bool, line: UInt = #line) {
            // The page stack keeps Inbox and its empty message off screen.
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let state = try? app.snapshot() else { return false }
                let messages = self.matchingSnapshots(identifiedBy: "empty-snips", in: state)
                return messages.contains { state.frame.intersects($0.frame) } == expected
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 3), .completed, line: line)
        }

        createList("Travel Plans", color: "blue", in: app)
        assertEmptyStateVisible(true)
        openListEditor(named: "Travel Plans", in: app)
        let preview = app.buttons["list-icon-preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 3))
        assertEmptyStateVisible(false)
        preview.tap()
        let star = app.buttons["list-icon-star.fill"].firstMatch
        XCTAssertTrue(star.waitForExistence(timeout: 3))
        star.tap()
        XCTAssertTrue(star.isSelected)
        app.segmentedControls["list-appearance-picker"].buttons["Color"].tap()
        XCTAssertTrue(app.buttons["list-color-blue"].isSelected)
        preview.tap()
        XCTAssertTrue(star.isSelected)
        keepScreenshot(of: app, named: "Blue icon grid")
        let search = app.textFields["list-icon-search"]
        search.tap()
        search.typeText("initials\n")
        let initials = app.buttons["list-icon-none"]
        XCTAssertTrue(initials.waitForExistence(timeout: 3))
        initials.tap()
        XCTAssertTrue(initials.isSelected)
        app.buttons["save-list"].tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 3))
        assertEmptyStateVisible(true)
        openListEditor(named: "Travel Plans", in: app)
        XCTAssertEqual(preview.label, "List initials")
        XCTAssertTrue(app.buttons["list-color-blue"].isSelected)
        assertEmptyStateVisible(false)
        keepScreenshot(of: app, named: "Blue color palette")
    }

    func testLibraryControlsYieldToListEditingAndComposerKeyboard() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        let composer = app.textViews["composer-text"]
        let selector = app.descendants(matching: .any)["list-selector"]
        try visibleTouchCenter(of: composer, in: app).tap()
        composer.typeText("Keep this draft")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        XCTAssertTrue(selector.waitForNonExistence(timeout: 3))
        _ = try visibleTouchCenter(of: composer, in: app)
        _ = try visibleTouchCenter(of: app.buttons["composer-send"], in: app)
        let itemEntry = XCTAttachment(screenshot: app.screenshot())
        itemEntry.name = "Item entry without bottom navigation"
        itemEntry.lifetime = .keepAlways
        add(itemEntry)

        dismissComposerKeyboard(in: app)
        XCTAssertTrue(selector.waitForExistence(timeout: 3))
        openListEditor(named: "Work", in: app)
        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 3))
        XCTAssertFalse(composer.exists)
        XCTAssertFalse(selector.exists)
        XCTAssertLessThanOrEqual(
            app.frame.maxY - app.buttons["save-list"].frame.maxY, 90,
            "An editor opened without a keyboard should fill the remaining screen."
        )
        let fullEditor = XCTAttachment(screenshot: app.screenshot())
        fullEditor.name = "List editor fills remaining space"
        fullEditor.lifetime = .keepAlways
        add(fullEditor)
        app.textFields["list-name"].tap()
        app.textFields["list-name"].typeText(" Unsaved")
        app.buttons["cancel-list-editing"].tap()
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        XCTAssertEqual(composer.value as? String, "Keep this draft")
        XCTAssertTrue(selector.waitForExistence(timeout: 3))
        openListEditor(named: "Work", in: app)
        XCTAssertEqual(app.textFields["list-name"].value as? String, "Work")
        app.buttons["save-list"].tap()

        openNewList(in: app)
        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 3))
        XCTAssertFalse(composer.exists)
        XCTAssertFalse(selector.exists)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let tabs = app.segmentedControls["list-appearance-picker"]
        tabs.buttons["Icon"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        let search = app.textFields["list-icon-search"]
        search.typeText("star")
        XCTAssertEqual(search.value as? String, "star")
        tabs.buttons["Color"].tap()
        app.textFields["list-name"].typeText("Focus stays")
        XCTAssertEqual(app.textFields["list-name"].value as? String, "Focus stays")
        tabs.buttons["Icon"].tap()
        search.typeText(".fill")
        XCTAssertEqual(search.value as? String, "star.fill")
        XCTAssertEqual(app.textFields["list-name"].value as? String, "Focus stays")
        let star = app.buttons["list-icon-star.fill"].firstMatch
        XCTAssertTrue(star.waitForExistence(timeout: 3))
        XCTAssertTrue(hasVisibleTouchTarget(star, within: app.scrollViews["list-icon-results"], in: app))
        XCTAssertGreaterThanOrEqual(star.frame.minY, search.frame.maxY)
        XCTAssertLessThanOrEqual(star.frame.maxY, app.buttons["save-list"].frame.minY)
        XCTAssertLessThanOrEqual(app.buttons["save-list"].frame.maxY, app.keyboards.firstMatch.frame.minY)
        let iconSearch = XCTAttachment(screenshot: app.screenshot())
        iconSearch.name = "New list icon search above keyboard"
        iconSearch.lifetime = .keepAlways
        add(iconSearch)
        let createFrameWithKeyboard = app.buttons["save-list"].frame
        let searchFrameWithKeyboard = search.frame
        search.typeText("\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        XCTAssertGreaterThan(app.buttons["save-list"].frame.minY, createFrameWithKeyboard.minY + 100)
        XCTAssertLessThanOrEqual(app.frame.maxY - app.buttons["save-list"].frame.maxY, 90)
        let expandedEditor = XCTAttachment(screenshot: app.screenshot())
        expandedEditor.name = "New list expands after keyboard dismissal"
        expandedEditor.lifetime = .keepAlways
        add(expandedEditor)
        XCTAssertEqual(search.frame.minY, searchFrameWithKeyboard.minY, accuracy: 2)
        tabs.buttons["Color"].tap()
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        tabs.buttons["Icon"].tap()
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        app.buttons["cancel-new-list"].tap()
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        XCTAssertEqual(composer.value as? String, "Keep this draft")
        XCTAssertTrue(selector.waitForExistence(timeout: 3))
    }

    func testListEditorKeepsKeyboardFocusAcrossAccessibilityTabs() throws {
        continueAfterFailure = false
        let app = launchApp(contentSizeCategory: .accessibilityExtraExtraExtraLarge)
        try requireCompactSelector(in: app)
        openNewList(in: app)
        let tabs = app.segmentedControls["list-appearance-picker"]
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        tabs.buttons["Icon"].tap()
        let search = app.textFields["list-icon-search"]
        search.typeText("circle")
        tabs.buttons["Color"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        app.textFields["list-name"].typeText("Focus stays")
        XCTAssertEqual(app.textFields["list-name"].value as? String, "Focus stays")
        tabs.buttons["Icon"].tap()
        search.typeText(".fill")
        let completedQuery = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "circle.fill"), object: search
        )
        XCTAssertEqual(XCTWaiter.wait(for: [completedQuery], timeout: 3), .completed)
        XCTAssertTrue(app.buttons["save-list"].isHittable)
        XCTAssertLessThanOrEqual(app.buttons["save-list"].frame.maxY, app.keyboards.firstMatch.frame.minY)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Accessibility tab focus transfer"
        proof.lifetime = .keepAlways
        add(proof)
        search.typeText("\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        XCTAssertLessThanOrEqual(app.frame.maxY - app.buttons["save-list"].frame.maxY, 110)
        app.buttons["cancel-new-list"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["composer-text"].waitForExistence(timeout: 3))
    }

    func testExistingListKeepsEditsAfterChoosingAnIcon() throws {
        continueAfterFailure = false
        let app = launchApp()
        createList("Work", in: app)
        let work = listControl(named: "Work", in: app)
        XCTAssertTrue(work.waitForExistence(timeout: 5))
        openListEditor(named: "Work", in: app)

        let field = app.textFields["list-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.tap()
        field.typeText(" Updated")
        let editedName = try XCTUnwrap(field.value as? String)
        app.buttons["list-color-blue"].tap()
        let tabs = app.segmentedControls["list-appearance-picker"]
        let chooseIcon = tabs.buttons["Icon"]
        chooseIcon.tap()
        let search = app.textFields["list-icon-search"]
        search.tap()
        search.typeText("star.fill\n")
        let star = app.buttons["list-icon-star.fill"].firstMatch
        XCTAssertTrue(star.waitForExistence(timeout: 5))
        star.tap()

        XCTAssertTrue(field.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["list-icon-preview"].label.contains("Star Fill"))
        XCTAssertEqual(field.value as? String, editedName)
        tabs.buttons["Color"].tap()
        XCTAssertTrue(app.buttons["list-color-blue"].isSelected)
        chooseIcon.tap()
        XCTAssertEqual(search.value as? String, "star.fill")
        XCTAssertTrue(star.isSelected)
        tabs.buttons["Color"].tap()
        app.buttons["save-list"].tap()

        let saved = listControl(named: editedName, in: app)
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        openListEditor(named: editedName, in: app)
        XCTAssertTrue(chooseIcon.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["list-icon-preview"].label.contains("Star Fill"))
        XCTAssertEqual(field.value as? String, editedName)
        XCTAssertTrue(app.buttons["list-color-blue"].isSelected)
    }

    func testListEditorShowsExpandedPaletteAndPersistsRed() throws {
        continueAfterFailure = false
        let app = launchApp()

        createList("Palette", in: app)
        openListEditor(named: "Palette", in: app)

        let colorIdentifiers = [
            "neutral", "red", "orange", "yellow", "green", "teal",
            "blue", "indigo", "violet", "pink", "clay", "slate",
        ]
        for identifier in colorIdentifiers {
            XCTAssertTrue(app.buttons["list-color-\(identifier)"].waitForExistence(timeout: 3))
        }

        let red = app.buttons["list-color-red"]
        red.tap()
        XCTAssertTrue(red.isSelected)
        app.buttons["save-list"].tap()

        openListEditor(named: "Palette", in: app)
        XCTAssertTrue(red.waitForExistence(timeout: 3))
        XCTAssertTrue(red.isSelected)

        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Expanded palette with Red selected"
        proof.lifetime = .keepAlways
        add(proof)
    }

    func testListEditorKeepsDraftAcrossAppearanceTabs() {
        continueAfterFailure = false
        let app = launchApp()
        createList("Reading", in: app)
        createSnip("A saved passage", in: app)
        openListEditor(named: "Reading", in: app)

        let field = app.textFields["list-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.tap()
        field.typeText(" Notes")
        let editedName = field.value as? String
        app.buttons["list-color-blue"].tap()

        let preview = XCTAttachment(screenshot: app.screenshot())
        preview.name = "Glass list editor"
        preview.lifetime = .keepAlways
        add(preview)

        XCTAssertFalse(app.descendants(matching: .any)["composer-text"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
        let tabs = app.segmentedControls["list-appearance-picker"]
        tabs.buttons["Icon"].tap()
        tabs.buttons["Color"].tap()

        XCTAssertTrue(field.waitForExistence(timeout: 3))
        XCTAssertEqual(field.value as? String, editedName)
        XCTAssertTrue(app.buttons["list-color-blue"].isSelected)
        app.buttons["save-list"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 3))
        XCTAssertTrue(hasVisibleTouchTarget(app.descendants(matching: .any)["composer-text"], in: app))
    }

    func testListEditorKeepsDraftAcrossRotation() {
        continueAfterFailure = false
        let app = launchApp()
        createList("Reading", in: app)
        openListEditor(named: "Reading", in: app)
        let field = app.textFields["list-name"]
        field.tap()
        field.typeText(" Notes")
        let editedName = field.value as? String
        app.buttons["list-color-blue"].tap()
        let tabs = app.segmentedControls["list-appearance-picker"]
        tabs.buttons["Icon"].tap()
        let search = app.textFields["list-icon-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.tap()
        search.typeText("star\n")

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        XCTAssertEqual(search.value as? String, "star")
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
        XCTAssertTrue(app.buttons["save-list"].isHittable)
        XCUIDevice.shared.orientation = .portrait
        tabs.buttons["Color"].tap()
        XCTAssertEqual(field.value as? String, editedName)
        XCTAssertTrue(app.buttons["list-color-blue"].isSelected)
        XCTAssertEqual(app.buttons["list-icon-preview"].label, "List initials")
        app.buttons["save-list"].tap()
        XCTAssertTrue(libraryPage(named: "Reading Notes", in: app).waitForExistence(timeout: 3))
    }

    func testListEditorIconSearchKeepsControlsReachable() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launchApp()
        createList("Reading", in: app)
        openListEditor(named: "Reading", in: app)
        app.segmentedControls["list-appearance-picker"].buttons["Icon"].tap()

        let search = app.textFields["list-icon-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        XCTAssertTrue(search.isHittable)
        XCTAssertTrue(app.frame.contains(search.frame))
        search.tap()
        search.typeText("star")
        try ensureOnscreenKeyboard(for: search, in: app)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertTrue(app.buttons["save-list"].isHittable)
        let focusedState = try app.snapshot()
        let keyboard = try XCTUnwrap(keyboardObservation(in: focusedState).visibleFrame)
        let saveFooter = try XCTUnwrap(matchingSnapshots(identifiedBy: "save-list", in: focusedState)
            .first { $0.elementType == .button })
        XCTAssertTrue(focusedState.frame.contains(saveFooter.frame))
        XCTAssertLessThanOrEqual(saveFooter.frame.maxY, keyboard.minY)
        attachUIState("Landscape icon search with Save above the keyboard", in: app)
        search.typeText("\n")
        XCTAssertTrue(app.keyboards.element.waitForNonExistence(timeout: 3))
        XCTAssertEqual(search.value as? String, "star")
        let results = app.scrollViews["list-icon-results"]
        let initialSearchY = search.frame.minY
        results.swipeUp()
        XCTAssertTrue(search.isHittable, "Icon search must stay pinned while browsing results.")
        let pinnedSearchY = search.frame.minY
        XCTAssertGreaterThanOrEqual(pinnedSearchY, results.frame.minY)
        let roundingError = max(initialSearchY.ulp, pinnedSearchY.ulp) * 8
        XCTAssertLessThanOrEqual(pinnedSearchY - initialSearchY, roundingError)
        results.swipeDown()
        let star = results.buttons["list-icon-star.fill"].firstMatch
        for _ in 0..<6 where !star.isHittable {
            results.swipeUp()
        }
        XCTAssertTrue(star.waitForExistence(timeout: 3))
        XCTAssertTrue(star.isHittable, "Filtered icons must be reachable in landscape.")
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Landscape filtered Star icon"
        proof.lifetime = .keepAlways
        add(proof)
        star.tap()
        XCTAssertTrue(app.buttons["save-list"].isHittable)
        app.buttons["save-list"].tap()
        XCTAssertTrue(app.textFields["list-name"].waitForNonExistence(timeout: 3))
        openListEditor(named: "Reading", in: app)
        XCTAssertTrue(app.buttons["list-icon-preview"].label.contains("Star"))
    }

    func testRegularSidebarNewListMeetsTouchTargetMinimum() throws {
        continueAfterFailure = false
        // Bar buttons draw shorter than 44 pt inside a 44-pt touch target with exclusive
        // edges, so tap half a point inside each edge.
        let app = launchApp()
        if app.descendants(matching: .any)["list-selector"].waitForExistence(timeout: 3) {
            throw XCTSkip("This check needs the regular-width rail.")
        }
        returnToLists(in: app)
        XCTAssertGreaterThanOrEqual(app.buttons["new-list"].frame.width, 44)

        func assertTapStartsNewList(offset: CGFloat, in app: XCUIApplication) {
            app.buttons["new-list"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .withOffset(CGVector(dx: 0, dy: offset))
                .tap()
            XCTAssertTrue(
                app.textFields["list-name"].waitForExistence(timeout: 3),
                "A tap \(offset) pt from New List's center must start a new list."
            )
        }
        assertTapStartsNewList(offset: -21.5, in: app)
        app.terminate()
        let relaunched = launchApp()
        returnToLists(in: relaunched)
        assertTapStartsNewList(offset: 21.5, in: relaunched)
    }
}
