import UIKit
import XCTest

extension SnipSnapiOSUITests {
    func testQuickComposerLongPressSendsToAnotherListAndPreservesItsDraft() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        let workContents = listContents(for: compactListTab(named: "Work", in: app), in: app)
        let composer = app.descendants(matching: .any)["composer-text"]
        composer.tap()
        composer.typeText("Work draft to keep")
        XCTAssertTrue(compactListTab(named: "Inbox", in: app).waitForNonExistence(timeout: 3))
        dismissComposerKeyboard(in: app)
        XCTAssertTrue(compactListTab(named: "Inbox", in: app).waitForExistence(timeout: 3))
        let inboxTab = compactListTab(named: "Inbox", in: app)
        let inboxContents = listContents(for: inboxTab, in: app)
        inboxTab.tap()
        composer.tap()
        composer.typeText("Sent to Work from Inbox")

        try ensureOnscreenKeyboard(for: composer, in: app)
        let send = app.buttons["composer-send"]
        let keyboard = app.keyboards.firstMatch
        let layoutReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard keyboard.exists, app.frame.contains(keyboard.frame),
                  self.hasVisibleTouchTarget(send, in: app),
                  app.frame.contains(send.frame) else { return false }
            return send.frame.maxY <= keyboard.frame.minY
        }, object: nil)
        let ready = XCTWaiter.wait(for: [layoutReady], timeout: 3)
        if ready != .completed { attachUIState("Composer before Send morph", in: app) }
        XCTAssertEqual(ready, .completed)
        XCTAssertLessThanOrEqual(
            app.buttons["composer-add-attachments"].frame.maxY, keyboard.frame.minY - 7,
            "The composer keeps a gap above the keyboard."
        )
        let initialSendFrame = send.frame
        try visibleTouchCenter(of: send, in: app).press(forDuration: 1)
        let picker = app.descendants(matching: .any)["composer-send-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 3))
        XCTAssertLessThan(picker.frame.width, 240, "Short list names should use a compact menu.")
        let cancelButtons = app.buttons.matching(identifier: "composer-send-dismiss")
        let cancel = cancelButtons.firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 3))
        XCTAssertEqual(cancelButtons.count, 1)
        XCTAssertEqual(cancel.label, "Cancel Send to List")
        XCTAssertFalse(send.exists)
        XCTAssertEqual(cancel.frame.minX, initialSendFrame.minX, accuracy: 1)
        XCTAssertEqual(cancel.frame.minY, initialSendFrame.minY, accuracy: 1)
        XCTAssertEqual(cancel.frame.width, initialSendFrame.width, accuracy: 1)
        XCTAssertEqual(cancel.frame.height, initialSendFrame.height, accuracy: 1)
        let destination = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "composer-send-to-", "Work"
        )).firstMatch
        let currentDestination = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "composer-send-to-", "Inbox"
        )).firstMatch
        XCTAssertTrue(currentDestination.waitForExistence(timeout: 3))
        XCTAssertTrue(destination.waitForExistence(timeout: 3))
        // The modal container includes Cancel; measure the last visible menu row.
        XCTAssertLessThanOrEqual(destination.frame.maxY, cancel.frame.minY - 4)
        XCTAssertFalse(collectionRow(named: "Sent to Work from Inbox", in: app).exists)
        cancel.tap()
        XCTAssertTrue(picker.waitForNonExistence(timeout: 3))
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 3))
        XCTAssertTrue(destination.waitForNonExistence(timeout: 3))
        XCTAssertTrue(currentDestination.waitForNonExistence(timeout: 3))
        XCTAssertEqual(composer.value as? String, "Sent to Work from Inbox")
        XCTAssertTrue(send.waitForExistence(timeout: 3))
        let restoredHierarchy = XCTAttachment(string: app.debugDescription)
        restoredHierarchy.name = "Send hierarchy after Cancel"
        restoredHierarchy.lifetime = .keepAlways
        add(restoredHierarchy)
        XCTAssertEqual(send.frame.minX, initialSendFrame.minX, accuracy: 1)
        XCTAssertEqual(send.frame.minY, initialSendFrame.minY, accuracy: 1)
        XCTAssertEqual(send.frame.width, initialSendFrame.width, accuracy: 1)
        XCTAssertEqual(send.frame.height, initialSendFrame.height, accuracy: 1)
        let collapsedProof = XCTAttachment(screenshot: app.screenshot())
        collapsedProof.name = "Send button before morph"
        collapsedProof.lifetime = .keepAlways
        add(collapsedProof)
        try visibleTouchCenter(of: send, in: app).press(forDuration: 1)
        XCTAssertTrue(destination.waitForExistence(timeout: 3))
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Long press Send list destinations"
        proof.lifetime = .keepAlways
        add(proof)
        destination.tap()

        XCTAssertTrue(libraryPage(named: "Inbox", in: app).exists)
        let cleared = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == false"), object: send
        )
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 5), .completed)
        XCTAssertEqual(composer.label, "Add to Inbox…")
        XCTAssertTrue(inboxContents.waitForExistence(timeout: 3))
        let sentRowInInbox = collectionRow(named: "Sent to Work from Inbox", in: inboxContents)
        if sentRowInInbox.exists { attachUIState("Inbox after Send to Work", in: app) }
        XCTAssertFalse(sentRowInInbox.exists)
        dismissComposerKeyboard(in: app)
        XCTAssertTrue(compactListTab(named: "Work", in: app).waitForExistence(timeout: 3))
        compactListTab(named: "Work", in: app).tap()
        XCTAssertTrue(collectionRow(named: "Sent to Work from Inbox", in: workContents).waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "Work draft to keep")

        app.terminate()
        app.launch()
        if !compactListTab(named: "Work", in: app).isSelected {
            compactListTab(named: "Work", in: app).tap()
        }
        XCTAssertTrue(collectionRow(named: "Sent to Work from Inbox", in: workContents).waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "Work draft to keep")
        send.tap()
        XCTAssertTrue(row(named: "Work draft to keep", in: app).waitForExistence(timeout: 5))
        compactListTab(named: "Inbox", in: app).tap()
        XCTAssertEqual(composer.value as? String, "")
        XCTAssertEqual(composer.label, "Add to Inbox…")
        XCTAssertFalse(send.isEnabled)

        composer.tap()
        composer.typeText("Sent to Inbox from its own menu")
        send.press(forDuration: 1)
        XCTAssertTrue(currentDestination.waitForExistence(timeout: 3))
        XCTAssertTrue(destination.exists)
        currentDestination.tap()
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).exists)
        XCTAssertTrue(row(named: "Sent to Inbox from its own menu", in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "")
        XCTAssertEqual(composer.label, "Add to Inbox…")
        XCTAssertFalse(send.isEnabled)
    }

    func testQuickComposerDestinationsWrapLongListNames() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        let name = "Research and planning for upcoming projects and shared team decisions"
        createList(name, in: app)
        let composer = app.descendants(matching: .any)["composer-text"]
        composer.tap()
        composer.typeText("Long name destination")
        app.buttons["composer-send"].press(forDuration: 1)
        let picker = app.descendants(matching: .any)["composer-send-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 3))
        XCTAssertLessThanOrEqual(picker.frame.width, 264)
        XCTAssertGreaterThanOrEqual(picker.frame.minX, 0)
        let destination = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "composer-send-to-", name
        )).firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 3))
        XCTAssertGreaterThan(destination.frame.height, 44, "Long names should wrap into a taller row.")
        XCTAssertLessThanOrEqual(destination.frame.maxY, picker.frame.maxY)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Long list name wraps in capped destination picker"
        proof.lifetime = .keepAlways
        add(proof)
        destination.tap()
        XCTAssertTrue(row(named: "Long name destination", in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "")
        XCTAssertEqual(composer.label, "Add to \(name)…")
    }

    /// Like a system menu: hold Send and slide across the destinations without lifting.
    /// Lifting on one sends there once; sliding off the menu and lifting sends nothing.
    func testQuickComposerPressAndDragChoosesOneDestinationOrCancels() throws {
        continueAfterFailure = false
        let app = launchApp(withHapticsTrace: true)
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        let workContents = listContents(for: compactListTab(named: "Work", in: app), in: app)
        let inboxContents = listContents(for: compactListTab(named: "Inbox", in: app), in: app)
        let text = "Dragged from Work to Inbox"
        let composer = app.descendants(matching: .any)["composer-text"]
        composer.tap()
        composer.typeText(text)
        try ensureOnscreenKeyboard(for: composer, in: app)

        let send = app.buttons["composer-send"]
        let picker = app.descendants(matching: .any)["composer-send-picker"]
        func destination(_ name: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label == %@", "composer-send-to-", name
            )).firstMatch
        }
        // Holding and lifting without sliding leaves the menu open; measure its rows there.
        try visibleTouchCenter(of: send, in: app).press(forDuration: 1)
        XCTAssertTrue(picker.waitForExistence(timeout: 3))
        XCTAssertTrue(destination("Inbox").waitForExistence(timeout: 3))
        XCTAssertTrue(destination("Work").waitForExistence(timeout: 3))
        let pickerFrame = picker.frame
        let inboxFrame = destination("Inbox").frame
        XCTAssertLessThanOrEqual(inboxFrame.maxY, destination("Work").frame.minY,
                                 "Sliding up from Send crosses Work before Inbox.")
        app.buttons["composer-send-dismiss"].tap()
        XCTAssertTrue(picker.waitForNonExistence(timeout: 3))

        let origin = app.coordinate(withNormalizedOffset: .zero)
        let haptic = app.staticTexts["haptic-event"]
        // Sliding up across the rows onto the menu's heading and lifting there leaves it open.
        let hapticBeforeHeading = haptic.label
        try visibleTouchCenter(of: send, in: app).press(
            forDuration: 0.8,
            thenDragTo: origin.withOffset(CGVector(dx: inboxFrame.midX, dy: pickerFrame.minY + 12)),
            withVelocity: XCUIGestureVelocity(160),
            thenHoldForDuration: 0.4
        )
        XCTAssertTrue(haptic.label.hasPrefix("selection:"), "The slide reached the rows before the heading.")
        XCTAssertNotEqual(haptic.label, hapticBeforeHeading)
        XCTAssertFalse(picker.waitForNonExistence(timeout: 1.5), "Lifting on the heading keeps the menu open.")
        XCTAssertEqual(composer.value as? String, text)
        app.buttons["composer-send-dismiss"].tap()
        XCTAssertTrue(picker.waitForNonExistence(timeout: 3))

        let hapticBeforeCancel = haptic.label
        try visibleTouchCenter(of: send, in: app).press(
            forDuration: 0.8,
            thenDragTo: origin.withOffset(CGVector(dx: inboxFrame.midX, dy: pickerFrame.minY - 40)),
            withVelocity: XCUIGestureVelocity(160),
            thenHoldForDuration: 0.4
        )
        XCTAssertTrue(picker.waitForNonExistence(timeout: 3), "Sliding off the menu and lifting cancels it.")
        XCTAssertTrue(haptic.label.hasPrefix("selection:"), "Each highlighted row asks for a selection tick.")
        XCTAssertNotEqual(haptic.label, hapticBeforeCancel)
        XCTAssertEqual(composer.value as? String, text)
        XCTAssertTrue(send.isEnabled)

        try visibleTouchCenter(of: send, in: app).press(
            forDuration: 0.8,
            thenDragTo: origin.withOffset(CGVector(dx: inboxFrame.midX, dy: inboxFrame.midY)),
            withVelocity: XCUIGestureVelocity(160),
            thenHoldForDuration: 0.4
        )
        XCTAssertTrue(picker.waitForNonExistence(timeout: 3))
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false"), object: send)
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 5), .completed)
        XCTAssertEqual(composer.label, "Add to Work…")
        XCTAssertEqual(collectionRows(named: text, in: workContents).count, 0)
        dismissComposerKeyboard(in: app)
        compactListTab(named: "Inbox", in: app).tap()
        XCTAssertTrue(collectionRow(named: text, in: inboxContents).waitForExistence(timeout: 5))
        XCTAssertEqual(collectionRows(named: text, in: inboxContents).count, 1, "Lifting on Inbox sends exactly once.")
    }

    /// With more lists than the menu shows, resting the finger against its edge scrolls the hidden ones in.
    func testQuickComposerPressAndDragScrollsToHiddenDestinations() throws {
        continueAfterFailure = false
        let app = launchApp(withRailLists: true)
        try requireCompactSelector(in: app)
        // Ten destinations in all: more than the menu shows, whatever the row height.
        for name in ["Errands", "Recipes", "Someday"] { createList(name, in: app) }
        let text = "Dragged to a list below the fold"
        let composer = app.descendants(matching: .any)["composer-text"]
        composer.tap()
        composer.typeText(text)
        try ensureOnscreenKeyboard(for: composer, in: app)

        let send = app.buttons["composer-send"]
        let picker = app.descendants(matching: .any)["composer-send-picker"]
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "composer-send-to-"))
        try visibleTouchCenter(of: send, in: app).press(forDuration: 1)
        XCTAssertTrue(picker.waitForExistence(timeout: 3))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 3))
        let last = rows.element(boundBy: rows.count - 1)
        let name = last.label
        let pickerFrame = picker.frame
        XCTAssertGreaterThan(rows.count, 9)
        XCTAssertGreaterThan(last.frame.minY, pickerFrame.maxY, "The last list starts below the menu, out of the finger's reach.")
        app.buttons["composer-send-dismiss"].tap()
        XCTAssertTrue(picker.waitForNonExistence(timeout: 3))

        try visibleTouchCenter(of: send, in: app).press(
            forDuration: 0.8,
            thenDragTo: app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: pickerFrame.midX, dy: pickerFrame.maxY - 20)),
            withVelocity: XCUIGestureVelocity(160),
            thenHoldForDuration: 2
        )
        XCTAssertTrue(picker.waitForNonExistence(timeout: 3))
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false"), object: send)
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 5), .completed)
        dismissComposerKeyboard(in: app)
        revealCompactList(named: name, in: app)
        let tab = compactListTab(named: name, in: app)
        let contents = listContents(for: tab, in: app)
        tab.tap()
        XCTAssertTrue(collectionRow(named: text, in: contents).waitForExistence(timeout: 5))
        XCTAssertEqual(collectionRows(named: text, in: contents).count, 1, "Lifting on \(name) sends exactly once.")
    }

    /// Large iPhones switch to the sidebar layout in landscape, which swaps the composer while it is focused.
    func testFocusedComposerSurvivesRotation() throws {
        continueAfterFailure = false
        let app = launchApp()
        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        composer.typeText("Turn draft")
        var draft = "Turn draft"

        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertTrue(composer.waitForExistence(timeout: 10), "The app stopped responding after rotating")
            XCTAssertEqual(composer.value as? String, draft)
            // Typing without a tap proves the composer kept keyboard focus.
            composer.typeText("!")
            draft += "!"
            XCTAssertEqual(composer.value as? String, draft)
        }
    }

    /// Needs a host that folds an iPhone Duo; see "iPhone Duo and SimLock simulators" in docs/ios-testing.md.
    func testFocusedComposerSurvivesFoldingTheDuo() throws {
        let folds = try duoFoldDirectory()
        continueAfterFailure = false
        let app = launchApp()
        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value(forKey: "hasKeyboardFocus") as? Bool, false)
        composer.tap()
        composer.typeText("Fold draft")
        var draft = "Fold draft"

        let keyboardFocus = NSPredicate(format: "hasKeyboardFocus == true")
        for pose in [DuoPose.open, .closed, .halfOpen, .closed] {
            fold(to: pose, through: folds, in: app)
            XCTAssertTrue(composer.waitForExistence(timeout: 10), "The app stopped responding after folding to \(pose)")
            XCTAssertEqual(composer.value as? String, draft, "The draft changed after folding to \(pose)")
            // Moving between panels can make the system keyboard end editing. The composer may keep
            // keyboard focus or lose it, but no other element may take it.
            let composerFocused = composer.value(forKey: "hasKeyboardFocus") as? Bool == true
            XCTAssertTrue(
                composerFocused || app.descendants(matching: .any).matching(keyboardFocus).count == 0,
                "Keyboard focus moved off the composer after folding to \(pose)"
            )
            assertNavigationReturnsWithoutComposerFocus(composer, after: pose, in: app)
            // XCTest key events do not reach the Duo's inner panel, so type only when closed. A tap
            // at the end resumes editing if the system ended it.
            guard pose == .closed else { continue }
            composer.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
            composer.typeText("!")
            draft += "!"
            XCTAssertEqual(composer.value as? String, draft)
        }
    }

    /// Needs a host that folds an iPhone Duo; see "iPhone Duo and SimLock simulators" in docs/ios-testing.md.
    /// Types only on the closed panel and ends there with the composer focused.
    func testFoldingTheDuoKeepsPlaceAndUnsentWork() throws {
        let folds = try duoFoldDirectory()
        continueAfterFailure = false
        let app = launchApp(withCopyShareFixtures: true)
        try requireCompactSelector(in: app)

        try visibleTouchCenter(of: row(named: "Copy mixed fixture", in: app), in: app).press(forDuration: 1)
        XCTAssertTrue(app.buttons["select-snip"].waitForExistence(timeout: 3))
        app.buttons["select-snip"].tap()
        let gathered = app.buttons["gathered-stack"]
        XCTAssertTrue(gathered.waitForExistence(timeout: 3))
        XCTAssertEqual(gathered.value as? String, "1 item")
        for pose in [DuoPose.open, .closed] {
            fold(to: pose, through: folds, in: app)
            XCTAssertTrue(gathered.waitForExistence(timeout: 10), "Gathering ended after \(pose)")
            XCTAssertEqual(gathered.value as? String, "1 item", "Gathered snips changed after \(pose)")
        }
        app.buttons["finish-selecting"].tap()
        XCTAssertTrue(gathered.waitForNonExistence(timeout: 5))

        let search = openSearch(in: app)
        search.typeText("mixed")
        let result = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", "Copy mixed fixture")
        ).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 3))
        for pose in [DuoPose.open, .closed] {
            fold(to: pose, through: folds, in: app)
            XCTAssertTrue(search.waitForExistence(timeout: 10), "Search closed after \(pose)")
            XCTAssertEqual(search.value as? String, "mixed", "The search query changed after \(pose)")
            XCTAssertTrue(result.waitForExistence(timeout: 3), "Search results changed after \(pose)")
        }
        closeSearch(in: app)
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))

        openSettings(in: app)
        let settings = app.switches["haptics-toggle"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        for pose in [DuoPose.open, .closed] {
            fold(to: pose, through: folds, in: app)
            XCTAssertTrue(settings.waitForExistence(timeout: 10), "Settings closed after \(pose)")
        }
        app.buttons["Done"].tap()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))

        // A list with an unsent draft and an attachment: the copied photo snip pasted into its composer.
        try visibleTouchCenter(of: row(named: "Copy mixed fixture", in: app), in: app).press(forDuration: 1)
        app.buttons["copy-snip"].tap()
        createList("Fold", in: app)
        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        composer.tap()
        composer.press(forDuration: 1)
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 3))
        paste.tap()
        let attachment = app.buttons["composer-attachment-sample.png"]
        XCTAssertTrue(attachment.waitForExistence(timeout: 5))
        composer.typeText(" to fold")
        let draft = "Copy mixed fixture to fold"
        XCTAssertEqual(composer.value as? String, draft)
        for pose in [DuoPose.open, .closed, .halfOpen, .closed] {
            fold(to: pose, through: folds, in: app)
            XCTAssertTrue(composer.waitForExistence(timeout: 10), "No composer after \(pose)")
            XCTAssertEqual(composer.label, "Add to Fold…", "The selected list changed after \(pose)")
            XCTAssertEqual(composer.value as? String, draft, "The draft changed after \(pose)")
            XCTAssertTrue(attachment.exists, "The staged attachment was lost after \(pose)")
            assertNavigationReturnsWithoutComposerFocus(composer, after: pose, in: app)
        }
    }

    /// Needs a host that folds an iPhone Duo; see "iPhone Duo and SimLock simulators" in docs/ios-testing.md.
    /// The composer camera closes on a fold and keeps the draft. Hosted tests and a hand check on the Duo
    /// cover it; see docs/ios-testing.md.
    func testComposerPickersSurviveFoldingTheDuo() throws {
        let folds = try duoFoldDirectory()
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        let addAttachments = app.buttons["composer-add-attachments"]
        XCTAssertTrue(addAttachments.waitForExistence(timeout: 5))

        addAttachments.tap()
        app.buttons["Choose Files"].firstMatch.tap()
        let cancelFiles = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancelFiles.waitForExistence(timeout: 10), "The Files picker did not open")
        for pose in [DuoPose.open, .halfOpen, .closed] {
            fold(to: pose, through: folds, in: app)
            XCTAssertTrue(cancelFiles.waitForExistence(timeout: 10), "The Files picker closed after \(pose)")
        }
        cancelFiles.tap()
        XCTAssertTrue(cancelFiles.waitForNonExistence(timeout: 5))

        addAttachments.tap()
        app.buttons["Choose Photos"].firstMatch.tap()
        // After folds, the Photos sheet can show Loading… for longer than the default 5 seconds.
        assertPhotosPickerReady(in: app, presentedWithin: 20)
        for pose in [DuoPose.open, .halfOpen, .closed] {
            fold(to: pose, through: folds, in: app)
            assertPhotosPickerReady(in: app, presentedWithin: 20)
        }
        let firstPhoto = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        guard firstPhoto.waitForExistence(timeout: 5) else {
            // Declared skip of the result step only: the picker checks above still count.
            attachUIState("Photo result step skipped: seed one image in the Photos library to run it", in: app)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.09, dy: 0.12)).tap()
            XCTAssertTrue(app.buttons["Photos"].waitForNonExistence(timeout: 5))
            return
        }
        // The system Photos picker exposes grid images but does not report them as hittable.
        firstPhoto.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["Done"].tap()
        let attachment = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "composer-attachment-Photo."
        )).firstMatch
        XCTAssertTrue(attachment.waitForExistence(timeout: 8), "The picked photo did not reach the composer")
    }

    /// Needs a host that folds an iPhone Duo; see "iPhone Duo and SimLock simulators" in docs/ios-testing.md.
    /// An image attachment opens the full-screen viewer, which shares its presenter with Quick Look.
    func testComposerAttachmentPreviewSurvivesFoldingTheDuo() throws {
        let folds = try duoFoldDirectory()
        continueAfterFailure = false
        let app = launchApp(withCopyShareFixtures: true)
        try requireCompactSelector(in: app)

        // The copied photo snip pasted into the composer, as in testFoldingTheDuoKeepsPlaceAndUnsentWork.
        try visibleTouchCenter(of: row(named: "Copy mixed fixture", in: app), in: app).press(forDuration: 1)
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

        try visibleTouchCenter(of: attachment, in: app).tap()
        let preview = app.images["Image preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5), "The attachment preview did not open")
        let keyboardFocus = NSPredicate(format: "hasKeyboardFocus == true")
        for pose in [DuoPose.open, .halfOpen, .closed] {
            fold(to: pose, through: folds, in: app)
            XCTAssertTrue(preview.waitForExistence(timeout: 10), "The attachment preview closed after \(pose)")
            // Keyboard focus reads on both panels; the keyboard query covers the panel XCTest drives.
            XCTAssertEqual(
                app.descendants(matching: .any).matching(keyboardFocus).count, 0,
                "An element took keyboard focus under the preview after \(pose)"
            )
            XCTAssertEqual(app.keyboards.count, 0, "The keyboard showed over the preview after \(pose)")
        }
        app.buttons["dismiss-attachment-image"].tap()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 3))
        let pasteButton = app.buttons["paste-to-clipboard"]
        let resumed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            composer.value(forKey: "hasKeyboardFocus") as? Bool == true || (pasteButton.exists && pasteButton.isHittable)
        }, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [resumed], timeout: 5), .completed,
            "After the preview closed, the composer neither took focus back nor returned Paste"
        )
        XCTAssertTrue(attachment.waitForExistence(timeout: 5), "The staged attachment was lost")
    }

    func testSendFreesTheComposerAtOnceAndEachSendSaves() throws {
        continueAfterFailure = false
        let app = launchApp()
        let composer = app.descendants(matching: .any)["composer-text"]
        let send = app.buttons["composer-send"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))

        try visibleTouchCenter(of: composer, in: app).tap()
        composer.typeText("Sent first")
        send.tap()
        // The composer takes the next snip while the first one saves.
        try visibleTouchCenter(of: composer, in: app).tap()
        composer.typeText("Sent second")
        XCTAssertEqual(composer.value as? String, "Sent second")
        send.tap()

        XCTAssertTrue(row(named: "Sent first", in: app).exists)
        XCTAssertTrue(row(named: "Sent second", in: app).exists)
        let pendingRows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pending-snip-'"))
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 0"), object: pendingRows)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed, "Saved snips replace their pending rows")
        XCTAssertFalse(send.isEnabled)
    }

    func testQuickComposerSendsWithoutOpeningTheEditor() throws {
        continueAfterFailure = false
        let app = launchApp()
        let composer = app.descendants(matching: .any)["composer-text"]
        let addAttachments = app.buttons["composer-add-attachments"]
        let send = app.buttons["composer-send"]
        let compactInbox = compactListTab(named: "Inbox", in: app)
        let usesCompactSelector = compactInbox.exists
        let newList = usesCompactSelector ? compactInbox : app.buttons["new-list"]

        XCTAssertTrue(
            composer.waitForExistence(timeout: 5),
            "The quick composer must exist on both iPhone and iPad."
        )
        // The rail's New List has its own touch-target test.
        for control in usesCompactSelector ? [addAttachments, send, newList] : [addAttachments, send] {
            XCTAssertGreaterThanOrEqual(control.frame.width, 44)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
        }
        XCTAssertEqual(addAttachments.frame.midY, composer.frame.midY, accuracy: 1)
        XCTAssertEqual(send.frame.midY, composer.frame.midY, accuracy: 1)
        XCTAssertTrue(newList.exists)
        XCTAssertFalse(send.isEnabled)

        composer.tap()
        let opening = "Sent"
        let continuation = " from a quick composer entry that is long enough to wrap "
            + "onto another line even on a wide iPhone display"
        composer.typeText(opening)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        let composerAboveKeyboard = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let keyboard = app.keyboards.firstMatch
            guard keyboard.exists, keyboard.frame.intersects(app.frame) else { return false }
            return [composer, addAttachments, send].allSatisfy {
                !$0.frame.isEmpty && $0.frame.maxY <= keyboard.frame.minY
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [composerAboveKeyboard], timeout: 3), .completed)
        if usesCompactSelector {
            XCTAssertFalse(newList.exists)
        } else {
            XCTAssertTrue(newList.exists)
        }
        XCTAssertTrue(send.isEnabled)
        XCTAssertEqual(addAttachments.frame.midY, composer.frame.midY, accuracy: 1)
        XCTAssertEqual(send.frame.midY, composer.frame.midY, accuracy: 1)
        let filledComposerScreenshot = XCTAttachment(screenshot: app.screenshot())
        filledComposerScreenshot.name = "Filled Quick Composer"
        filledComposerScreenshot.lifetime = .keepAlways
        add(filledComposerScreenshot)
        composer.typeText(continuation)
        XCTAssertGreaterThan(composer.frame.height, addAttachments.frame.height)
        XCTAssertEqual(addAttachments.frame.maxY, send.frame.maxY, accuracy: 1)
        send.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()

        let rows = activeSnipRows(in: app)
        let saved = rows.firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(saved.label, opening + continuation)
        XCTAssertFalse(app.descendants(matching: .any)["edit-snip-text"].exists)
        let savedID = saved.identifier

        app.terminate()
        app.launch()
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertFalse(send.isEnabled)
        let persisted = rows.matching(identifier: savedID).firstMatch
        XCTAssertTrue(persisted.waitForExistence(timeout: 5))
        XCTAssertEqual(persisted.label, opening + continuation)
    }

    private func assertPhotosPickerReady(in app: XCUIApplication, presentedWithin timeout: TimeInterval = 5) {
        let photos = app.buttons["Photos"]
        let loading = app.navigationBars["PUPickerUnavailableView"]
        let presented = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            photos.exists || loading.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [presented], timeout: timeout), .completed)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            photos.exists || !loading.exists
        }, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [loaded], timeout: 15), .completed,
            "The system Photos picker did not finish loading. A slim SimLock lease turns Photos off; lease with --except photos,search."
        )
        XCTAssertTrue(photos.waitForExistence(timeout: 5))
    }

    /// The inline editor presents its own pickers; the composer's root presenter must not cover them.
    func testInlineEditorFilesPickerOpensAndCancels() throws {
        continueAfterFailure = false
        let app = launchApp(withAttachments: true)
        try openAttachmentFixture(in: app)
        app.buttons["edit-snip-add-attachments"].tap()
        app.buttons["Choose Files"].firstMatch.tap()
        let browser = app.otherElements["Browse View (Picker)"]
        let cancel = try XCTUnwrap(filesPickerCancel(inside: browser, in: app), "The inline editor's Files picker did not open. A slim SimLock lease turns off the Search it needs; lease with --except photos,search.")
        cancel.tap()
        XCTAssertTrue(browser.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["edit-snip-text"].exists)
    }

    /// The Files picker's own Cancel: in its navigation bar on a sheet, and in a side toolbar on the closed
    /// iPhone Duo panel. The picker can lay out twice as it opens, so a "Cancel" from the first layout can
    /// linger; take one that's hittable inside the picker's browser and has held its frame between polls.
    private func filesPickerCancel(inside browser: XCUIElement, in app: XCUIApplication) -> XCUIElement? {
        let cancels = app.buttons.matching(NSPredicate(format: "label == %@", "Cancel"))
        var lastFrame: CGRect?
        var cancel: XCUIElement?
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard browser.exists else { return false }
            let bounds = browser.frame
            guard let candidate = cancels.allElementsBoundByIndex.first(where: {
                $0.isHittable && bounds.contains($0.frame)
            }) else {
                lastFrame = nil
                return false
            }
            defer { lastFrame = candidate.frame }
            guard candidate.frame == lastFrame else { return false }
            cancel = candidate
            return true
        }, object: nil)
        guard XCTWaiter.wait(for: [settled], timeout: 10) == .completed else {
            attachUIState("Files picker Cancel unavailable", in: app)
            return nil
        }
        return cancel
    }

    func testPhotoPickerStagesAChosenImage() throws {
        continueAfterFailure = false
        let app = launchApp()
        app.buttons["composer-add-attachments"].tap()
        XCTAssertTrue(app.buttons["Choose Files"].firstMatch.waitForExistence(timeout: 3))
        app.buttons["Choose Photos"].firstMatch.tap()
        assertPhotosPickerReady(in: app)
        let firstPhoto = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        guard firstPhoto.waitForExistence(timeout: 5) else {
            attachUIState("Photo picker fixture precondition", in: app)
            throw XCTSkip("Seed one image in the test Simulator's Photos library to run.")
        }
        // The system Photos picker exposes grid images but does not report them as hittable.
        firstPhoto.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["Done"].tap()
        let attachment = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "composer-attachment-Photo."
        )).firstMatch
        XCTAssertTrue(attachment.waitForExistence(timeout: 8))
        try visibleTouchCenter(of: attachment, in: app).tap()
        let image = app.images["Image preview"]
        XCTAssertTrue(image.waitForExistence(timeout: 5))
        app.buttons["dismiss-attachment-image"].tap()
        XCTAssertTrue(image.waitForNonExistence(timeout: 3))
    }

    func testEditorKeepsStagedPhotoWhenPhotoPickerIsCancelled() throws {
        continueAfterFailure = false
        let storeName = "staged-photo-\(UUID().uuidString)"
        var app = launchApp(storeName: storeName, withAttachments: true)
        let search = openSearch(in: app)
        search.typeText("Attachment fixture")
        let searchResult = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "search-snip-"
        )).firstMatch
        XCTAssertTrue(searchResult.waitForExistence(timeout: 5))
        chooseEdit(from: searchResult.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), in: app)
        XCTAssertTrue(app.descendants(matching: .any)["edit-snip-text"].waitForExistence(timeout: 5))
        app.buttons["edit-snip-add-attachments"].tap()
        app.buttons["Choose Photos"].firstMatch.tap()
        assertPhotosPickerReady(in: app)
        let firstPhoto = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        guard firstPhoto.waitForExistence(timeout: 5) else {
            attachUIState("Photo picker fixture precondition", in: app)
            throw XCTSkip("Seed one image in the test Simulator's Photos library to run.")
        }
        firstPhoto.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["Done"].tap()
        let staged = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "attachment-row-Photo."
        )).firstMatch
        XCTAssertTrue(staged.waitForExistence(timeout: 8))

        let replace = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "replace-attachment-Photo."
        )).firstMatch
        XCTAssertTrue(replace.waitForExistence(timeout: 5))
        replace.tap()
        app.buttons["Choose Photos"].firstMatch.tap()
        assertPhotosPickerReady(in: app)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.09, dy: 0.12)).tap()
        XCTAssertTrue(staged.waitForExistence(timeout: 5))
        try visibleTouchCenter(of: app.buttons["edit-snip-save"], in: app).tap()
        XCTAssertTrue(app.buttons["edit-snip-save"].waitForNonExistence(timeout: 8))

        app.terminate()
        app = launchApp(storeName: storeName, withAttachments: true)
        try openAttachmentFixture(in: app)
        XCTAssertTrue(staged.waitForExistence(timeout: 5))
    }

    func testCompactListDragDismissesKeyboard() throws {
        continueAfterFailure = false
        let app = launchApp()
        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))

        createSnip("Compact keyboard fixture", in: app)
        composer.tap()
        composer.typeText("Unsent draft")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.swipeDown()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        XCTAssertEqual(composer.value as? String, "Unsent draft")

        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        composer.typeText(" resumed")
        XCTAssertEqual(composer.value as? String, "Unsent draft resumed")
    }

    func testEmptyCompactListDragDismissesKeyboard() throws {
        continueAfterFailure = false
        let app = launchApp()
        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5))

        composer.tap()
        composer.typeText("Unsent empty-list draft")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.swipeDown()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
    }
}
