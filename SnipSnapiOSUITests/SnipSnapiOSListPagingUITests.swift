import UIKit
import XCTest

extension SnipSnapiOSUITests {
    func testListSwipeSwitchesListsFromAVisibleRow() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        createSnip("Work page note", in: app)
        let workRow = row(named: "Work page note", in: app)
        XCTAssertEqual(workRow.value as? String, "Not Done")

        let start = workRow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(
            forDuration: 0.05,
            thenDragTo: start.withOffset(CGVector(dx: 60, dy: 0)),
            withVelocity: .slow,
            thenHoldForDuration: 0
        )
        XCTAssertTrue(libraryPage(named: "Work", in: app).exists)
        XCTAssertTrue(workRow.exists)

        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 180, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        createSnip("Inbox page note", in: app)
        let inboxRow = row(named: "Inbox page note", in: app)
        let back = inboxRow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        back.press(forDuration: 0.05, thenDragTo: back.withOffset(CGVector(dx: -180, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
        XCTAssertEqual(row(named: "Work page note", in: app).value as? String, "Not Done")
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "List swipe from row content"
        proof.lifetime = .keepAlways
        add(proof)
    }

    func testListSwipesReturnThroughEightVisitedLists() throws {
        continueAfterFailure = false
        let app = launchApp(withListHistoryFixtures: true)
        try requireCompactSelector(in: app)
        let fixtureReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier BEGINSWITH 'list-tab-'")
            ).count == 9 && libraryPage(named: "Inbox", in: app).isEnabled
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [fixtureReady], timeout: 8), .completed)

        func swipe(to title: String, distance: Double) {
            let start = app.coordinate(withNormalizedOffset: CGVector(
                dx: distance < 0 ? 0.8 : 0.2, dy: 0.36
            ))
            start.press(
                forDuration: 0.1,
                thenDragTo: start.withOffset(CGVector(dx: distance, dy: 0)),
                withVelocity: XCUIGestureVelocity(rawValue: 180),
                thenHoldForDuration: 0
            )
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                libraryPage(named: title, in: app).exists && libraryPage(named: title, in: app).isEnabled
            }, object: app)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 4), .completed)
            if title == "Inbox" {
                XCTAssertTrue(collectionRow(named: "Sketch a simpler selection flow", in: app).exists)
                XCTAssertTrue(collectionRow(named: "Try the stack interaction on iPhone", in: app).exists)
            } else if title == "Work" {
                XCTAssertTrue(collectionRow(named: "Work history note", in: app).exists)
            }
        }

        for title in ["Work", "Ideas", "Reading", "Project reference library", "Weekend plans", "Archive", "Scale 07", "Scale 08"] {
            swipe(to: title, distance: -220)
        }
        for title in ["Scale 07", "Archive", "Weekend plans", "Project reference library", "Reading", "Ideas", "Work", "Inbox"] {
            swipe(to: title, distance: 220)
        }
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Main-content swipes return through eight visited lists"
        proof.lifetime = .keepAlways
        add(proof)
    }

    func testPageLayoutStaysStableDuringSlowSwipes() throws {
        let app = launchApp(withGatheringFixtures: true, withPageLayoutProbe: true)
        try requireCompactSelector(in: app)
        createSnip("Keep the text wrapping steady while I slide between lists and return to the same page.", in: app)
        try assertStablePageLayout(in: app, source: "Inbox", neighbor: "Work", direction: -1)
    }

    func testLongListTitleStaysStableDuringSlowSwipes() throws {
        let app = launchApp(withPageLayoutProbe: true)
        try requireCompactSelector(in: app)
        createList("Snip Snap", in: app)
        createSnip("Keep the text wrapping steady while I slide between lists and return to the same page.", in: app)
        createList("Later", in: app)
        let maximumFixtureSnips = 12
        for addedSnips in 0...maximumFixtureSnips {
            // Measure saved pages after relaunch; content height can change after fixture entry.
            app.terminate()
            app.launch()
            waitForAppStartup(in: app)
            revealCompactList(named: "Snip Snap", in: app, scrollLimit: 6)
            tapVisibleSelectorTab(compactListTab(named: "Snip Snap", in: app), in: app)
            XCTAssertTrue(libraryPage(named: "Snip Snap", in: app).waitForExistence(timeout: 3))
            let probe = app.otherElements["page-layout-Snip Snap"]
            XCTAssertTrue(probe.waitForExistence(timeout: 5))
            let sample = try XCTUnwrap(pageLayoutSamples(from: probe).last)
            let contentHeight = try XCTUnwrap(sample["contentHeight"])
            let viewportHeight = try XCTUnwrap(sample["viewportHeight"])
            if contentHeight > viewportHeight || addedSnips == maximumFixtureSnips { break }
            createSnip("Fixture \(addedSnips + 1): Keep the text wrapping steady while I slide between lists and return to the same page.", in: app)
        }
        try assertStablePageLayout(in: app, source: "Snip Snap", neighbor: "Later", direction: -1, expectsScrollable: true)
    }

    private func pageLayoutSamples(from probe: XCUIElement) throws -> [[String: Double]] {
        let value = try XCTUnwrap(probe.value as? String)
        return try JSONDecoder().decode([[String: Double]].self, from: Data(value.utf8))
    }

    private func assertStablePageLayout(
        in app: XCUIApplication, source: String, neighbor: String, direction: CGFloat,
        expectsScrollable: Bool = false
    ) throws {
        let probe = app.otherElements["page-layout-\(source)"]
        XCTAssertTrue(probe.waitForExistence(timeout: 5))
        let baselineSamples = try pageLayoutSamples(from: probe)
        let baseline = try XCTUnwrap(baselineSamples.last)
        if expectsScrollable {
            XCTAssertGreaterThan(try XCTUnwrap(baseline["contentHeight"]), try XCTUnwrap(baseline["viewportHeight"]))
        }
        let actions = app.buttons["library-actions"]
        let options = app.buttons["workflow-options"]
        waitForHittable(actions)
        waitForHittable(options)
        let controlHome = actions.frame
        let optionsHome = options.frame
        func assertControlHome() {
            waitForHittable(actions)
            waitForHittable(options)
            XCTAssertEqual(actions.frame.midX, controlHome.midX, accuracy: 1)
            XCTAssertEqual(actions.frame.midY, controlHome.midY, accuracy: 1)
            XCTAssertEqual(options.frame.midX, optionsHome.midX, accuracy: 1)
            XCTAssertEqual(options.frame.midY, optionsHome.midY, accuracy: 1)
            if baseline["hasVerticalBar"] == 1 {
                XCTAssertEqual(options.frame.midX, actions.frame.midX, accuracy: 1)
                XCTAssertLessThan(options.frame.maxY, actions.frame.minY)
            }
        }
        let startX = direction < 0 ? 0.65 : 0.15
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: startX, dy: 0.45))
        // A short, held pull cancels; a longer one commits. Both use the real pan observer.
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: direction * 55, dy: 0)),
                    withVelocity: 80, thenHoldForDuration: 0.5)
        XCTAssertTrue(libraryPage(named: source, in: app).exists)
        assertControlHome()
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: direction * 240, dy: 0)),
                    withVelocity: 80, thenHoldForDuration: 0.5)
        XCTAssertTrue(libraryPage(named: neighbor, in: app).waitForExistence(timeout: 3))
        assertControlHome()
        let back = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8 - startX, dy: 0.45))
        back.press(forDuration: 0.05, thenDragTo: back.withOffset(CGVector(dx: -direction * 240, dy: 0)),
                   withVelocity: 80, thenHoldForDuration: 0.5)
        XCTAssertTrue(libraryPage(named: source, in: app).waitForExistence(timeout: 3))
        assertControlHome()
        let measured = Array(try pageLayoutSamples(from: probe).dropFirst(max(0, baselineSamples.count - 1)))
        let attachment = XCTAttachment(data: try JSONEncoder().encode(measured), uniformTypeIdentifier: "public.json")
        attachment.name = "Native page layout during canceled and completed slow swipes"
        attachment.lifetime = .keepAlways
        add(attachment)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Page after slow swipe round trip"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        // Samples while any of the source page shows; the bar's are in every sample.
        let pageSamples = measured.filter { $0["pageX"] != nil }
        XCTAssertGreaterThan(pageSamples.count, 10, "The check must sample the live drag, not only settlement.")
        let positions = pageSamples.compactMap { $0["pageX"] }
        XCTAssertGreaterThan((positions.max() ?? 0) - (positions.min() ?? 0), 150)
        XCTAssertGreaterThan(try XCTUnwrap(baseline["toolbarItemCount"]), 0, "The shared bar must show the page's controls before paging.")
        for name in ["navigationBarHeight", "toolbarItemCount"] {
            let values = try measured.map { try XCTUnwrap($0[name]) }
            XCTAssertEqual(Set(values), [try XCTUnwrap(baseline[name])], "\(name) changed while sliding")
        }
        for name in [
            "collectionWidth", "snipWidth", "snipHeight", "trailingSafeArea", "cellSafeWidth", "contentOffsetY"
        ] {
            let values = try pageSamples.map { try XCTUnwrap($0[name]) }
            let expected = try XCTUnwrap(baseline[name])
            XCTAssertEqual(values.min() ?? 0, expected, accuracy: 1, "\(name) changed while sliding")
            XCTAssertEqual(values.max() ?? 0, expected, accuracy: 1, "\(name) changed while sliding")
        }
        try assertBarControlsStayStill(in: measured, from: baseline)
        XCTAssertEqual(app.buttons.matching(identifier: "library-actions").count, 1,
                       "Only the settled page's library actions should be accessible.")
        let titleHeight = try XCTUnwrap(baseline["visibleTitleHeight"])
        let moving = pageSamples.filter { abs($0["pageX"] ?? 0) > 8 }
        let movingTitles = moving.compactMap { $0["visibleTitleHeight"] }
        XCTAssertGreaterThan(movingTitles.count, 5, "Sample the page title while it is visible during motion.")
        XCTAssertEqual(movingTitles.count, moving.count, "The title must draw in every frame the page shows.")
        XCTAssertEqual(movingTitles.min() ?? 0, titleHeight, accuracy: 1)
        XCTAssertEqual(movingTitles.max() ?? 0, titleHeight, accuracy: 1)
    }

    /// The bar stays still while pages slide under it: every sampled frame shows each control in
    /// its place. Between pages with the same controls, the same view draws each one; a new view
    /// means UIKit rebuilt the control, which blinks. Where the controls differ, the bar reshapes
    /// once, in place, to the new page's.
    private func assertBarControlsStayStill(
        in measured: [[String: Double]], from baseline: [String: Double], reshapesOnce: Bool = false
    ) throws {
        for control in ["options", "actions"] {
            XCTAssertEqual(baseline["\(control)Shown"], 1, "The \(control) control must show before paging.")
            for (key, tolerance) in [("X", 0.5), ("Y", 0.5), ("Shown", 0.0)] {
                let name = control + key
                let expected = try XCTUnwrap(baseline[name])
                let values = measured.map { $0[name] ?? .nan }
                XCTAssertTrue(values.allSatisfy { abs($0 - expected) <= tolerance },
                              "\(name) changed while sliding: \(Set(values).sorted()) against \(expected)")
            }
            let name = control + "View"
            let views = measured.map { $0[name] ?? .nan }
            let changes = zip(views, views.dropFirst()).filter { $0 != $1 }.count
            XCTAssertEqual(views.first, baseline[name], "\(name) changed before sliding")
            XCTAssertLessThanOrEqual(changes, reshapesOnce ? 1 : 0, "\(name) changed while sliding: \(views)")
        }
    }

    /// Clipboard and the lists share one bar. Its controls hold still while Inbox slides out, then
    /// Clipboard's controls take their places, and the reverse on the way back. Each page's menu
    /// acts on that page.
    func testBarControlsStayInPlaceBetweenClipboardAndList() throws {
        let app = launchApp(withGatheringFixtures: true, withPageLayoutProbe: true)
        try requireCompactSelector(in: app)
        createSnip("Keep the controls still while Inbox slides out.", in: app)
        let actions = app.buttons["library-actions"]
        let options = app.buttons["workflow-options"]
        waitForHittable(actions)
        waitForHittable(options)
        let homes = [(actions, actions.frame), (options, options.frame)]
        let probe = app.otherElements["page-layout-Inbox"]
        XCTAssertTrue(probe.waitForExistence(timeout: 5))

        func swipe(from x: CGFloat, by distance: CGFloat, to page: String) throws {
            let before = try pageLayoutSamples(from: probe)
            let baseline = try XCTUnwrap(before.last)
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.45))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: distance, dy: 0)),
                        withVelocity: 80, thenHoldForDuration: 0.5)
            XCTAssertTrue(libraryPage(named: page, in: app).waitForExistence(timeout: 3))
            waitForHittable(actions)
            waitForHittable(options)
            let measured = Array(try pageLayoutSamples(from: probe).dropFirst(max(0, before.count - 1)))
            let positions = measured.compactMap { $0["pageX"] }
            XCTAssertGreaterThan((positions.max() ?? 0) - (positions.min() ?? 0), 150, "Sample Inbox while it slides.")
            try assertBarControlsStayStill(in: measured, from: baseline, reshapesOnce: true)
            for (control, home) in homes {
                XCTAssertEqual(control.frame.midX, home.midX, accuracy: 1)
                XCTAssertEqual(control.frame.midY, home.midY, accuracy: 1)
            }
        }
        func assertActions(clearsClipboard: Bool) {
            actions.tap()
            XCTAssertEqual(app.buttons["Clear unpinned history"].waitForExistence(timeout: 3), clearsClipboard)
            XCTAssertEqual(app.buttons["select-snips"].exists, !clearsClipboard)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.6)).tap()
            XCTAssertTrue(app.buttons["Settings"].waitForNonExistence(timeout: 3))
        }

        try swipe(from: 0.15, by: 240, to: "Clipboard")
        keepScreenshot(of: app, named: "Clipboard controls in the list's places")
        assertActions(clearsClipboard: true)
        try swipe(from: 0.85, by: -240, to: "Inbox")
        assertActions(clearsClipboard: false)
    }

    /// The Clipboard's clear prompt belongs to its menu: cancelling it keeps the history, paging
    /// away and back doesn't bring it back, and confirming clears.
    func testClipboardClearConfirmationStaysWithItsMenu() throws {
        let app = launchApp(withClipboardEntry: true)
        try requireCompactSelector(in: app)
        try visibleTouchCenter(of: app.buttons["clipboard-tab"], in: app).tap()
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        let entries = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "clipboard-entry-")
        )
        XCTAssertTrue(entries.firstMatch.waitForExistence(timeout: 5))
        let actions = app.buttons["library-actions"]
        let prompt = app.staticTexts["Clear unpinned history?"]
        func askToClear() {
            waitForHittable(actions)
            actions.tap()
            let clear = app.buttons["Clear unpinned history"]
            XCTAssertTrue(clear.waitForExistence(timeout: 3))
            clear.tap()
            XCTAssertTrue(prompt.waitForExistence(timeout: 3))
        }

        askToClear()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.6)).tap()
        XCTAssertTrue(prompt.waitForNonExistence(timeout: 3))
        XCTAssertTrue(entries.firstMatch.exists)
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -240, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        let back = app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.45))
        back.press(forDuration: 0.05, thenDragTo: back.withOffset(CGVector(dx: 240, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(prompt.exists, "A cancelled prompt must not return with its page.")

        askToClear()
        app.buttons["Clear unpinned history"].tap()
        XCTAssertTrue(entries.firstMatch.waitForNonExistence(timeout: 5))
    }

    /// Under Reduce Motion, pages fade in place instead of sliding, so they share one place on
    /// screen. The shared bar still follows the selected page's own list for its scroll edge, and
    /// takes it back after Search covers it.
    func testBarFollowsSelectedListUnderReduceMotion() throws {
        try ReduceMotionSetting.enable(for: self)
        let app = launchApp(withGatheringFixtures: true, withPageLayoutProbe: true)
        try requireCompactSelector(in: app)
        let probes = ["Inbox", "Work"].reduce(into: [String: XCUIElement]()) {
            $0[$1] = app.otherElements["page-layout-\($1)"]
        }

        /// No selected page: the bar follows no list.
        func assertBarFollows(_ selected: String?) throws {
            if let selected { XCTAssertTrue(libraryPage(named: selected, in: app).waitForExistence(timeout: 3)) }
            let follows = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                probes.allSatisfy { page, probe in
                    guard probe.exists, let sample = try? self.pageLayoutSamples(from: probe).last else { return false }
                    return sample["reduceMotion"] == 1 && sample["barFollowsList"] == (page == selected ? 1 : 0)
                }
            }, object: app)
            let result = XCTWaiter.wait(for: [follows], timeout: 5)
            let samples = probes.mapValues { try? self.pageLayoutSamples(from: $0).last }
            XCTAssertEqual(result, .completed, "The bar must follow \(selected ?? "no")'s list: \(samples)")
        }
        func swipe(from x: CGFloat, by distance: CGFloat, to page: String) throws {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.45))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: distance, dy: 0)))
            try assertBarFollows(page)
        }

        // Visit Work once so both pages stay mounted.
        try swipe(from: 0.85, by: -240, to: "Work")
        try swipe(from: 0.15, by: 240, to: "Inbox")
        try swipe(from: 0.85, by: -240, to: "Work")
        keepScreenshot(of: app, named: "Work under Reduce Motion")
        _ = openSearch(in: app)
        try assertBarFollows(nil)
        closeSearch(in: app)
        try assertBarFollows("Work")
    }

    func testPageSwipePreservesListPositionAndTitle() throws {
        continueAfterFailure = false
        let app = launchApp(withLongList: true)
        try requireCompactSelector(in: app)
        let anchor = scrollToListAnchor(in: app)
        let originalY = anchor.frame.minY
        let originalTitleTop = pageTitleTop(named: "Inbox", in: app)

        for _ in 0..<3 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.45))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 200, dy: 0)))
            XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
            let back = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.45))
            back.press(forDuration: 0.05, thenDragTo: back.withOffset(CGVector(dx: -200, dy: 0)))
            XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
            assertListAnchor(anchor, at: originalY, titleTop: originalTitleTop, in: app)
        }
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "List position and compact title after repeated page swipes"
        proof.lifetime = .keepAlways
        add(proof)
    }

    func testSearchPreservesListPositionAndTitle() throws {
        continueAfterFailure = false
        let app = launchApp(withLongList: true, withPageLayoutProbe: true)
        try requireCompactSelector(in: app)
        let anchor = scrollToListAnchor(in: app)
        let originalY = anchor.frame.minY
        let originalTitleTop = pageTitleTop(named: "Inbox", in: app)
        let probe = app.otherElements["page-layout-Inbox"]
        let before = try XCTUnwrap(pageLayoutSamples(from: probe).last)
        let originalTitleHeight = before["visibleTitleHeight"] ?? 0
        keepScreenshot(of: app, named: "Inbox before Search")

        let search = openSearch(in: app)
        search.typeText("No fixture matches this query")
        XCTAssertTrue(app.descendants(matching: .any)["empty-search"].waitForExistence(timeout: 3))
        closeSearch(in: app)

        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard anchor.exists, abs(anchor.frame.minY - originalY) <= 3,
                  self.sameTitleTop(self.pageTitleTop(named: "Inbox", in: app), originalTitleTop),
                  let sample = try? self.pageLayoutSamples(from: probe).last else { return false }
            return abs((sample["visibleTitleHeight"] ?? 0) - originalTitleHeight) <= 1
        }, object: app)
        let result = XCTWaiter.wait(for: [restored], timeout: 4)
        let restoredY = anchor.exists ? anchor.frame.minY : nil
        let restoredTitleTop = pageTitleTop(named: "Inbox", in: app)
        let position = "Inbox anchor minY before Search: \(originalY); after: \(String(describing: restoredY))."
        let bar = "Inbox title top before Search: \(String(describing: originalTitleTop)); after: \(String(describing: restoredTitleTop))."
        let layoutSamples = try pageLayoutSamples(from: probe)
        let after = try XCTUnwrap(layoutSamples.last)
        let restoredTitleHeight = after["visibleTitleHeight"] ?? 0
        let title = "Inbox visible title height before Search: \(originalTitleHeight); after: \(restoredTitleHeight)."
        let measurement = XCTAttachment(string: "\(position)\n\(bar)\n\(title)")
        measurement.name = "Inbox position and title around Search"
        measurement.lifetime = .keepAlways
        add(measurement)
        keepScreenshot(of: app, named: "Inbox after closing Search")
        if result != .completed || abs(restoredTitleHeight - originalTitleHeight) > 1 {
            let trace = XCTAttachment(data: try JSONEncoder().encode(layoutSamples), uniformTypeIdentifier: "public.json")
            trace.name = "Native layout during Search dismissal"
            trace.lifetime = .keepAlways
            add(trace)
        }
        XCTAssertEqual(result, .completed, "\(position) \(bar) \(title)")
        XCTAssertEqual(restoredTitleHeight, originalTitleHeight, accuracy: 1, title)
    }

    func testNewListCreationAndCancellationPreservePreviousListPosition() throws {
        continueAfterFailure = false
        let app = launchApp(withLongList: true)
        try requireCompactSelector(in: app)
        let expandedTitleTop = try XCTUnwrap(pageTitleTop(named: "Inbox", in: app))
        let anchor = scrollToListAnchor(in: app)
        let originalY = anchor.frame.minY
        let originalTitleTop = pageTitleTop(named: "Inbox", in: app)

        openNewList(in: app)
        let listName = app.textFields["list-name"]
        XCTAssertTrue(listName.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: app.buttons["cancel-new-list"], in: app).tap()
        XCTAssertTrue(listName.waitForNonExistence(timeout: 3))
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        assertListAnchor(anchor, at: originalY, titleTop: originalTitleTop, in: app)

        createList("Position check", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["empty-snips"].waitForExistence(timeout: 3))
        XCTAssertEqual(try XCTUnwrap(pageTitleTop(named: "Position check", in: app)), expandedTitleTop, accuracy: 1,
                       "A new empty list must start with its title showing")
        createSnip("First snip in the new list", in: app)
        XCTAssertFalse(app.descendants(matching: .any)["empty-snips"].exists)
        XCTAssertEqual(try XCTUnwrap(pageTitleTop(named: "Position check", in: app)), expandedTitleTop, accuracy: 1)

        revealCompactList(named: "Inbox", in: app)
        let inboxTab = compactListTab(named: "Inbox", in: app)
        let selector = app.descendants(matching: .any)["list-selector"]
        XCTAssertTrue(selector.frame.contains(inboxTab.frame), "Reveal Inbox inside the selector before tapping")
        inboxTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        assertListAnchor(anchor, at: originalY, titleTop: originalTitleTop, in: app)
        XCTAssertFalse(app.textFields["list-name"].exists, "Inactive list editors must not remain accessible")

        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Scrolled Inbox after canceling and saving a new list"
        proof.lifetime = .keepAlways
        add(proof)
    }

    func testInlineDraftRemainsEditableWhenItsListIsDeleted() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        createSnip("Moving draft", in: app)
        chooseEdit(from: row(named: "Moving draft", in: app)
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), in: app)
        let editor = app.descendants(matching: .any)["edit-snip-text"]
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        editor.typeText(" unsaved")
        XCTAssertEqual(editor.value as? String, "Moving draft unsaved")
        app.swipeDown()

        compactListTab(named: "Work", in: app)
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.7)
        XCTAssertTrue(app.buttons["Delete Work"].waitForExistence(timeout: 3))
        app.buttons["Delete Work"].tap()
        let dialog = app.alerts["Delete Work?"]
        XCTAssertTrue(dialog.waitForExistence(timeout: 3))
        dialog.buttons["Delete List"].tap()
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))

        XCTAssertTrue(editor.waitForExistence(timeout: 3), "The retained draft must belong to its new collection host")
        XCTAssertTrue(editor.isEnabled)
        XCTAssertEqual(editor.value as? String, "Moving draft unsaved")
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        editor.typeText(" in Inbox")
        XCTAssertEqual(editor.value as? String, "Moving draft unsaved in Inbox")
        app.swipeDown()
        app.buttons["edit-snip-cancel"]
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        confirmDiscardingEdit(in: app)
        XCTAssertTrue(row(named: "Moving draft", in: app).waitForExistence(timeout: 3))
    }

    func testListSwipeSwitchesEmptyListsFromContent() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        XCTAssertTrue(libraryPage(named: "Work", in: app).exists)
        XCTAssertTrue(app.staticTexts["empty-snips"].exists)

        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 160, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))

        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -160, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Work", in: app).waitForExistence(timeout: 3))
    }

    func testPageSwipeMovesBetweenInboxAndClipboard() throws {
        continueAfterFailure = false
        let app = launchApp(withClipboardEntry: true)
        try requireCompactSelector(in: app)
        createSnip("Inbox page note", in: app)

        let inboxRow = row(named: "Inbox page note", in: app)
        let toClipboard = inboxRow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        toClipboard.press(forDuration: 0.05, thenDragTo: toClipboard.withOffset(CGVector(dx: 180, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["clipboard-tab"].isSelected)
        let clipboardProof = XCTAttachment(screenshot: app.screenshot())
        clipboardProof.name = "Clipboard reached by page swipe"
        clipboardProof.lifetime = .keepAlways
        add(clipboardProof)

        let entry = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "clipboard-entry-")
        ).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        let entryY = (entry.frame.midY - app.frame.minY) / app.frame.height
        let toInbox = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: entryY))
        toInbox.press(forDuration: 0.05, thenDragTo: toInbox.withOffset(CGVector(dx: -180, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        XCTAssertTrue(row(named: "Inbox page note", in: app).exists)
        let inboxProof = XCTAttachment(screenshot: app.screenshot())
        inboxProof.name = "Inbox reached from Clipboard row"
        inboxProof.lifetime = .keepAlways
        add(inboxProof)
    }

    func testPageSwipeReachesClipboardFromScreenEdge() throws {
        continueAfterFailure = false
        let app = launchApp(withClipboardEntry: true)
        try requireCompactSelector(in: app)

        let fromLeftEdge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.55))
        fromLeftEdge.press(forDuration: 0.05, thenDragTo: fromLeftEdge.withOffset(CGVector(dx: 180, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Clipboard", in: app).waitForExistence(timeout: 3))

        let fromRightEdge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.55))
        fromRightEdge.press(forDuration: 0.05, thenDragTo: fromRightEdge.withOffset(CGVector(dx: -180, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
    }

    func testTrailingPagePullCreatesListAfterLongPull() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.55))

        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: -100, dy: 0)),
                   withVelocity: .slow, thenHoldForDuration: 0.6)
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).exists)
        XCTAssertFalse(app.textFields["list-name"].exists)

        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: -250, dy: 0)),
                   withVelocity: .slow, thenHoldForDuration: 0.6)
        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)
        let cancel = app.buttons["cancel-new-list"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 3))
        cancel.tap()
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(compactListTab(named: "New List", in: app).exists)
    }

    func testSwipingBackFromNewListEditorCancelsTheList() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.55))
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: -250, dy: 0)),
                   withVelocity: .slow, thenHoldForDuration: 0.6)
        XCTAssertTrue(app.textFields["list-name"].waitForExistence(timeout: 4))

        let back = app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.45))
        back.press(forDuration: 0.05, thenDragTo: back.withOffset(CGVector(dx: 80, dy: 0)),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(app.textFields["list-name"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["list-selector"].exists)

        back.press(forDuration: 0.05, thenDragTo: back.withOffset(CGVector(dx: 220, dy: 0)),
                   withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
        XCTAssertFalse(compactListTab(named: "New List", in: app).exists)
    }

    private static let minimumSidebarExpansionWidth: CGFloat = 900

    /// Starts on the icon rail in a window that can expand it.
    private func launchAppShowingRail(storeName: String, withRailLists: Bool = false) throws -> XCUIApplication {
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        let app = launchApp(storeName: storeName, withRailLists: withRailLists)
        if app.descendants(matching: .any)["list-selector"].waitForExistence(timeout: 3) {
            throw XCTSkip("This check needs the regular-width rail.")
        }
        XCTAssertTrue(app.buttons["clipboard-sidebar"].waitForExistence(timeout: 3))
        if UIDevice.current.userInterfaceIdiom == .pad {
            guard app.windows.firstMatch.frame.width >= Self.minimumSidebarExpansionWidth else {
                throw XCTSkip("This iPad window is too narrow to expand the sidebar.")
            }
            waitForClipboardRowWidth(in: app, "iPad shows names by default") { $0 > 150 }
            dragSidebarRow(app.buttons["clipboard-sidebar"], by: CGVector(dx: -200, dy: 0))
            waitForClipboardRowWidth(in: app, "Dragged iPad sidebar to thin rail") { $0 < 80 }
        }
        return app
    }

    private func dragSidebarRow(_ row: XCUIElement, by offset: CGVector) {
        let startX: CGFloat = offset.dx < 0 ? 0.85 : 0.5
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: startX, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(offset),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    private func waitForClipboardRowWidth(
        in app: XCUIApplication, _ description: String, _ matches: @escaping (CGFloat) -> Bool
    ) {
        let clipboard = app.buttons["clipboard-sidebar"]
        XCTAssertTrue(clipboard.waitForExistence(timeout: 3))
        let settled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in matches(clipboard.frame.width) }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 3), .completed,
                       "\(description): the Clipboard row is \(clipboard.frame.width) pt wide.")
    }

    func testNarrowWindowUsesIconsAndRestoresNamedSidebarWhenWidened() throws {
        continueAfterFailure = false
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("This check needs an iPad that crosses the sidebar breakpoint when rotated.")
        }
        XCUIDevice.shared.orientation = .portrait
        let app = launchApp(withRailLists: true)
        let window = app.windows.firstMatch
        guard window.frame.width < Self.minimumSidebarExpansionWidth else {
            throw XCTSkip("This iPad is already wide enough for names in portrait.")
        }
        if app.descendants(matching: .any)["list-selector"].exists {
            throw XCTSkip("This check needs the sidebar in portrait.")
        }
        let clipboard = app.buttons["clipboard-sidebar"]
        XCTAssertTrue(clipboard.waitForExistence(timeout: 3))
        keepScreenshot(of: app, named: "Sidebar in portrait")
        waitForClipboardRowWidth(in: app, "Portrait uses the icon rail") { $0 < 80 }

        XCUIDevice.shared.orientation = .landscapeLeft
        guard window.frame.width >= Self.minimumSidebarExpansionWidth else {
            throw XCTSkip("This iPad window is too narrow to expand the sidebar in landscape.")
        }
        waitForClipboardRowWidth(in: app, "Landscape shows list names") { $0 > 150 }
        dragSidebarRow(clipboard, by: CGVector(dx: -80, dy: 0))
        waitForClipboardRowWidth(in: app, "The named sidebar can be resized") { (175...225).contains($0) }
        let savedWidth = clipboard.frame.width
        keepScreenshot(of: app, named: "Named sidebar in landscape")

        XCUIDevice.shared.orientation = .portrait
        waitForClipboardRowWidth(in: app, "Portrait collapses the sidebar again") { $0 < 80 }
        dragSidebarRow(clipboard, by: CGVector(dx: 200, dy: 0))
        XCTAssertLessThan(clipboard.frame.width, 80, "The sidebar stays icon-only when space is tight.")

        XCUIDevice.shared.orientation = .landscapeLeft
        waitForClipboardRowWidth(in: app, "Widening restores the chosen sidebar width") { abs($0 - savedWidth) < 1 }
    }

    func testRailShowsListNamesAcrossRelaunchUntilToggledBack() throws {
        continueAfterFailure = false
        let storeName = "rail-width-\(UUID().uuidString)"
        var app = try launchAppShowingRail(storeName: storeName)
        waitForClipboardRowWidth(in: app, "Thin rail") { $0 < 80 }

        dragSidebarRow(app.buttons["clipboard-sidebar"], by: CGVector(dx: 200, dy: 0))
        waitForClipboardRowWidth(in: app, "Names shown") { $0 > 150 }

        app.terminate()
        app = launchApp(storeName: storeName)
        waitForClipboardRowWidth(in: app, "Names shown after relaunch") { $0 > 150 }

        dragSidebarRow(app.buttons["clipboard-sidebar"], by: CGVector(dx: -200, dy: 0))
        waitForClipboardRowWidth(in: app, "Rail again") { $0 < 80 }

        // iPad starts with names, so only a second relaunch shows the rail choice was saved.
        app.terminate()
        app = launchApp(storeName: storeName)
        waitForClipboardRowWidth(in: app, "Rail after relaunch") { $0 < 80 }
    }

    func testRailReordersListsAndKeepsSelectionAcrossWidths() throws {
        continueAfterFailure = false
        let store = "rail-order-\(UUID().uuidString)"
        var app = try launchAppShowingRail(storeName: store, withRailLists: true)
        let work = app.buttons["list-Work"]
        let travel = app.buttons["list-Travel"]
        XCTAssertTrue(travel.waitForExistence(timeout: 3))
        travel.tap()
        waitForSelection(travel, "Travel is selected")
        let newList = app.buttons["new-list"]
        XCTAssertTrue(newList.waitForExistence(timeout: 3))
        let railBottom = newList.frame.maxY
        let bottomGap = app.windows.firstMatch.frame.maxY - railBottom
        XCTAssertTrue((0...60).contains(bottomGap), "New List should stay at the bottom even with a short rail.")
        keepScreenshot(of: app, named: "Compact list rail")
        let travelWasFirst = travel.frame.midY < work.frame.midY
        // Keep the drag relative to one row on the Duo's offset inner display.
        let start = travel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 0, dy: work.frame.midY - travel.frame.midY))
        start.press(forDuration: 0.4, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.35)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (travel.frame.midY < work.frame.midY) != travelWasFirst
        }, object: nil)
        let result = XCTWaiter.wait(for: [moved], timeout: 5)
        if result != .completed { attachUIState("Rail after dragging Travel to Work", in: app) }
        XCTAssertEqual(result, .completed)
        XCTAssertTrue(travel.isSelected)
        dragSidebarRow(app.buttons["clipboard-sidebar"], by: CGVector(dx: 200, dy: 0))
        waitForClipboardRowWidth(in: app, "Names shown") { $0 > 150 }
        XCTAssertTrue(travel.isSelected)
        XCTAssertEqual(newList.frame.maxY, railBottom, accuracy: 1, "Expanding should keep New List pinned.")
        keepScreenshot(of: app, named: "Expanded list sidebar")
        app.terminate()
        app = launchApp(storeName: store)
        XCTAssertTrue(app.buttons["list-Travel"].waitForExistence(timeout: 4))
        XCTAssertNotEqual(app.buttons["list-Travel"].frame.midY < app.buttons["list-Work"].frame.midY,
                          travelWasFirst)
        XCTAssertLessThan(app.buttons["list-Inbox"].frame.midY, app.buttons["list-Travel"].frame.midY)
    }

    func testRailEdgeDragsResizeAndIgnoresVerticalDrags() throws {
        continueAfterFailure = false
        let app = try launchAppShowingRail(storeName: "rail-drag-\(UUID().uuidString)")
        let clipboard = app.buttons["clipboard-sidebar"]
        let inbox = app.buttons["list-Inbox"]
        XCTAssertTrue(inbox.waitForExistence(timeout: 3))
        XCTAssertTrue(inbox.isSelected)
        waitForClipboardRowWidth(in: app, "Thin rail") { $0 < 80 }

        // Dragging horizontally from anywhere on a sidebar row grows and shrinks it without tapping the row.
        let newList = app.buttons["new-list"]
        XCTAssertTrue(newList.waitForExistence(timeout: 3))
        XCTAssertLessThan(newList.frame.width, 80, "New List stays compact on the thin rail.")

        dragSidebarRow(clipboard, by: CGVector(dx: 200, dy: 0))
        waitForClipboardRowWidth(in: app, "Dragged wider from row center") { $0 > 150 }
        XCTAssertGreaterThan(newList.frame.width, 150, "New List expands into a pill with the sidebar.")
        XCTAssertTrue(inbox.isSelected, "A horizontal resize drag on Clipboard must not select Clipboard.")

        dragSidebarRow(clipboard, by: CGVector(dx: -200, dy: 0))
        waitForClipboardRowWidth(in: app, "Dragged back to the rail from row center") { $0 < 80 }
        XCTAssertLessThan(newList.frame.width, 80, "New List collapses back to a circle on the thin rail.")
        XCTAssertTrue(inbox.isSelected, "Collapsing from Clipboard must not select Clipboard.")

        // Points come from the row itself: on the open Duo, the app's XCTest origin can be offset
        // from element frames. Rows keep a 12-pt inset, so the column is the row plus 24 pt wide.
        func dragFromColumnEdge(by offset: CGVector) {
            // Start beside Inbox, below the iPad window chrome, and 4 pt past the column edge.
            let start = inbox.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                .withOffset(CGVector(dx: 12 + 4, dy: 0))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(offset),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
        }

        dragFromColumnEdge(by: CGVector(dx: 200, dy: 0))
        waitForClipboardRowWidth(in: app, "Dragged wider from seam") { $0 > 150 }

        let startInColumn = clipboard.frame.width + 24 + 4
        dragFromColumnEdge(by: CGVector(dx: 110 - startInColumn, dy: 0))
        waitForClipboardRowWidth(in: app, "Dragged back to the rail from seam") { $0 < 80 }

        // Mostly vertical, with enough sideways travel to expand the rail if it were taken as a resize.
        dragSidebarRow(clipboard, by: CGVector(dx: 80, dy: 240))
        XCTAssertLessThan(clipboard.frame.width, 80, "A vertical drag on the sidebar must not resize it.")
        let resized = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in clipboard.frame.width >= 80 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 1), .timedOut,
                       "A vertical drag on the sidebar must not resize it.")

        // Tapping a row still selects it cleanly.
        clipboard.tap()
        waitForSelection(clipboard, "Tapping Clipboard still selects Clipboard")
    }

    /// XCTest key events don't reach the iPhone Duo's inner panel, so this runs on iPad.
    func testRailArrowKeysMoveBetweenPagesAndShortcutTogglesNames() throws {
        continueAfterFailure = false
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("XCTest key events reach the rail only on iPad.")
        }
        let app = try launchAppShowingRail(storeName: "rail-keys-\(UUID().uuidString)")
        waitForClipboardRowWidth(in: app, "Thin rail") { $0 < 80 }
        createList("Work", in: app)
        dismissComposerKeyboard(in: app)
        let clipboard = app.buttons["clipboard-sidebar"]
        let inbox = app.buttons["list-Inbox"]
        let work = app.buttons["list-Work"]
        XCTAssertTrue(work.waitForExistence(timeout: 3))
        clipboard.tap()
        XCTAssertTrue(clipboard.isSelected)

        app.typeKey(.downArrow, modifierFlags: [])
        waitForSelection(inbox, "Down arrow selects Inbox")
        app.typeKey(.downArrow, modifierFlags: [])
        waitForSelection(work, "Down arrow selects Work")
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(work.isSelected, "The last page stays selected at the end of the rail.")
        app.typeKey(.upArrow, modifierFlags: [])
        waitForSelection(inbox, "Up arrow selects Inbox")
        keepScreenshot(of: app, named: "Rail keyboard focus on Inbox")

        app.typeKey("s", modifierFlags: [.command, .control])
        waitForClipboardRowWidth(in: app, "Control-Command-S shows names") { $0 > 150 }

        XCUIDevice.shared.orientation = .portrait
        if app.windows.firstMatch.frame.width < Self.minimumSidebarExpansionWidth,
           clipboard.exists {
            waitForClipboardRowWidth(in: app, "Portrait uses the icon rail") { $0 < 80 }
            app.typeKey(.downArrow, modifierFlags: [])
            waitForSelection(work, "Down arrow reaches the narrow sidebar")
            app.typeKey("s", modifierFlags: [.command, .control])
            XCUIDevice.shared.orientation = .landscapeLeft
            waitForClipboardRowWidth(in: app, "The portrait shortcut preserves the named sidebar") { $0 > 150 }
        } else {
            XCUIDevice.shared.orientation = .landscapeLeft
        }

        app.typeKey("s", modifierFlags: [.command, .control])
        waitForClipboardRowWidth(in: app, "Control-Command-S hides names") { $0 < 80 }

        work.hover()
        keepScreenshot(of: app, named: "Pointer over Work in the rail")
    }

    func testRailArrowKeysKeepThePageBehindAnAttachmentPreview() throws {
        continueAfterFailure = false
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("XCTest key events reach the rail only on iPad.")
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = launchApp(withAttachments: true)
        let clipboard = app.buttons["clipboard-sidebar"]
        guard clipboard.waitForExistence(timeout: 5) else {
            throw XCTSkip("This check needs the regular-width rail.")
        }
        let inbox = app.buttons["list-Inbox"]
        inbox.tap()
        waitForSelection(inbox, "Inbox starts selected")
        app.buttons["compact-attachment-preview-sample.png"].tap()
        let image = app.images["Image preview"]
        XCTAssertTrue(image.waitForExistence(timeout: 5))

        app.typeKey(.upArrow, modifierFlags: [])
        app.buttons["dismiss-attachment-image"].tap()
        XCTAssertTrue(image.waitForNonExistence(timeout: 3))
        XCTAssertTrue(inbox.isSelected, "An arrow key must not change the page behind a preview.")
        // The preview counts as open until its closing animation ends.
        let isSettled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: inbox)
        XCTAssertEqual(XCTWaiter.wait(for: [isSettled], timeout: 3), .completed)
        Thread.sleep(forTimeInterval: 1)
        app.typeKey(.upArrow, modifierFlags: [])
        waitForSelection(clipboard, "Arrow keys work again once the preview closes")
    }

    private func waitForSelection(_ element: XCUIElement, _ description: String) {
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 3), .completed, description)
    }

    func testLastSnipCanScrollAboveRegularComposer() throws {
        continueAfterFailure = false
        let app = launchApp(withLongList: true, darkMode: true)
        if app.descendants(matching: .any)["list-selector"].exists {
            throw XCTSkip("This check needs the regular-width rail.")
        }
        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        let list = activeSnipViewport(in: app)
        XCTAssertGreaterThanOrEqual(list.frame.maxY, composer.frame.maxY)
        keepScreenshot(of: app, named: "Inbox behind regular composer")

        let oldest = collectionRow(named: "Fixture oldest", in: app)
        for _ in 0..<12 where !oldest.exists || oldest.frame.maxY > composer.frame.minY {
            list.swipeUp()
        }
        XCTAssertTrue(oldest.isHittable)
        XCTAssertLessThanOrEqual(oldest.frame.maxY, composer.frame.minY)
    }

    func testLastSnipCanScrollAboveCompactControls() throws {
        continueAfterFailure = false
        let app = launchApp(withLongList: true, withPageLayoutProbe: true, darkMode: true)
        try requireCompactSelector(in: app)
        let oldest = collectionRow(named: "Fixture oldest", in: app)
        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        let newest = collectionRow(named: "Fixture 23", in: app)
        let selector = app.descendants(matching: .any)["list-selector"]
        let probe = app.otherElements["page-layout-Inbox"]
        XCTAssertTrue(probe.waitForExistence(timeout: 5))
        let layout = try XCTUnwrap(pageLayoutSamples(from: probe).last)
        let inset = try XCTUnwrap(layout["windowBottomInset"])
        let bottomGap = app.windows.firstMatch.frame.maxY - selector.frame.maxY
        XCTAssertEqual(bottomGap, inset, accuracy: 1, "The tabs should end at the bottom safe-area boundary.")
        keepScreenshot(of: app, named: "Inbox behind compact controls")
        XCTAssertGreaterThanOrEqual(
            activeSnipViewport(in: app).frame.maxY, selector.frame.maxY,
            "The list must extend behind the floating composer and list selector."
        )
        XCTAssertTrue(hasVisibleTouchTarget(newest, within: activeSnipViewport(in: app), in: app))
        let edgeStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.70))
            .withOffset(CGVector(dx: 8, dy: 0))
        edgeStart.press(forDuration: 0.05, thenDragTo: edgeStart.withOffset(CGVector(dx: 0, dy: -320)))
        XCTAssertFalse(newest.exists, "Vertical scrolling must work from the edge")
        for _ in 0..<12 where !hasVisibleTouchTarget(oldest, within: activeSnipViewport(in: app), in: app) || oldest.frame.maxY > composer.frame.minY {
            app.swipeUp()
        }
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Scrolled to final snip"
        proof.lifetime = .keepAlways
        add(proof)
        XCTAssertTrue(hasVisibleTouchTarget(oldest, within: activeSnipViewport(in: app), in: app), "The final snip must be reachable by scrolling")
        XCTAssertLessThanOrEqual(oldest.frame.maxY, composer.frame.minY)
    }

    func testVerticalScrollFromRowCenterDoesNotSwitchLists() throws {
        continueAfterFailure = false
        let app = launchApp(withLongList: true)
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        compactListTab(named: "Inbox", in: app).tap()

        let newest = collectionRow(named: "Fixture 23", in: app)
        let lowerRow = collectionRow(named: "Fixture 20", in: app)
        let sourceRowsReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.hasVisibleTouchTarget(newest, within: self.activeSnipViewport(in: app), in: app)
                && self.hasVisibleTouchTarget(lowerRow, within: self.activeSnipViewport(in: app), in: app)
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [sourceRowsReady], timeout: 5), .completed)
        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertLessThanOrEqual(lowerRow.frame.maxY, composer.frame.minY)
        let start = lowerRow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 25, dy: -300)))

        XCTAssertFalse(newest.exists, "Vertical scrolling must work from row content")
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).exists)
        XCTAssertTrue(compactListTab(named: "Inbox", in: app).isSelected)
    }

    func testHorizontalEndPullDoesNotScrollLongListVertically() throws {
        continueAfterFailure = false
        let app = launchApp(withLongList: true)
        try requireCompactSelector(in: app)
        let newest = collectionRow(named: "Fixture 23", in: app)
        let lowerRow = collectionRow(named: "Fixture 17", in: app)
        XCTAssertTrue(hasVisibleTouchTarget(newest, within: activeSnipViewport(in: app), in: app))
        XCTAssertTrue(hasVisibleTouchTarget(lowerRow, within: activeSnipViewport(in: app), in: app))
        let initialY = newest.frame.minY

        let start = lowerRow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(
            forDuration: 0.05,
            thenDragTo: start.withOffset(CGVector(dx: -140, dy: -75)),
            withVelocity: .slow,
            thenHoldForDuration: 0.3
        )

        XCTAssertTrue(libraryPage(named: "Inbox", in: app).exists)
        XCTAssertEqual(newest.frame.minY, initialY, accuracy: 3,
                       "A horizontal page pull must own the gesture until finger lift")
    }

    func testEdgeSwipeDoesNotDiscardInlineSnipDraft() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        createSnip("Keep draft", in: app)
        chooseEdit(from: try visibleTouchCenter(of: row(named: "Keep draft", in: app), in: app), in: app)
        let editor = app.descendants(matching: .any)["edit-snip-text"]
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: editor, in: app).tap()
        editor.typeText(" unsaved")
        app.swipeDown()
        let draft = editor.value as? String

        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.45))
            .withOffset(CGVector(dx: 8, dy: 0))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 130, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Work", in: app).exists)
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        XCTAssertEqual(editor.value as? String, draft)
    }

    func testEdgeSwipeDoesNotLeaveFocusedComposer() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        let composer = app.descendants(matching: .any)["composer-text"]
        XCTAssertTrue(composer.waitForExistence(timeout: 3))
        composer.tap()
        composer.typeText("Unsent edge draft")

        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.45))
            .withOffset(CGVector(dx: 8, dy: 0))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 130, dy: 0)))

        XCTAssertTrue(libraryPage(named: "Work", in: app).exists)
        XCTAssertEqual(composer.value as? String, "Unsent edge draft")
    }

    func testLandscapeScreenEdgeSwipeSwitchesLists() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = launchApp()
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        let emptyStates = app.staticTexts.matching(identifier: "empty-snips")
            .matching(NSPredicate(format: "enabled == true"))
        let body = emptyStates.element
        XCTAssertTrue(body.waitForExistence(timeout: 3))
        XCTAssertEqual(emptyStates.count, 1)
        let start = body.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.3))
            .withOffset(CGVector(dx: 8, dy: 0))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 180, dy: 0)))
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
    }

    func testScreenEdgeSwipeDoesNotSwitchBehindAttachmentPreview() throws {
        continueAfterFailure = false
        let app = launchApp(withAttachments: true)
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        compactListTab(named: "Inbox", in: app).tap()
        let preview = app.buttons["compact-attachment-preview-sample.png"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let image = app.images["Image preview"]
        XCTAssertTrue(image.waitForExistence(timeout: 5))

        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.45))
            .withOffset(CGVector(dx: -8, dy: 0))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -130, dy: 0)))
        XCTAssertTrue(image.exists)
        app.buttons["dismiss-attachment-image"].tap()
        XCTAssertTrue(libraryPage(named: "Inbox", in: app).waitForExistence(timeout: 3))
    }

    func testUnavailableListSwipeKeepsRowContextActionsAvailable() throws {
        continueAfterFailure = false
        let app = launchApp()
        try requireCompactSelector(in: app)
        createList("Work", in: app)
        createSnip("Last list row action", in: app)
        let occupiedRow = row(named: "Last list row action", in: app)
        let start = occupiedRow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -130, dy: 0)))

        XCTAssertTrue(libraryPage(named: "Work", in: app).exists)
        XCTAssertEqual(occupiedRow.value as? String, "Not Done")
        try visibleTouchCenter(of: occupiedRow, in: app).press(forDuration: 1)
        XCTAssertTrue(app.buttons["delete-context-snip"].waitForExistence(timeout: 3))
    }
}
