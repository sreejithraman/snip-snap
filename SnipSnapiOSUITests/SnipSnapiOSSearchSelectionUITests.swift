import UIKit
import XCTest

extension SnipSnapiOSUITests {
    func testSearchFromClipboardFindsSnipsAcrossLists() {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("Alpha inbox", in: app)
        createList("Work", in: app)
        createSnip("Alpha work", in: app)
        returnToCollection(in: app)
        let clipboard = app.buttons["clipboard-tab"]
        let selector = app.descendants(matching: .any)["list-selector"]
        if selector.exists {
            let start = selector.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5))
            start.press(
                forDuration: 0.05,
                thenDragTo: start.withOffset(CGVector(dx: selector.frame.width, dy: 0))
            )
        } else {
            clipboard.tap()
        }
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(clipboard.isSelected)
        let search = openSearch(in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        XCTAssertEqual(search.placeholderValue, "Search")
        XCTAssertTrue(app.descendants(matching: .any)["search-prompt"].exists)
        search.typeText("Alpha")
        let results = app.buttons.matching(NSPredicate(
            format: "identifier MATCHES %@ AND enabled == true",
            "search-snip-[0-9A-Fa-f-]{36}"
        ))
        for text in ["Alpha inbox", "Alpha work"] {
            let result = results.matching(NSPredicate(format: "label BEGINSWITH %@", text)).firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: 3))
            XCTAssertTrue(result.isHittable)
        }
        XCTAssertTrue(app.staticTexts["Inbox"].exists)
        XCTAssertTrue(app.staticTexts["Work"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
        closeSearch(in: app)
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(app.descendants(matching: .any)["list-selector"].exists)
        XCTAssertTrue(app.buttons["clipboard-tab"].isSelected)
    }

    private func openWorkflowSubmenu(_ title: String, in app: XCUIApplication) {
        app.buttons["workflow-options"].tap()
        let submenu = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(submenu.waitForExistence(timeout: 3))
        submenu.tap()
    }

    private func chooseWorkflowOption(_ option: String, under title: String, in app: XCUIApplication) {
        openWorkflowSubmenu(title, in: app)
        let choice = app.buttons.matching(NSPredicate(format: "label == %@", option)).firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 3))
        choice.tap()
        let presentedOption = assertWorkflowMenuRemainsOpen(afterChoosing: option, in: app)
        dismissWorkflowOptions(in: app, waitingFor: presentedOption)
    }

    private func assertWorkflowMenuRemainsOpen(afterChoosing option: String, in app: XCUIApplication) -> XCUIElement {
        let presentedOption = app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@ OR label == %@", "Show", option
        )).firstMatch
        XCTAssertTrue(presentedOption.waitForExistence(timeout: 3), "Choosing \(option) must leave View options open.")
        return presentedOption
    }

    private func dismissWorkflowOptions(in app: XCUIApplication, waitingFor choice: XCUIElement) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.5)).tap()
        XCTAssertTrue(choice.waitForNonExistence(timeout: 3), "An outside tap must dismiss View options.")
    }

    func testWorkflowOptionsStayOpenUntilOutsideTap() throws {
        continueAfterFailure = false
        let app = launchApp(withAgentSnips: true)
        let doneShown = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Done shown")).firstMatch
        let done = app.buttons.matching(NSPredicate(format: "label == %@", "Done")).firstMatch
        let notDone = app.buttons.matching(NSPredicate(format: "label == %@", "Not Done")).firstMatch

        openWorkflowSubmenu("Show", in: app)
        for status in ["All", "Done", "Not Done", "All"] {
            app.buttons.matching(NSPredicate(format: "label == %@", status)).firstMatch.tap()
            _ = assertWorkflowMenuRemainsOpen(afterChoosing: status, in: app)
            if !notDone.exists {
                app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Show")).firstMatch.tap()
            }
            XCTAssertTrue(notDone.waitForExistence(timeout: 3))
            if status == "All" {
                XCTAssertTrue(doneShown.waitForExistence(timeout: 3))
            } else {
                XCTAssertTrue(doneShown.waitForNonExistence(timeout: 3))
            }
        }

        doneShown.tap()
        let twentyFive = app.buttons.matching(NSPredicate(format: "label == %@", "25")).firstMatch
        XCTAssertTrue(twentyFive.waitForExistence(timeout: 3))
        twentyFive.tap()
        let limitMenu = assertWorkflowMenuRemainsOpen(afterChoosing: "25", in: app)
        dismissWorkflowOptions(in: app, waitingFor: limitMenu)
        openWorkflowSubmenu("Show", in: app)
        XCTAssertTrue(doneShown.label.contains("25"), "The saved limit must update its native menu summary.")
        dismissWorkflowOptions(in: app, waitingFor: done)

        openWorkflowSubmenu("Written by", in: app)
        let human = app.buttons["Human only"]
        human.tap()
        let authorMenu = assertWorkflowMenuRemainsOpen(afterChoosing: "Human only", in: app)
        dismissWorkflowOptions(in: app, waitingFor: authorMenu)

        app.buttons["workflow-options"].tap()
        let authorSummary = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Written by")).firstMatch
        XCTAssertTrue(authorSummary.waitForExistence(timeout: 3))
        XCTAssertTrue(authorSummary.label.contains("Human only"))
        let sortSummary = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Sort")).firstMatch
        sortSummary.tap()
        let oldest = app.buttons["Oldest first"]
        XCTAssertTrue(oldest.waitForExistence(timeout: 3))
        oldest.tap()
        let sortMenu = assertWorkflowMenuRemainsOpen(afterChoosing: "Oldest first", in: app)
        dismissWorkflowOptions(in: app, waitingFor: sortMenu)

        app.buttons["workflow-options"].tap()
        XCTAssertTrue(sortSummary.waitForExistence(timeout: 3))
        XCTAssertTrue(sortSummary.label.contains("Oldest first"))
        dismissWorkflowOptions(in: app, waitingFor: sortSummary)
    }

    func testOriginFilterCombinesWithCompletionAndSearch() throws {
        continueAfterFailure = false
        let app = launchApp(withAgentSnips: true)
        let manual = collectionRow(named: "Manual release note", in: app)
        XCTAssertTrue(manual.waitForExistence(timeout: 3))
        XCTAssertTrue(collectionRow(named: "Agent release note", in: app).exists)
        openWorkflowSubmenu("Written by", in: app)
        let agentFilter = app.buttons["Agent only"]
        XCTAssertTrue(agentFilter.waitForExistence(timeout: 3))
        agentFilter.tap()
        let authorMenu = assertWorkflowMenuRemainsOpen(afterChoosing: "Agent only", in: app)
        dismissWorkflowOptions(in: app, waitingFor: authorMenu)
        XCTAssertTrue(manual.waitForNonExistence(timeout: 3))
        XCTAssertTrue(collectionRow(named: "Agent release note", in: app).exists)
        XCTAssertTrue(collectionRow(named: "Agent archived note", in: app).exists)
        let filteredProof = XCTAttachment(screenshot: app.screenshot())
        filteredProof.name = "Agent only"
        filteredProof.lifetime = .keepAlways
        add(filteredProof)

        chooseWorkflowOption("Done", under: "Show", in: app)
        XCTAssertTrue(collectionRow(named: "Agent release note", in: app).waitForNonExistence(timeout: 3))
        XCTAssertTrue(collectionRow(named: "Agent archived note", in: app).exists)
        chooseWorkflowOption("All", under: "Show", in: app)
        let search = openSearch(in: app)
        search.typeText("release")
        let results = app.descendants(matching: .any)["global-search-results"]
        let agentResult = results.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Agent release note")).firstMatch
        let manualResult = results.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Manual release note")).firstMatch
        XCTAssertTrue(agentResult.waitForExistence(timeout: 3))
        XCTAssertFalse(manualResult.exists)
        closeSearch(in: app)
        chooseWorkflowOption("Human only", under: "Written by", in: app)
        XCTAssertTrue(manual.waitForExistence(timeout: 3))
        XCTAssertFalse(collectionRow(named: "Agent release note", in: app).exists)
        XCTAssertFalse(collectionRow(named: "Agent archived note", in: app).exists)
        let humanProof = XCTAttachment(screenshot: app.screenshot())
        humanProof.name = "Human only"
        humanProof.lifetime = .keepAlways
        add(humanProof)
        chooseWorkflowOption("Done", under: "Show", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["empty-snips"].waitForExistence(timeout: 3))
        chooseWorkflowOption("All", under: "Show", in: app)
        let humanSearch = openSearch(in: app)
        humanSearch.typeText("release")
        XCTAssertTrue(manualResult.waitForExistence(timeout: 3))
        XCTAssertFalse(agentResult.exists)
        closeSearch(in: app)
        chooseWorkflowOption("All", under: "Written by", in: app)
        XCTAssertTrue(manual.waitForExistence(timeout: 3))
        XCTAssertTrue(collectionRow(named: "Agent release note", in: app).exists)
        XCTAssertTrue(collectionRow(named: "Agent archived note", in: app).exists)
        let restoredProof = XCTAttachment(screenshot: app.screenshot())
        restoredProof.name = "All origins restored"
        restoredProof.lifetime = .keepAlways
        add(restoredProof)
    }

    func testSearchDoneFilter() throws {
        continueAfterFailure = false
        let app = launchApp(withCopyShareFixtures: true)
        XCTAssertTrue(collectionRow(named: "Copy text fixture", in: app).waitForExistence(timeout: 5))

        XCTAssertTrue(app.buttons["workflow-options"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["library-actions"].exists)
        _ = openSearch(in: app)
        closeSearch(in: app)
        let search = openSearch(in: app)
        search.typeText("Copy text")
        XCTAssertEqual(search.value as? String, "Copy text")
        let results = app.descendants(matching: .any)["global-search-results"]
        XCTAssertTrue(results.waitForExistence(timeout: 3))
        let matchingResult = results.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Copy text fixture")
        ).firstMatch
        XCTAssertTrue(matchingResult.waitForExistence(timeout: 3))
        XCTAssertTrue(matchingResult.isHittable, "A matching search result should be usable.")
        XCTAssertFalse(results.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Copy mixed fixture")
        ).firstMatch.exists)
        if app.keyboards.buttons["Search"].exists {
            app.keyboards.buttons["Search"].tap()
        } else {
            search.typeText("\n")
        }
        XCTAssertTrue(app.keyboards.element.waitForNonExistence(timeout: 3))
        closeSearch(in: app)
        let workflowOptions = app.buttons["workflow-options"]
        XCTAssertTrue(workflowOptions.waitForExistence(timeout: 3))

        let contents = selectedListContents(in: app)
        let copied = collectionRow(named: "Copy text fixture", in: contents)
        XCTAssertTrue(copied.exists)
        let completion = copied.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "completion-")
        ).element
        XCTAssertEqual(completion.value as? String, "Not Done")
        let composer = app.buttons["composer-add-attachments"]
        XCTAssertTrue(composer.exists)
        // The list scrolls under the composer.
        let listFrame = contents.frame
        var visibleList = listFrame.intersection(app.frame)
        visibleList.size.height = min(visibleList.maxY, composer.frame.minY) - visibleList.minY
        if !visibleList.contains(completion.frame) {
            let start = contents.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: visibleList.midX - listFrame.minX, dy: visibleList.midY - listFrame.minY)
            )
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(
                CGVector(dx: 0, dy: -visibleList.height / 3)
            ))
        }
        try visibleTouchCenter(of: completion, clippedTo: visibleList, in: app).tap()
        let becameDone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Done"),
            object: copied
        )
        let completionResult = XCTWaiter.wait(for: [becameDone], timeout: 3)
        if completionResult != .completed { attachUIState("Inbox after tapping completion", in: app) }
        XCTAssertEqual(completionResult, .completed, "The tapped snip must become Done.")
        let completionToast = app.descendants(matching: .any)["app-toast"]
        XCTAssertTrue(completionToast.waitForExistence(timeout: 3))
        XCTAssertTrue(completionToast.waitForNonExistence(timeout: 10),
                      "Wait for the completion snackbar to finish before opening View options.")
        openWorkflowSubmenu("Show", in: app)
        let doneFilter = app.buttons.matching(NSPredicate(format: "label == %@", "Done")).element
        XCTAssertTrue(doneFilter.waitForExistence(timeout: 3))
        doneFilter.tap()
        let filterMenu = assertWorkflowMenuRemainsOpen(afterChoosing: "Done", in: app)
        dismissWorkflowOptions(in: app, waitingFor: filterMenu)
        let filteredContents = selectedListContents(in: app)
        XCTAssertTrue(collectionRow(named: "Copy text fixture", in: filteredContents).waitForExistence(timeout: 3))
        XCTAssertFalse(collectionRow(named: "Copy mixed fixture", in: filteredContents).exists)

    }

    func testGlassSelectionMenuShowsPinnedCompletionAsDisabled() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        let names = ["Sketch a simpler selection flow", "Try the stack interaction on iPhone"]
        for name in names {
            let snip = row(named: name, in: app)
            XCTAssertTrue(snip.waitForExistence(timeout: 5))
            try visibleTouchCenter(of: snip, in: app).press(forDuration: 1)
            app.buttons["Pin"].tap()
        }
        enterSelection(in: app)
        for name in names { try visibleTouchCenter(of: row(named: name, in: app), in: app).tap() }
        try visibleTouchCenter(of: app.buttons["selection-actions"], in: app).tap()
        let markDone = app.buttons["mark-selection-done"]
        XCTAssertTrue(markDone.waitForExistence(timeout: 3))
        XCTAssertFalse(markDone.isEnabled)
        XCTAssertTrue(app.buttons["merge-selection"].isEnabled)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Shared glass disabled selection action"
        proof.lifetime = .keepAlways
        add(proof)
    }

    func testGlassSelectionMenuDismissesWithoutLosingGatheredSnips() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        XCTAssertTrue(compactListTab(named: "Archive", in: app).waitForExistence(timeout: 5))
        compactListTab(named: "Inbox", in: app).press(forDuration: 0.7)
        let manager = app.descendants(matching: .any)["list-management-panel"]
        XCTAssertTrue(manager.waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Lists"].exists)
        XCTAssertFalse(app.staticTexts["Drag to reorder"].exists)
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["Edit Work"], in: app))
        let listProof = XCTAttachment(screenshot: app.screenshot())
        listProof.name = "Shared glass list manager"
        listProof.lifetime = .keepAlways
        add(listProof)
        app.buttons["list-management-close"].tap()
        XCTAssertTrue(manager.waitForNonExistence(timeout: 3))
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        try visibleTouchCenter(of: app.buttons["selection-actions"], in: app).tap()
        let menu = app.descendants(matching: .any)["selection-actions-panel"]
        XCTAssertTrue(menu.waitForExistence(timeout: 3))
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["merge-selection"], in: app))
        XCTAssertGreaterThanOrEqual(menu.frame.minX, 0)
        XCTAssertLessThanOrEqual(menu.frame.maxX, app.frame.maxX)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Shared glass selection actions"
        proof.lifetime = .keepAlways
        add(proof)

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        XCTAssertTrue(app.buttons["merge-selection"].waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.buttons["gathered-stack"].exists)
        XCTAssertTrue(app.buttons["selection-actions"].isEnabled)
        app.buttons["move-gathered"].tap()
        let moveMenu = app.descendants(matching: .any)["selection-move-panel"]
        XCTAssertTrue(moveMenu.waitForExistence(timeout: 3))
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["move-gathered-to-Work"], in: app))
        XCTAssertTrue(app.alerts["selection-move-panel"].exists, "The chooser should expose modal accessibility semantics.")
        let backgroundTrigger = app.buttons["selection-actions"].frame
        let moveProof = XCTAttachment(screenshot: app.screenshot())
        moveProof.name = "Shared glass move destinations"
        moveProof.lifetime = .keepAlways
        add(moveProof)
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: backgroundTrigger.midX, dy: backgroundTrigger.midY)).tap()
        XCTAssertTrue(moveMenu.waitForNonExistence(timeout: 3))
        XCTAssertFalse(app.buttons["merge-selection"].exists, "A background tap should dismiss without also opening the action menu.")
        XCTAssertTrue(app.buttons["gathered-stack"].exists)
        try visibleTouchCenter(of: app.buttons["selection-actions"], in: app).tap()
        XCTAssertTrue(app.buttons["mark-selection-done"].waitForExistence(timeout: 3))
        app.buttons["mark-selection-done"].tap()
        XCTAssertTrue(app.buttons["library-actions"].waitForExistence(timeout: 5))
        XCTAssertEqual(row(named: "Sketch a simpler selection flow", in: app).value as? String, "Done")
        XCTAssertEqual(row(named: "Try the stack interaction on iPhone", in: app).value as? String, "Done")
    }

    func testMergesSelectedSnips() throws {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("First merge note", in: app)
        createSnip("Second merge note", in: app)
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "First merge note", in: app), in: app).tap()
        try visibleTouchCenter(of: row(named: "Second merge note", in: app), in: app).tap()
        try visibleTouchCenter(of: app.buttons["selection-actions"], in: app).tap()
        XCTAssertTrue(app.buttons["merge-selection"].waitForExistence(timeout: 3))
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "iOS Merge Snips menu"
        proof.lifetime = .keepAlways
        add(proof)
        app.buttons["merge-selection"].tap()
        XCTAssertTrue(app.buttons["library-actions"].waitForExistence(timeout: 3))
        let merged = activeSnipRows(in: app)
        XCTAssertEqual(merged.count, 1)
        XCTAssertTrue(merged.firstMatch.label.contains("First merge note"))
        XCTAssertTrue(merged.firstMatch.label.contains("Second merge note"))
    }

    func testSelectionSurvivesFilteringItsSourceRows() throws {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("Filter this selection", in: app)
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Filter this selection", in: app), in: app).tap()
        XCTAssertTrue(app.buttons["selection-actions"].isEnabled)

        chooseWorkflowOption("Done", under: "Show", in: app)
        XCTAssertTrue(app.buttons["selection-actions"].isEnabled)
        XCTAssertEqual(app.buttons["gathered-stack"].value as? String, "1 item")
        XCTAssertTrue(app.buttons["finish-selecting"].exists)
        chooseWorkflowOption("All", under: "Show", in: app)
        XCTAssertFalse(collectionRow(named: "Filter this selection", in: app).exists)
        XCTAssertTrue(app.buttons["selection-actions"].isEnabled)
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(app.buttons["library-actions"].waitForExistence(timeout: 3))
    }

    func testLongPressSelectsItemAndShowsSeparateClose() throws {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("Select this note", in: app)
        createSnip("Leave this note", in: app)

        try visibleTouchCenter(of: row(named: "Select this note", in: app), in: app).press(forDuration: 1)
        XCTAssertTrue(app.buttons["select-snip"].waitForExistence(timeout: 3))
        let menuProof = XCTAttachment(screenshot: app.screenshot())
        menuProof.name = "Long press with Select"
        menuProof.lifetime = .keepAlways
        add(menuProof)
        app.buttons["select-snip"].tap()
        XCTAssertTrue(app.buttons["finish-selecting"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["library-actions"].exists)
        XCTAssertTrue(app.buttons["workflow-options"].exists)
        XCTAssertEqual(app.buttons["finish-selecting"].label, "Cancel")
        XCTAssertTrue(app.buttons["selection-actions"].isEnabled)
        XCTAssertLessThan(app.buttons["finish-selecting"].frame.midX, app.frame.midX)
        XCTAssertGreaterThan(app.buttons["selection-actions"].frame.minY, app.buttons["gathered-stack"].frame.maxY)
        let selectionProof = XCTAttachment(screenshot: app.screenshot())
        selectionProof.name = "Gathering with leading cancel and container actions"
        selectionProof.lifetime = .keepAlways
        add(selectionProof)

        app.buttons["selection-actions"].tap()
        app.buttons["mark-selection-done"].tap()
        XCTAssertTrue(app.buttons["library-actions"].waitForExistence(timeout: 3))
        XCTAssertEqual(row(named: "Select this note", in: app).value as? String, "Done")
        XCTAssertEqual(row(named: "Leave this note", in: app).value as? String, "Not Done")

        enterSelection(in: app)
        XCTAssertTrue(app.buttons["finish-selecting"].exists)
        XCTAssertFalse(app.buttons["selection-actions"].isEnabled)
        app.buttons["finish-selecting"].tap()
        XCTAssertTrue(app.buttons["library-actions"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["selection-actions"].exists)
    }

    func testLongPressAddsAnotherItemToExpandedSelection() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        let stack = app.buttons["gathered-stack"]
        XCTAssertTrue(stack.waitForExistence(timeout: 5))
        stack.tap()
        XCTAssertTrue(app.scrollViews["gathered-contents"].waitForExistence(timeout: 3))

        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).press(forDuration: 1)
        let select = app.buttons["select-snip"]
        XCTAssertTrue(select.waitForExistence(timeout: 3), "Select must remain available while selecting other items.")
        select.tap()
        let newest = app.buttons.matching(NSPredicate(format: "label == %@", "Deselect: Try the stack interaction on iPhone")).firstMatch
        let previous = app.buttons.matching(NSPredicate(format: "label == %@", "Deselect: Sketch a simpler selection flow")).firstMatch
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        XCTAssertEqual(app.scrollViews["gathered-contents"].value as? String, "2 items")
        XCTAssertLessThan(newest.frame.minY, previous.frame.minY)
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).exists)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).exists)
    }

    func testGatheredHeaderCopiesAndDeletesWithoutOpeningMore() throws {
        continueAfterFailure = false
        let storeName = "gather-header-\(UUID().uuidString)"
        var app = launchApp(storeName: storeName, withGatheringFixtures: true)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()

        let copyReady = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in self.hasVisibleTouchTarget(app.buttons["copy-selection"], in: app) },
            object: app.buttons["copy-selection"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [copyReady], timeout: 5), .completed)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Four icon actions in the gathered container"
        proof.lifetime = .keepAlways
        add(proof)
        try visibleTouchCenter(of: app.buttons["copy-selection"], in: app).tap()
        assertCopyStatus("Copied 2 snips", in: app)
        let delete = app.buttons["delete-selection"]
        let deleteIsVisible = hasVisibleTouchTarget(delete, in: app)
        if !deleteIsVisible { attachUIState("Gathered actions after copy confirmation", in: app) }
        XCTAssertTrue(deleteIsVisible)
        let toast = app.descendants(matching: .any)["app-toast"]
        XCTAssertTrue(toast.exists, "The copy confirmation must remain visible while gathered actions are available.")
        XCTAssertFalse(toast.frame.intersects(delete.frame), "The copy confirmation must leave gathered actions clear.")
        let copyFeedback = XCTAttachment(screenshot: app.screenshot())
        copyFeedback.name = "Copy confirmation leaves gathered actions reachable"
        copyFeedback.lifetime = .keepAlways
        add(copyFeedback)
        try visibleTouchCenter(of: delete, in: app).tap()
        XCTAssertTrue(app.buttons["gathered-stack"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(collectionRow(named: "Sketch a simpler selection flow", in: app).exists)
        XCTAssertFalse(collectionRow(named: "Try the stack interaction on iPhone", in: app).exists)

        app.terminate()
        app = launchApp(storeName: storeName)
        XCTAssertTrue(app.buttons["library-actions"].waitForExistence(timeout: 5))
        XCTAssertFalse(collectionRow(named: "Sketch a simpler selection flow", in: app).exists)
        XCTAssertFalse(collectionRow(named: "Try the stack interaction on iPhone", in: app).exists)
    }

    func testGatheredContainerExpandsInlineAndCollapses() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        let stack = app.buttons["gathered-stack"]
        let expand = app.buttons["expand-gathered"]
        XCTAssertTrue(expand.waitForExistence(timeout: 3))
        XCTAssertEqual(expand.value as? String, "2 items")
        XCTAssertGreaterThanOrEqual(expand.frame.width, 44)
        XCTAssertGreaterThanOrEqual(expand.frame.height, 44)
        let closedControlFrame = expand.frame
        XCTAssertEqual(expand.frame.midY, app.buttons["finish-selecting"].frame.midY, accuracy: 1)
        XCTAssertGreaterThan(expand.frame.minX, stack.frame.midX)
        expand.tap()

        XCTAssertFalse(app.navigationBars["Selected items"].exists, "Inspect the stack within its original container.")
        for identifier in ["move-gathered", "copy-selection", "delete-selection", "selection-actions"] {
            XCTAssertTrue(hasVisibleTouchTarget(app.buttons[identifier], in: app),
                          "Keep the existing header actions available while expanded.")
        }
        try visibleTouchCenter(of: app.buttons["copy-selection"], in: app).tap()
        assertCopyStatus("Copied 2 snips", in: app)
        XCTAssertTrue(app.scrollViews["gathered-contents"].exists,
                      "Copying must keep the expanded selection open.")
        let collapse = app.buttons["collapse-gathered"]
        XCTAssertTrue(collapse.waitForExistence(timeout: 3))
        XCTAssertEqual(collapse.frame.minX, closedControlFrame.minX, accuracy: 1)
        XCTAssertEqual(collapse.frame.size.width, closedControlFrame.size.width, accuracy: 1)
        XCTAssertEqual(collapse.frame.size.height, closedControlFrame.size.height, accuracy: 1)
        let contents = app.scrollViews["gathered-contents"]
        let cancel = app.buttons["finish-selecting"]
        XCTAssertGreaterThanOrEqual(contents.frame.minY, cancel.frame.maxY)
        XCTAssertGreaterThanOrEqual(contents.frame.minY, collapse.frame.maxY)
        XCTAssertGreaterThanOrEqual(app.buttons["move-gathered"].frame.minY, contents.frame.maxY)
        XCTAssertFalse(app.navigationBars.buttons["finish-selecting"].exists)
        XCTAssertEqual(cancel.label, "Cancel")
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Gathered container expanded in place"
        proof.lifetime = .keepAlways
        add(proof)
        collapse.tap()
        XCTAssertEqual(stack.value as? String, "2 items")
        XCTAssertEqual(expand.value as? String, "2 items")
        stack.tap()
        app.buttons["move-gathered"].tap()
        app.buttons["move-gathered-to-Work"].tap()
        XCTAssertTrue(collapse.waitForNonExistence(timeout: 5))
        listControl(named: "Work", in: app).tap()
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).exists)
    }

    func testSelectedCardKeepsAttachmentContentAndPreview() throws {
        continueAfterFailure = false
        let app = launchApp(withAttachments: true)
        let preview = app.buttons["compact-attachment-preview-sample.png"]
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        let sourceProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        sourceProof.name = "Shared content in source list"
        sourceProof.lifetime = .keepAlways
        add(sourceProof)
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Attachment fixture", in: app), in: app).tap()
        let stack = app.buttons["gathered-stack"]
        XCTAssertTrue(stack.waitForExistence(timeout: 3))
        let closedProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        closedProof.name = "Shared content in collapsed card"
        closedProof.lifetime = .keepAlways
        add(closedProof)
        stack.tap()
        let contents = app.scrollViews["gathered-contents"]
        XCTAssertTrue(hasVisibleTouchTarget(contents, in: app))
        XCTAssertTrue(contents.buttons["compact-attachment-preview-sample.png"].waitForExistence(timeout: 3))
        XCTAssertTrue(contents.buttons["compact-attachment-preview-notes.txt"].exists)
        let expandedProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        expandedProof.name = "Shared content in expanded card"
        expandedProof.lifetime = .keepAlways
        add(expandedProof)
        try visibleTouchCenter(of: contents.buttons["compact-attachment-preview-sample.png"], clippedTo: contents.frame, in: app).tap()
        let image = app.images["Image preview"]
        XCTAssertTrue(image.waitForExistence(timeout: 3))
        app.buttons["dismiss-attachment-image"].tap()
        XCTAssertTrue(image.waitForNonExistence(timeout: 3))
        try visibleTouchCenter(of: app.buttons.matching(NSPredicate(format: "label == %@", "Deselect: Attachment fixture")).firstMatch, in: app).tap()
        XCTAssertTrue(app.staticTexts["gathering-instructions"].waitForExistence(timeout: 3))
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(app.buttons["library-actions"].waitForExistence(timeout: 3))
        XCTAssertTrue(preview.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: preview, in: app).tap()
        XCTAssertTrue(image.waitForExistence(timeout: 3))
        app.buttons["dismiss-attachment-image"].tap()
    }

    func testGatheredCardsKeepLayoutAndReturnTopItemWhileCollapsed() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        enterSelection(in: app)
        let preview = app.scrollViews["gathered-preview"]
        XCTAssertTrue(preview.exists)
        XCTAssertTrue(app.staticTexts["gathering-instructions"].exists)
        let emptyFrame = preview.frame
        let emptyHeaderY = app.buttons["finish-selecting"].frame.midY
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "completion-")).firstMatch.exists)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        XCTAssertEqual(preview.frame.height, emptyFrame.height, accuracy: 1)
        XCTAssertEqual(preview.frame.minY, emptyFrame.minY, accuracy: 1)
        XCTAssertEqual(app.buttons["finish-selecting"].frame.midY, emptyHeaderY, accuracy: 1)
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        let stack = app.buttons["gathered-stack"]
        let putBackIdentifier = app.buttons.matching(
            NSPredicate(format: "label == %@", "Deselect: Try the stack interaction on iPhone")
        ).firstMatch.identifier
        XCTAssertTrue(putBackIdentifier.hasPrefix("put-back-"))
        let putBack = app.buttons[putBackIdentifier]
        XCTAssertTrue(hasVisibleTouchTarget(putBack, within: preview, in: app))
        let contentIdentifier = putBackIdentifier.replacingOccurrences(of: "put-back-", with: "selected-card-content-")
        let cardContent = app.otherElements[contentIdentifier]
        XCTAssertTrue(cardContent.exists)
        let closedTextFrame = cardContent.frame
        let closedReturnFrame = putBack.frame
        XCTAssertGreaterThanOrEqual(stack.frame.width, 44)
        XCTAssertGreaterThanOrEqual(stack.frame.height, 44)
        XCTAssertGreaterThanOrEqual(stack.frame.minX, closedReturnFrame.maxX)
        let closedProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        closedProof.name = "Stable gathered card collapsed"
        closedProof.lifetime = .keepAlways
        add(closedProof)
        stack.tap()
        let expandedText = app.scrollViews["gathered-contents"].staticTexts["Try the stack interaction on iPhone"]
        XCTAssertTrue(expandedText.exists)
        let expandedContent = app.scrollViews["gathered-contents"].otherElements[contentIdentifier]
        XCTAssertTrue(expandedContent.exists)
        XCTAssertEqual(expandedContent.frame.width, closedTextFrame.width, accuracy: 1)
        XCTAssertEqual(putBack.frame.width, closedReturnFrame.width, accuracy: 1)
        XCTAssertEqual(putBack.frame.minX, closedReturnFrame.minX, accuracy: 1)
        XCTAssertEqual(expandedContent.frame.height, closedTextFrame.height, accuracy: 1)
        XCTAssertEqual(putBack.frame.minY - expandedContent.frame.minY, closedReturnFrame.minY - closedTextFrame.minY, accuracy: 1)
        XCTAssertLessThan(putBack.frame.maxX, expandedText.frame.minX)
        let expandedProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        expandedProof.name = "Stable gathered cards expanded"
        expandedProof.lifetime = .keepAlways
        add(expandedProof)
        try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app).tap()
        XCTAssertEqual(cardContent.frame.height, closedTextFrame.height, accuracy: 1)
        XCTAssertTrue(hasVisibleTouchTarget(putBack, within: preview, in: app))
        try visibleTouchCenter(of: putBack, clippedTo: preview.frame, in: app).tap()
        XCTAssertEqual(stack.value as? String, "1 item")
        let returned = collectionRow(named: "Try the stack interaction on iPhone", in: app)
            .waitForExistence(timeout: 3)
        if !returned { attachUIState("Collapsed card after return", in: app) }
        XCTAssertTrue(returned)
        let remainingReturn = app.buttons.matching(NSPredicate(format: "label == %@", "Deselect: Sketch a simpler selection flow")).firstMatch
        XCTAssertTrue(hasVisibleTouchTarget(remainingReturn, within: preview, in: app))
        try visibleTouchCenter(of: remainingReturn, clippedTo: preview.frame, in: app).tap()
        XCTAssertTrue(app.staticTexts["gathering-instructions"].waitForExistence(timeout: 3))
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        for _ in 0..<3 {
            stack.tap()
            try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app).tap()
        }
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(app.buttons["library-actions"].waitForExistence(timeout: 3))
    }

    func testCollapsedSelectionFitsPromotedShorterCard() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        let longText = Array(repeating: "A longer selected item keeps its full multiline text.", count: 12).joined(separator: " ")
        createSnip(longText, in: app)
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        let stack = app.buttons["gathered-stack"]
        XCTAssertTrue(stack.waitForExistence(timeout: 5))
        let shortHeight = app.scrollViews["gathered-preview"].frame.height
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        XCTAssertTrue(stack.waitForExistence(timeout: 5))
        stack.tap()
        let longRow = row(named: longText, in: app)
        XCTAssertTrue(longRow.identifier.hasPrefix("snip-"))
        let returnIdentifier = "put-back-" + longRow.identifier.dropFirst("snip-".count)
        try visibleTouchCenter(of: longRow, in: app).tap()
        let returnLong = app.buttons[returnIdentifier]
        XCTAssertTrue(returnLong.waitForExistence(timeout: 5))
        try visibleTouchCenter(of: returnLong, clippedTo: app.scrollViews["gathered-contents"].frame, in: app).tap()
        try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app).tap()
        XCTAssertTrue(stack.waitForExistence(timeout: 5))
        XCTAssertEqual(app.scrollViews["gathered-preview"].frame.height, shortHeight, accuracy: 2,
                       "Promoting a mounted shorter card must resize the collapsed viewport.")
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Collapsed selection fits promoted shorter card"
        proof.lifetime = .keepAlways
        add(proof)
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(collectionRow(named: longText, in: app).exists)
    }

    func testAddingToScrolledExpandedSelectionRevealsLatestItem() throws {
        continueAfterFailure = false
        let app = launchApp(withLongList: true)
        enterSelection(in: app)
        for index in stride(from: 23, through: 18, by: -1) {
            try visibleTouchCenter(of: row(named: "Fixture \(index)", in: app), in: app).tap()
        }
        let stack = app.buttons["gathered-stack"]
        XCTAssertTrue(stack.waitForExistence(timeout: 5))
        stack.tap()
        let contents = app.scrollViews["gathered-contents"]
        let earlier = app.buttons.matching(NSPredicate(format: "label == %@", "Deselect: Fixture 23")).firstMatch
        for _ in 0..<6 where !hasVisibleTouchTarget(earlier, within: contents, in: app) { contents.swipeUp() }
        XCTAssertTrue(hasVisibleTouchTarget(earlier, within: contents, in: app))
        try visibleTouchCenter(of: row(named: "Fixture 17", in: app), in: app).tap()
        let latest = app.buttons.matching(NSPredicate(format: "label == %@", "Deselect: Fixture 17")).firstMatch
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        XCTAssertTrue(hasVisibleTouchTarget(latest, within: contents, in: app), "A new selection must land in the expanded viewport after scrolling. Card: \(latest.frame); viewport: \(contents.frame); visible in app: \(hasVisibleTouchTarget(latest, in: app)).")
        XCTAssertEqual(contents.value as? String, "7 items")
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "New item lands after scrolling selected cards"
        proof.lifetime = .keepAlways
        add(proof)
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(collectionRow(named: "Fixture 17", in: app).exists)
        XCTAssertTrue(collectionRow(named: "Fixture 23", in: app).exists)
    }

    func testExpandedGatheredContainerScrollsAndReturnsAll() throws {
        try verifyExpandedSelectionScrollsAndReturnsAll(withAttachments: false)
    }

    func testExpandedSelectedAttachmentCardsScrollAndReturnAll() throws {
        try verifyExpandedSelectionScrollsAndReturnsAll(withAttachments: true)
    }

    private func verifyExpandedSelectionScrollsAndReturnsAll(withAttachments: Bool) throws {
        continueAfterFailure = false
        let app = launchApp(withAttachments: withAttachments, withLongList: true)
        XCTAssertTrue(collectionRow(named: "Fixture 23", in: app).waitForExistence(timeout: 10))
        enterSelection(in: app)
        for index in stride(from: 23, through: 0, by: -1) {
            try visibleTouchCenter(of: row(named: index == 0 ? "Fixture oldest" : "Fixture \(index)", in: app), in: app).tap()
        }
        let stack = app.buttons["gathered-stack"]
        XCTAssertEqual(stack.value as? String, "24 items")
        stack.tap()
        let contents = app.scrollViews["gathered-contents"]
        XCTAssertTrue(hasVisibleTouchTarget(contents, in: app))
        let oldest = app.buttons.matching(NSPredicate(format: "label == %@", "Deselect: Fixture 23")).firstMatch
        for _ in 0..<32 where !hasVisibleTouchTarget(oldest, within: contents, in: app) { contents.swipeUp() }
        XCTAssertTrue(hasVisibleTouchTarget(oldest, within: contents, in: app), "Expanded selected cards remain scrollable.")
        if withAttachments {
            let cardIdentifier = oldest.identifier.replacingOccurrences(of: "put-back-", with: "selected-card-content-")
            let preview = contents.descendants(matching: .any)[cardIdentifier]
                .buttons["compact-attachment-preview-sample.png"]
            // Reaching the leading control can leave its thumbnail below the viewport.
            for _ in 0..<6 where !hasVisibleTouchTarget(preview, within: contents, in: app) { contents.swipeUp() }
            XCTAssertTrue(hasVisibleTouchTarget(preview, within: contents, in: app))
            try visibleTouchCenter(of: preview, clippedTo: contents.frame, in: app).tap()
            XCTAssertTrue(app.images["Image preview"].waitForExistence(timeout: 3))
            app.buttons["dismiss-attachment-image"].tap()
            XCTAssertTrue(app.images["Image preview"].waitForNonExistence(timeout: 3))
        }
        let expandedProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        expandedProof.name = "Last of 24 selected cards"
        expandedProof.lifetime = .keepAlways
        add(expandedProof)
        try visibleTouchCenter(of: oldest, clippedTo: contents.frame, in: app).tap()
        try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app).tap()
        XCTAssertEqual(stack.value as? String, "23 items")
        stack.tap()
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(app.buttons["library-actions"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["collapse-gathered"].exists)
        XCTAssertTrue(collectionRow(named: "Fixture 23", in: app).exists)
        let returnedOldest = collectionRow(named: "Fixture oldest", in: app)
        let source = activeSnipViewport(in: app)
        for _ in 0..<32 where !hasVisibleTouchTarget(returnedOldest, within: source, in: app) { source.swipeUp() }
        XCTAssertTrue(hasVisibleTouchTarget(returnedOldest, within: source, in: app), "Deselect and Cancel return even the offscreen items to the source list.")
        let returnedProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        returnedProof.name = "Last item restored to long source list"
        returnedProof.lifetime = .keepAlways
        add(returnedProof)
    }

    func testFilteredGatheredCopyThenMoveFinishesGathering() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        chooseWorkflowOption("Not Done", under: "Show", in: app)
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        try visibleTouchCenter(of: app.buttons["copy-selection"], in: app).tap()
        XCTAssertTrue(app.descendants(matching: .any)["app-toast"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["gathered-stack"].value as? String, "1 item")
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        XCTAssertEqual(app.buttons["gathered-stack"].value as? String, "2 items")
        app.buttons["move-gathered"].tap()
        app.buttons["move-gathered-to-Work"].tap()
        XCTAssertTrue(app.buttons["library-actions"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["finish-selecting"].exists)
        listControl(named: "Work", in: app).tap()
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).waitForExistence(timeout: 3))
        chooseWorkflowOption("All", under: "Show", in: app)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 3))
    }

    func testGatheredStackReturnsSnipsAndCancels() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        enterSelection(in: app)

        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForNonExistence(timeout: 3))
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).waitForNonExistence(timeout: 3))
        let stack = app.buttons["gathered-stack"]
        XCTAssertEqual(stack.value as? String, "2 items")
        XCTAssertTrue(app.descendants(matching: .any)["all-snips-gathered"].exists)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "All gathered into the stack"
        proof.lifetime = .keepAlways
        add(proof)
        stack.tap()
        let putBack = app.buttons.matching(NSPredicate(format: "label == %@", "Deselect: Sketch a simpler selection flow")).firstMatch
        XCTAssertTrue(putBack.waitForExistence(timeout: 3))
        XCTAssertTrue(hasVisibleTouchTarget(putBack, in: app))
        // Native automation can choose the card center instead of this leading control.
        let returnControl = putBack.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: min(44, putBack.frame.width) / 2,
            dy: min(44, putBack.frame.height) / 2
        ))
        returnControl.tap()
        let oneSelectedItem = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "1 item"),
            object: app.descendants(matching: .any)["gathered-contents"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [oneSelectedItem], timeout: 3), .completed)
        try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app).tap()
        let returned = collectionRow(named: "Sketch a simpler selection flow", in: app)
            .waitForExistence(timeout: 3)
        if !returned { attachUIState("Gathered return after collapse", in: app) }
        XCTAssertTrue(returned)
        XCTAssertFalse(collectionRow(named: "Try the stack interaction on iPhone", in: app).exists)
        XCTAssertEqual(stack.value as? String, "1 item")
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(stack.exists)
    }

    func testSelectedStackStaysPutAndMovesFromMenu() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        let stack = app.buttons["gathered-stack"]
        XCTAssertTrue(stack.waitForExistence(timeout: 3))
        let originalFrame = stack.frame
        let target = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: stack.frame.midX, dy: app.buttons["finish-selecting"].frame.minY - 144))
        stack.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.2, thenDragTo: target)
        XCTAssertTrue(stack.waitForExistence(timeout: 3), "Swiping the stack must not move selected items.")
        XCTAssertEqual(stack.value as? String, "2 items")
        XCTAssertEqual(stack.frame.minY, originalFrame.minY, accuracy: 1)
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).exists)
        let inboxContents = selectedListContents(in: app)
        let proof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        proof.name = "Selected stack stays put after swipe"
        proof.lifetime = .keepAlways
        add(proof)
        stack.tap()
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["collapse-gathered"], in: app))
        try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app).tap()
        try visibleTouchCenter(of: app.buttons["move-gathered"], in: app).tap()
        XCTAssertTrue(app.descendants(matching: .any)["selection-move-panel"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["add-list-for-move"].waitForExistence(timeout: 3))
        let menuProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        menuProof.name = "Move menu remains available"
        menuProof.lifetime = .keepAlways
        add(menuProof)
        let destination = app.buttons["move-gathered-to-Work"]
        XCTAssertTrue(destination.waitForExistence(timeout: 3))
        destination.tap()
        XCTAssertTrue(stack.waitForNonExistence(timeout: 5))
        XCTAssertTrue(compactListTab(named: "Inbox", in: app).isSelected)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: inboxContents).waitForNonExistence(timeout: 3))
        let work = listControl(named: "Work", in: app)
        if !work.isSelected { tapVisibleSelectorTab(work, in: app) }
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(work.isSelected)
        let workContents = selectedListContents(in: app)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: workContents).waitForExistence(timeout: 3))
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: workContents).exists)
    }

    func testGatheredStackMenuMovesAndPersists() throws {
        continueAfterFailure = false
        let storeName = "gather-move-\(UUID().uuidString)"
        var app = launchApp(storeName: storeName, withGatheringFixtures: true)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        app.buttons["move-gathered"].tap()
        app.buttons["move-gathered-to-Work"].tap()
        XCTAssertTrue(app.buttons["gathered-stack"].waitForNonExistence(timeout: 5))
        listControl(named: "Work", in: app).tap()
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).exists)
        assertMovedSnipsKeepSourceOrder(in: app)
        app.terminate()
        app = launchApp(storeName: storeName)
        listControl(named: "Work", in: app).tap()
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).exists)
        assertMovedSnipsKeepSourceOrder(in: app)
    }

    /// The fixture saves "Try the stack…" after "Sketch…", so it stays above it in the destination.
    private func assertMovedSnipsKeepSourceOrder(in app: XCUIApplication, line: UInt = #line) {
        let older = activeSnipRows(in: app).matching(
            NSPredicate(format: "label BEGINSWITH %@", "Sketch a simpler selection flow")
        ).firstMatch
        let newer = activeSnipRows(in: app).matching(
            NSPredicate(format: "label BEGINSWITH %@", "Try the stack interaction on iPhone")
        ).firstMatch
        XCTAssertTrue(older.waitForExistence(timeout: 3), line: line)
        XCTAssertTrue(newer.exists, line: line)
        XCTAssertLessThan(newer.frame.minY, older.frame.minY, "A move must keep the source order.", line: line)
    }

    func testGatheredStackFitsAccessibilityText() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true, contentSizeCategory: .accessibilityExtraExtraExtraLarge)
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).waitForExistence(timeout: 10))
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["gathered-stack"], in: app))
        for identifier in ["move-gathered", "copy-selection", "delete-selection", "selection-actions"] {
            XCTAssertTrue(hasVisibleTouchTarget(app.buttons[identifier], in: app))
            // Native geometry can represent 44 points as 43.99999999999994.
            XCTAssertGreaterThanOrEqual(app.buttons[identifier].frame.width, 44 - 0.01)
            XCTAssertGreaterThanOrEqual(app.buttons[identifier].frame.height, 44 - 0.01)
        }
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Gathered stack at largest accessibility text"
        proof.lifetime = .keepAlways
        add(proof)
        try visibleTouchCenter(of: app.buttons["gathered-stack"], in: app).tap()
        for identifier in ["move-gathered", "copy-selection", "delete-selection", "selection-actions", "collapse-gathered"] {
            XCTAssertTrue(hasVisibleTouchTarget(app.buttons[identifier], in: app))
            XCTAssertGreaterThanOrEqual(app.buttons[identifier].frame.minY, app.frame.minY)
            XCTAssertLessThanOrEqual(app.buttons[identifier].frame.maxY, app.frame.maxY)
        }
        let contents = app.scrollViews["gathered-contents"]
        let text = contents.staticTexts["Try the stack interaction on iPhone"]
        XCTAssertTrue(text.exists)
        XCTAssertLessThanOrEqual(text.frame.minY + 44, contents.frame.maxY, "Keep at least a readable first line in the viewport.")
        let putBack = app.buttons.matching(NSPredicate(format: "label == %@", "Deselect: Try the stack interaction on iPhone")).firstMatch
        let putBackIsVisible = hasVisibleTouchTarget(putBack, within: contents, in: app)
        if !putBackIsVisible { attachUIState("Expanded gathered card with clipped Put-back", in: app) }
        XCTAssertTrue(putBackIsVisible)
        let expandedProof = XCTAttachment(screenshot: app.screenshot())
        expandedProof.name = "Expanded glass at largest accessibility text"
        expandedProof.lifetime = .keepAlways
        add(expandedProof)
        try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app).tap()
        try visibleTouchCenter(of: app.buttons["gathered-stack"], in: app).tap()
        XCTAssertTrue(hasVisibleTouchTarget(putBack, within: contents, in: app))
        try visibleTouchCenter(of: putBack, clippedTo: contents.frame, in: app).tap()
        XCTAssertTrue(app.staticTexts["gathering-instructions"].waitForExistence(timeout: 3))
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).waitForExistence(timeout: 3))
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).waitForExistence(timeout: 3))
    }

    func testGatheredStackRegathersAfterReturningLastSnipAndRotating() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        let stack = app.buttons["gathered-stack"]
        stack.tap()
        try visibleTouchCenter(of: app.buttons.matching(NSPredicate(format: "label == %@", "Deselect: Sketch a simpler selection flow")).firstMatch, in: app).tap()
        XCTAssertTrue(app.otherElements["gathering-instructions"].exists || app.staticTexts["gathering-instructions"].exists)
        XCTAssertTrue(app.buttons["finish-selecting"].exists)
        XCTAssertTrue(stack.waitForNonExistence(timeout: 3))
        XCUIDevice.shared.orientation = .landscapeLeft
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        XCTAssertTrue(stack.waitForExistence(timeout: 3))
        XCTAssertEqual(stack.value as? String, "1 item")
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Regathered after returning the last snip and rotating"
        proof.lifetime = .keepAlways
        add(proof)
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).waitForExistence(timeout: 3))
    }

    func testGatheredStackFitsLandscape() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launchApp(withGatheringFixtures: true)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        enterSelection(in: app)
        // The short source viewport shows the newest row; scroll the older one
        // into view before selecting it, instead of tapping beneath the dock.
        row(named: "Try the stack interaction on iPhone", in: app).swipeUp()
        XCTAssertTrue(hasVisibleTouchTarget(row(named: "Sketch a simpler selection flow", in: app), within: activeSnipViewport(in: app), in: app))
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        let stack = app.buttons["gathered-stack"]
        XCTAssertTrue(hasVisibleTouchTarget(stack, in: app))
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["move-gathered"], in: app))
        stack.tap()
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["collapse-gathered"], in: app))
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["move-gathered"], in: app))
        let expandedProof = XCTAttachment(screenshot: app.screenshot())
        expandedProof.name = "Expanded glass in landscape"
        expandedProof.lifetime = .keepAlways
        add(expandedProof)
        try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app).tap()
        XCTAssertEqual(stack.value as? String, "1 item")
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Gathered stack in landscape"
        proof.lifetime = .keepAlways
        add(proof)
        app.buttons["move-gathered"].tap()
        app.buttons["move-gathered-to-Work"].tap()
        XCTAssertTrue(stack.waitForNonExistence(timeout: 5))
        listControl(named: "Work", in: app).tap()
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 3))
    }

    func testSelectionPersistsAcrossLists() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        listControl(named: "Work", in: app).tap()
        XCTAssertTrue(app.buttons["gathered-stack"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.buttons["gathered-stack"].value as? String, "1 item")
        selectList(named: "Inbox", in: app)
        XCTAssertFalse(collectionRow(named: "Sketch a simpler selection flow", in: app).exists)
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 3))
    }

    func testPageSwipePreservesExpandedMultiListSelection() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        func selectableRow(named text: String) -> XCUIElement {
            // Inactive mounted pages can remain in XCTest's hierarchy. Select
            // the enabled row on the destination, then wait for motion to settle.
            let row = app.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH 'snip-' AND NOT identifier BEGINSWITH 'snip-text-' AND label BEGINSWITH %@ AND enabled == true",
                text
            )).firstMatch
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                self.hasVisibleTouchTarget(row, within: self.activeSnipViewport(in: app), in: app)
            }, object: row)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
            return row
        }
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        tapVisibleSelectorTab(listControl(named: "Work", in: app), in: app)
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
        createSnip("Work selection", in: app)
        returnToCollection(in: app)
        tapVisibleSelectorTab(listControl(named: "Inbox", in: app), in: app)
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        _ = try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app)
        enterSelection(in: app)
        try visibleTouchCenter(of: selectableRow(named: "Sketch a simpler selection flow"), in: app).tap()
        try visibleTouchCenter(of: app.buttons["gathered-stack"], in: app).tap()
        _ = try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app)

        let toWork = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.3))
        toWork.press(forDuration: 0.05, thenDragTo: toWork.withOffset(CGVector(dx: -180, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["collapse-gathered"], in: app))
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["Deselect: Sketch a simpler selection flow"], within: app.scrollViews["gathered-contents"], in: app))
        try visibleTouchCenter(of: selectableRow(named: "Work selection"), in: app).tap()
        try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app).tap()
        XCTAssertEqual(app.buttons["gathered-stack"].value as? String, "2 items")
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["Deselect: Work selection"], within: app.scrollViews["gathered-preview"], in: app))
        try visibleTouchCenter(of: app.buttons["gathered-stack"], in: app).tap()
        _ = try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app)

        let toInbox = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.3))
        toInbox.press(forDuration: 0.05, thenDragTo: toInbox.withOffset(CGVector(dx: 180, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["collapse-gathered"], in: app))
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["Deselect: Work selection"], within: app.scrollViews["gathered-contents"], in: app))
        XCTAssertFalse(collectionRow(named: "Sketch a simpler selection flow", in: app).exists)
        try visibleTouchCenter(of: app.buttons["finish-selecting"], in: app).tap()
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 3))
        tapVisibleSelectorTab(listControl(named: "Work", in: app), in: app)
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(collectionRow(named: "Work selection", in: app).waitForExistence(timeout: 3))
    }

    func testMultiListSelectionCreatesDestinationFromMoveMenu() throws {
        continueAfterFailure = false
        let app = launchApp(withGatheringFixtures: true)
        XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).waitForExistence(timeout: 10))
        listControl(named: "Work", in: app).tap()
        createSnip("From Work", in: app)
        returnToCollection(in: app)
        selectList(named: "Inbox", in: app)
        enterSelection(in: app)
        try visibleTouchCenter(of: row(named: "Sketch a simpler selection flow", in: app), in: app).tap()
        try visibleTouchCenter(of: row(named: "Try the stack interaction on iPhone", in: app), in: app).tap()
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["Deselect: Try the stack interaction on iPhone"], within: app.scrollViews["gathered-preview"], in: app))
        listControl(named: "Work", in: app).tap()
        XCTAssertEqual(app.buttons["gathered-stack"].value as? String, "2 items")
        try visibleTouchCenter(of: row(named: "From Work", in: app), in: app).tap()
        XCTAssertEqual(app.buttons["gathered-stack"].value as? String, "3 items")
        XCTAssertTrue(hasVisibleTouchTarget(app.buttons["Deselect: From Work"], within: app.scrollViews["gathered-preview"], in: app))
        let stackProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        stackProof.name = "Multi-list selection newest on top"
        stackProof.lifetime = .keepAlways
        add(stackProof)
        try visibleTouchCenter(of: app.buttons["gathered-stack"], in: app).tap()
        let expandedProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        expandedProof.name = "Multi-list selection expanded"
        expandedProof.lifetime = .keepAlways
        add(expandedProof)
        try visibleTouchCenter(of: app.buttons["collapse-gathered"], in: app).tap()
        try visibleTouchCenter(of: app.buttons["move-gathered"], in: app).tap()
        XCTAssertTrue(app.descendants(matching: .any)["selection-move-panel"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["move-gathered-to-Work"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["add-list-for-move"].waitForExistence(timeout: 3))
        let menuProof = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        menuProof.name = "Move destinations and Add List"
        menuProof.lifetime = .keepAlways
        add(menuProof)
        app.buttons["add-list-for-move"].tap()
        XCTAssertTrue(app.textFields["move-new-list-name"].waitForExistence(timeout: 3))
        app.buttons["cancel-create-move"].tap()
        XCTAssertEqual(app.buttons["gathered-stack"].value as? String, "3 items")
        try visibleTouchCenter(of: app.buttons["move-gathered"], in: app).tap()
        XCTAssertTrue(app.descendants(matching: .any)["selection-move-panel"].waitForExistence(timeout: 3))
        app.buttons["add-list-for-move"].tap()
        let name = app.textFields["move-new-list-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 3))
        name.tap()
        name.typeText("Work")
        app.buttons["create-and-move"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["inline-operation-error"].firstMatch.waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["A list with that name already exists. Choose another name."].exists)
        XCTAssertEqual(name.value as? String, "Work")
        name.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
        name.typeText("Selected notes")
        app.buttons["create-and-move"].tap()
        XCTAssertTrue(app.buttons["gathered-stack"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["library-actions"].waitForExistence(timeout: 3))
        revealCompactList(named: "Selected notes", in: app)
        listControl(named: "Selected notes", in: app).tap()
        for text in ["From Work", "Sketch a simpler selection flow", "Try the stack interaction on iPhone"] {
            XCTAssertTrue(collectionRow(named: text, in: app).waitForExistence(timeout: 3))
        }
    }

    func testSingleItemMoveCanAddFirstCustomList() throws {
        continueAfterFailure = false
        let app = launchApp()
        createSnip("Move into a new list", in: app)
        returnToCollection(in: app)
        try visibleTouchCenter(of: row(named: "Move into a new list", in: app), in: app).press(forDuration: 1)
        app.buttons["move-snip"].tap()
        app.buttons["Add List…"].tap()
        let name = app.textFields["move-new-list-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 3))
        name.tap()
        name.typeText("First list")
        app.buttons["create-and-move"].tap()
        let firstList = listControl(named: "First list", in: app)
        XCTAssertTrue(firstList.waitForExistence(timeout: 5))
        XCTAssertTrue(libraryPage(named: "First list", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(firstList.isSelected)
        let firstListContents = selectedListContents(in: app)
        XCTAssertTrue(collectionRow(named: "Move into a new list", in: firstListContents).waitForExistence(timeout: 3))
        let inbox = listControl(named: "Inbox", in: app)
        inbox.tap()
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(inbox.isSelected)
        let inboxContents = selectedListContents(in: app)
        let absentFromInbox = collectionRow(named: "Move into a new list", in: inboxContents)
            .waitForNonExistence(timeout: 3)
        if !absentFromInbox { attachUIState("Single move after returning to Inbox", in: app) }
        XCTAssertTrue(absentFromInbox)
        firstList.tap()
        XCTAssertTrue(firstList.isSelected)
        XCTAssertTrue(collectionRow(named: "Move into a new list", in: firstListContents).waitForExistence(timeout: 3))
    }
}
