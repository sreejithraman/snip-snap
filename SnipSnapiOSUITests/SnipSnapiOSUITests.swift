import UIKit
import XCTest

/// The library page with this title. A compact page carries its own name, since the pages
/// share one navigation bar. The name sits on the page's container, or on its list when the list
/// is the whole page.
@MainActor
func libraryPage(named title: String, in app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(
        format: "label == %@ AND (elementType == %d OR elementType == %d)",
        title, XCUIElement.ElementType.other.rawValue, XCUIElement.ElementType.collectionView.rawValue
    )).firstMatch
}

/// The title a compact page shows as its list's first row.
@MainActor
func pageTitle(named title: String, in app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any)["page-title-\(title)"]
}

@MainActor
final class SnipSnapiOSUITests: XCTestCase {
    var shareAppName = ""

    override func setUp() async throws {
        try await super.setUp()
        // A test that turns Reduce Motion on can't put it back if its runner is killed.
        ReduceMotionSetting.reset()
    }

    override func tearDown() async throws {
        await MainActor.run {
            if XCUIDevice.shared.orientation != .portrait {
                XCUIDevice.shared.orientation = .portrait
            }
        }
        try await super.tearDown()
    }

    func launchApp(
        storeName: String = "ui-\(UUID().uuidString)",
        withAttachments: Bool = false,
        withRecovery: Bool = false,
        withSyncedContent: Bool = false,
        withSyncEnable: Bool = false,
        withLimitAttachments: Bool = false,
        withEncryptedReset: Bool = false,
        withCopyShareFixtures: Bool = false,
        withAgentSnips: Bool = false,
        withHapticsTrace: Bool = false,
        withLongList: Bool = false,
        withGatheringFixtures: Bool = false,
        withListHistoryFixtures: Bool = false,
        withClipboardEntry: Bool = false,
        withRailLists: Bool = false,
        withPageLayoutProbe: Bool = false,
        darkMode: Bool = false,
        contentSizeCategory: UIContentSizeCategory? = nil
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["SNIP_SNAP_UI_TESTING"] = "1"
        if darkMode { app.launchEnvironment["SNIP_SNAP_UI_TEST_APPEARANCE"] = "dark" }
        if withPageLayoutProbe { app.launchEnvironment["SNIP_SNAP_UI_TEST_PAGE_LAYOUT"] = "1" }
        if withAgentSnips { app.launchEnvironment["SNIP_SNAP_UI_TEST_AGENT_SNIPS"] = "1" }
        if withHapticsTrace { app.launchEnvironment["SNIP_SNAP_UI_TEST_HAPTICS"] = "1" }
        if withLongList { app.launchEnvironment["SNIP_SNAP_UI_TEST_LONG_LIST"] = "1" }
        if withGatheringFixtures || withListHistoryFixtures {
            app.launchEnvironment["SNIP_SNAP_UI_TEST_GATHERING"] = "1"
        }
        if withListHistoryFixtures { app.launchEnvironment["SNIP_SNAP_UI_TEST_LIST_HISTORY"] = "1" }
        if withClipboardEntry { app.launchEnvironment["SNIP_SNAP_UI_TEST_CLIPBOARD_ENTRY"] = "1" }
        if withRailLists { app.launchEnvironment["SNIP_SNAP_UI_TEST_RAIL_LISTS"] = "1" }
        app.launchEnvironment["SNIP_SNAP_UI_TEST_STORE"] = storeName
        if withAttachments { app.launchEnvironment["SNIP_SNAP_UI_TEST_ATTACHMENTS"] = "1" }
        if withRecovery { app.launchEnvironment["SNIP_SNAP_UI_TEST_RECOVERY"] = "1" }
        if withSyncedContent {
            app.launchEnvironment["SNIP_SNAP_UI_TEST_SYNC_SETTINGS"] = "1"
        }
        if withSyncEnable { app.launchEnvironment["SNIP_SNAP_UI_TEST_SYNC_ENABLE"] = "1" }
        if withLimitAttachments {
            app.launchEnvironment["SNIP_SNAP_UI_TEST_LIMIT_ATTACHMENTS"] = "1"
        }
        if withEncryptedReset {
            app.launchEnvironment["SNIP_SNAP_UI_TEST_ENCRYPTED_RESET"] = "1"
        }
        if withCopyShareFixtures {
            app.launchEnvironment["SNIP_SNAP_UI_TEST_COPY_SHARE"] = "1"
        }
        if let contentSizeCategory {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", contentSizeCategory.rawValue]
        }
        app.launch()
        shareAppName = app.label
        waitForAppStartup(in: app)
        return app
    }

    func waitForAppStartup(in app: XCUIApplication) {
        XCTAssertTrue(
            app.staticTexts["ui-test-startup-complete"].waitForExistence(timeout: 5),
            "App loading and fixture setup must finish before a workflow starts."
        )
    }

    func confirmDiscardingEdit(in app: XCUIApplication) {
        let discard = app.buttons["Discard Changes"]
        XCTAssertTrue(discard.waitForExistence(timeout: 3))
        discard.tap()
    }

    func keepScreenshot(of app: XCUIApplication, named name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func matchingSnapshots(
        identifiedBy identifier: String, in state: any XCUIElementSnapshot
    ) -> [any XCUIElementSnapshot] {
        var matches: [any XCUIElementSnapshot] = state.identifier == identifier ? [state] : []
        for child in state.children {
            matches += matchingSnapshots(identifiedBy: identifier, in: child)
        }
        return matches
    }

    func openAttachmentFixture(in app: XCUIApplication) throws {
        let fixtureRow = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Attachment fixture")
        ).firstMatch
        XCTAssertTrue(fixtureRow.waitForExistence(timeout: 5))
        try visibleTouchCenter(of: fixtureRow, in: app).press(forDuration: 1)
        let editAttachments = app.buttons["edit-snip"]
        XCTAssertTrue(editAttachments.waitForExistence(timeout: 3))
        editAttachments.tap()
        XCTAssertTrue(app.descendants(matching: .any)["edit-snip-text"].waitForExistence(timeout: 3))
    }

    func openCopyShareFixture(matching text: String, in app: XCUIApplication) throws {
        let fixture = activeSnipRows(in: app).matching(
            NSPredicate(format: "label CONTAINS %@", text)
        ).firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 5))
        let viewport = activeSnipViewport(in: app)
        for _ in 0..<3 where !hasVisibleTouchTarget(fixture, within: viewport, in: app) {
            if fixture.frame.midY < viewport.frame.minY {
                viewport.swipeDown()
            } else {
                viewport.swipeUp()
            }
        }
        try visibleTouchCenter(of: fixture, clippedTo: viewport.frame, in: app)
            .press(forDuration: 1)
    }

    func chooseDetailAction(_ identifier: String, in app: XCUIApplication) {
        let action = app.buttons[identifier]
        XCTAssertTrue(action.waitForExistence(timeout: 3))
        action.tap()
    }

    func assertCopyStatus(_ label: String, in app: XCUIApplication) {
        let expected: String
        switch label {
        case "Copied Text": expected = "Text copied"
        case "Copied Attachments": expected = "Attachments copied"
        case "Copied 2 snips": expected = "2 snips snapped"
        default: expected = "Snapped"
        }
        let status = app.descendants(matching: .any)
            .matching(identifier: "app-toast")
            .matching(NSPredicate(format: "label CONTAINS %@", expected))
            .firstMatch
        let found = status.waitForExistence(timeout: 3)
        if !found {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "Copy status lookup failure"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        XCTAssertTrue(found, "Expected the \(label) toast after copying.")
    }

    /// Where content may start below the top bar. A vertical status bar leaves the shared bar
    /// without a row, and XCTest without the bar; there the pages' top is the limit.
    func barBottom(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        if let bottom = app.navigationBars.allElementsBoundByIndex.map(\.frame.maxY).max() { return bottom }
        let pages = app.otherElements["library-pages"]
        XCTAssertTrue(pages.exists, "Expected the library pages under the bar.", file: file, line: line)
        return pages.frame.minY
    }

    /// Where the page's title sits, or nil once the list has scrolled it away.
    func pageTitleTop(named title: String, in app: XCUIApplication) -> CGFloat? {
        let element = pageTitle(named: title, in: app)
        return element.exists ? element.frame.minY : nil
    }

    func sameTitleTop(_ top: CGFloat?, _ expected: CGFloat?) -> Bool {
        switch (top, expected) {
        case (nil, nil): true
        case let (top?, expected?): abs(top - expected) <= 1
        default: false
        }
    }

    func scrollToListAnchor(in app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(collectionRow(named: "Fixture 23", in: app).waitForExistence(timeout: 5))
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.68))
        start.press(forDuration: 0.05,
                    thenDragTo: start.withOffset(CGVector(dx: 0, dy: -300)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertFalse(collectionRow(named: "Fixture 23", in: app).exists)
        let anchor = collectionRow(named: "Fixture 17", in: app)
        XCTAssertTrue(anchor.exists)
        XCTAssertGreaterThan(anchor.frame.minY, barBottom(in: app), "The anchor must show below the navigation bar.")
        XCTAssertLessThan(anchor.frame.maxY, app.descendants(matching: .any)["composer-text"].frame.minY)
        return anchor
    }

    func assertListAnchor(
        _ anchor: XCUIElement, at y: CGFloat, titleTop: CGFloat?, in app: XCUIApplication
    ) {
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            anchor.exists && abs(anchor.frame.minY - y) <= 3
                && self.sameTitleTop(self.pageTitleTop(named: "Inbox", in: app), titleTop)
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 4), .completed,
                       "Returning to Inbox must preserve the visible snip position and its title's scroll state")
    }

    func createSnip(_ text: String, in app: XCUIApplication) {
        let composer = app.descendants(matching: .any)["composer-text"].firstMatch
        guard composer.waitForExistence(timeout: 1) else {
            XCTFail("The composer must exist to create a snip.")
            return
        }
        composer.tap()
        composer.typeText(text)
        let send = app.buttons["composer-send"]
        let sendReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard send.exists, send.isEnabled else { return false }
            let frame = send.frame
            guard !frame.isEmpty, app.frame.contains(frame) else { return false }
            let keyboard = app.keyboards.firstMatch
            return !keyboard.exists || frame.maxY <= keyboard.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [sendReady], timeout: 3), .completed)
        XCTAssertEqual(composer.value as? String, text)
        // XCTest can retain Send's hit point from before the keyboard appeared.
        send.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(collectionRow(named: text, in: selectedListContents(in: app)).waitForExistence(timeout: 3))
        dismissComposerKeyboard(in: app)
    }

    func dismissComposerKeyboard(in app: XCUIApplication) {
        guard app.keyboards.firstMatch.exists else { return }
        app.swipeDown()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
    }

    func saveSnipEdit(in app: XCUIApplication) throws {
        let save = app.buttons["edit-snip-save"]
        XCTAssertTrue(save.waitForExistence(timeout: 3))
        try visibleTouchCenter(of: save, in: app).tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8), "The edit did not finish saving.")
    }

    // Synthetic SwiftUI accessibility containers can lack an AX hit point even when touch works.
    func visibleSearchResultTouchCenter(
        identifiedBy identifier: String, in app: XCUIApplication
    ) throws -> XCUICoordinate {
        var point: CGVector?
        var observations: [String] = []
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let began = ContinuousClock.now
            guard let state = try? app.snapshot() else {
                observations.append("Snapshot unavailable after \(began.duration(to: ContinuousClock.now)).")
                return false
            }
            let owners = self.matchingSnapshots(identifiedBy: "global-search-results", in: state)
            guard owners.count == 1, let owner = owners.first, owner.isEnabled else {
                observations.append("Search owners=\(owners.count), elapsed=\(began.duration(to: ContinuousClock.now)).")
                return false
            }
            let targets = self.matchingSnapshots(identifiedBy: identifier, in: owner)
            guard targets.count == 1, let target = targets.first else {
                observations.append("Target matches=\(targets.count), elapsed=\(began.duration(to: ContinuousClock.now)).")
                return false
            }
            let visible = target.frame.intersection(owner.frame).intersection(state.frame)
            observations.append("enabled=\(target.isEnabled), target=\(target.frame), visible=\(visible), elapsed=\(began.duration(to: ContinuousClock.now)).")
            guard target.isEnabled, !visible.isNull, !visible.isEmpty else { return false }
            point = CGVector(dx: visible.midX - state.frame.minX, dy: visible.midY - state.frame.minY)
            return true
        }, object: nil)
        let outcome = XCTWaiter.wait(for: [ready], timeout: 5)
        let evidence = XCTAttachment(string: observations.joined(separator: "\n"))
        evidence.name = "Search result snapshot readiness"
        evidence.lifetime = .keepAlways
        add(evidence)
        if outcome != .completed { attachUIState("Search result before editing", in: app) }
        XCTAssertEqual(outcome, .completed, "The search-owned result must be enabled and visible.")
        return app.coordinate(withNormalizedOffset: .zero).withOffset(try XCTUnwrap(point))
    }

    func visibleTouchCenter(
        of element: XCUIElement,
        clippedTo bounds: CGRect? = nil,
        in app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> XCUICoordinate {
        // SwiftUI glass controls can accept touch without a native AX hit point.
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.hasVisibleTouchTarget(element, clippedTo: bounds, in: app)
        }, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed,
                       "The intended control must be enabled and visibly reachable.", file: file, line: line)
        let visibleFrame = element.frame.intersection(bounds ?? app.frame).intersection(app.frame)
        let point = try XCTUnwrap(
            visibleFrame.isNull || visibleFrame.isEmpty
                ? nil : CGPoint(x: visibleFrame.midX, y: visibleFrame.midY),
            "The intended touch target must intersect its visible container.",
            file: file, line: line
        )
        return app.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: point.x - app.frame.minX, dy: point.y - app.frame.minY)
        )
    }

    func hasVisibleTouchTarget(
        _ element: XCUIElement,
        within viewport: XCUIElement,
        in app: XCUIApplication
    ) -> Bool {
        guard viewport.exists else { return false }
        return hasVisibleTouchTarget(element, clippedTo: viewport.frame, in: app)
    }

    func hasVisibleTouchTarget(
        _ element: XCUIElement,
        clippedTo bounds: CGRect? = nil,
        in app: XCUIApplication
    ) -> Bool {
        guard element.exists, element.isEnabled else { return false }
        let frame = element.frame
        let visible = frame.intersection(bounds ?? app.frame).intersection(app.frame)
        return !visible.isNull && !visible.isEmpty
    }

    func ensureOnscreenKeyboard(
        for element: XCUIElement,
        in app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        // XCTest text entry can leave the software keyboard offscreen until the next touch.
        var inputBounds = app.frame
        if let state = try? app.snapshot(), let keyboard = keyboardObservation(in: state).visibleFrame {
            inputBounds.size.height = max(0, keyboard.minY - inputBounds.minY)
        }
        try visibleTouchCenter(
            of: element, clippedTo: inputBounds, in: app, file: file, line: line
        ).tap()
        let identifier = element.identifier
        var lastObservation = "No input and keyboard snapshot was captured."
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let state = try? app.snapshot() else { return false }
            let inputs = self.matchingSnapshots(identifiedBy: identifier, in: state)
            let keyboard = self.keyboardObservation(in: state)
            let inputVisible = inputs.contains { $0.isEnabled && !$0.frame.isEmpty && state.frame.intersects($0.frame) }
            lastObservation = "input=\(identifier), visible=\(inputVisible), app=\(state.frame), keyboard=\(keyboard)"
            return inputVisible && keyboard.visibleFrame != nil
        }, object: nil)
        let ready = XCTWaiter.wait(for: [visible], timeout: 3)
        if ready != .completed { attachUIState("Keyboard after focusing input", in: app) }
        XCTAssertEqual(ready, .completed, lastObservation, file: file, line: line)
    }

    struct KeyboardObservation {
        let rawFrames: [CGRect]
        let visibleFrame: CGRect?
    }

    func keyboardObservation(in state: any XCUIElementSnapshot) -> KeyboardObservation {
        func frames(in node: any XCUIElementSnapshot) -> [CGRect] {
            (node.elementType == .keyboard ? [node.frame] : []) + node.children.flatMap { frames(in: $0) }
        }
        let rawFrames = frames(in: state)
        let bounds = state.frame
        let visibleFrames = rawFrames.compactMap { frame -> CGRect? in
            guard !frame.isEmpty else { return nil }
            if bounds.contains(frame) { return frame }
            // XCTest sometimes reports a landscape keyboard in portrait screen coordinates.
            let portraitBounds = CGRect(origin: bounds.origin, size: CGSize(width: bounds.height, height: bounds.width))
            guard bounds.width > bounds.height, portraitBounds.contains(frame) else { return nil }
            let local = frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
            let rotated: CGRect
            switch XCUIDevice.shared.orientation {
            case .landscapeLeft:
                rotated = CGRect(x: local.minY, y: bounds.height - local.maxX,
                                 width: local.height, height: local.width)
            case .landscapeRight:
                rotated = CGRect(x: bounds.width - local.maxY, y: local.minX,
                                 width: local.height, height: local.width)
            default:
                return nil
            }
            let normalized = rotated.offsetBy(dx: bounds.minX, dy: bounds.minY)
            return bounds.contains(normalized) ? normalized : nil
        }
        return KeyboardObservation(rawFrames: rawFrames, visibleFrame: visibleFrames.count == 1 ? visibleFrames[0] : nil)
    }

    func waitForHittable(
        _ element: XCUIElement,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
            object: element
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [ready], timeout: timeout), .completed,
            "The intended control must be enabled and hittable before continuing.",
            file: file, line: line
        )
    }

    func tapVisibleSelectorTab(
        _ tab: XCUIElement,
        in app: XCUIApplication,
        reselect: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if tab.exists, tab.isSelected, !reselect { return }
        guard !app.descendants(matching: .any)["list-management-panel"].exists,
              !app.textFields["list-name"].exists else {
            XCTFail("Selecting a list must not tap through a manager or list editor.", file: file, line: line)
            return
        }
        let selector = app.descendants(matching: .any)["list-selector"]
        guard selector.exists else {
            waitForHittable(tab, file: file, line: line)
            tab.tap()
            return
        }
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard tab.exists, tab.isEnabled, selector.exists else { return false }
            let target = tab.frame.intersection(selector.frame.insetBy(dx: 4, dy: 4))
            return target.width >= 12 && target.height >= 32
        }, object: tab)
        guard XCTWaiter.wait(for: [visible], timeout: 5) == .completed else {
            XCTFail("The intended tab must be visible inside the selector.", file: file, line: line)
            return
        }
        // Neighboring tabs keep full accessibility frames beyond the clipped
        // strip. Their centers can overlap Paste or Search; tap the visible part.
        let target = tab.frame.intersection(selector.frame.insetBy(dx: 4, dy: 4))
        selector.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: target.midX - selector.frame.minX,
            dy: target.midY - selector.frame.minY
        )).tap()
        let selected = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "selected == true"), object: tab
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [selected], timeout: 5), .completed,
            "The tapped selector tab must become the selected destination.",
            file: file, line: line
        )
    }

    func openSearch(in app: XCUIApplication) -> XCUIElement {
        let field = app.searchFields["Search"]
        if !field.exists {
            let button = app.buttons["Search"]
            XCTAssertTrue(button.waitForExistence(timeout: 3))
            button.tap()
        }
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        if field.value(forKey: "hasKeyboardFocus") as? Bool != true && !field.hasFocus {
            field.tap()
        }
        return field
    }

    func attachUIState(_ name: String, in app: XCUIApplication) {
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = name
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func closeSearch(in app: XCUIApplication) {
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "Cancel Search", "close"])).firstMatch
        if UIDevice.current.userInterfaceIdiom == .pad, app.buttons["clipboard-sidebar"].exists, !cancel.exists {
            let selectedPage = app.buttons.matching(NSPredicate(
                format: "selected == true AND (identifier BEGINSWITH %@ OR identifier == %@)",
                "list-", "clipboard-sidebar"
            )).element
            let pageID = selectedPage.identifier
            let field = app.searchFields["Search"]
            let clearQuery = field.buttons["Clear text"]
            if clearQuery.exists {
                clearQuery.tap()
            }
            if field.exists {
                XCTAssertTrue(selectedPage.isHittable, "The current sidebar page must be reachable outside Search.")
                selectedPage.tap()
            }
            let dismissed = field.waitForNonExistence(timeout: 3)
            if !dismissed { attachUIState("iPad Search after dismissal", in: app) }
            XCTAssertTrue(dismissed, "The expanded iPad Search field must close.")
            XCTAssertTrue(app.buttons[pageID].isSelected, "Closing Search must keep the current page selected.")
            return
        }
        XCTAssertTrue(cancel.waitForExistence(timeout: 3))
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: cancel)
        let closeIsVisible = XCTWaiter.wait(for: [hittable], timeout: 10) == .completed
        if !closeIsVisible { attachUIState("Search Close unavailable", in: app) }
        XCTAssertTrue(closeIsVisible, "Search Close must be visible before tapping it.")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 3))
    }

    func activeSnipViewport(in app: XCUIApplication) -> XCUIElement {
        app.collectionViews.matching(NSPredicate(format: "enabled == true")).firstMatch
    }

    func activeSnipRows(in app: XCUIApplication) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(
            format: "identifier MATCHES %@ AND enabled == true",
            "snip-[0-9A-Fa-f-]{36}"
        ))
    }

    func row(named text: String, in app: XCUIApplication) -> XCUIElement {
        let row = activeSnipRows(in: app).matching(
            NSPredicate(format: "label BEGINSWITH %@", text)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        return row
    }

    func selectedListContents(in app: XCUIApplication) -> XCUIElement {
        let contents = app.collectionViews.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND enabled == true", "snip-list-"
        )).element
        XCTAssertTrue(contents.waitForExistence(timeout: 3))
        // Keep this list's identity when navigation makes its page inactive.
        return app.collectionViews[contents.identifier]
    }

    func listContents(for tab: XCUIElement, in app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(tab.waitForExistence(timeout: 3))
        let identifier = tab.identifier
        XCTAssertTrue(identifier.hasPrefix("list-tab-"))
        let listID = identifier.dropFirst("list-tab-".count)
        return app.collectionViews["snip-list-\(listID)"]
    }

    func collectionRow(named text: String, in container: XCUIElement) -> XCUIElement {
        collectionRows(named: text, in: container).firstMatch
    }

    func collectionRows(named text: String, in container: XCUIElement) -> XCUIElementQuery {
        container.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", text))
    }

    /// The selector centers in this row, which follows the safe area rather than the window.
    func compactControlsRow(in app: XCUIApplication) -> CGRect {
        app.buttons["paste-to-clipboard"].frame.union(app.buttons["Search"].frame)
    }

    func requireCompactSelector(in app: XCUIApplication) throws {
        if app.descendants(matching: .any)["list-selector"].waitForExistence(timeout: 3) {
            return
        }
        guard app.buttons["list-Inbox"].exists else {
            XCTFail("The loaded library must expose either its compact selector or its sidebar or rail.")
            return
        }
        throw XCTSkip("This workflow requires the compact library layout; the current window uses a sidebar or rail.")
    }

    func openListEditor(named name: String, in app: XCUIApplication) {
        let usesSidebar = app.buttons["list-\(name)"].exists
        let listID = usesSidebar ? nil : compactListTab(named: name, in: app).identifier
            .dropFirst("list-tab-".count)
        openListActions(named: name, in: app)
        let edit: XCUIElement
        if usesSidebar {
            edit = app.descendants(matching: .any).matching(
                NSPredicate(format: "label BEGINSWITH %@", "Edit List")
            ).firstMatch
        } else if let listID {
            edit = app.buttons["list-management-edit-\(listID)"]
        } else {
            XCTFail("List identifier must be captured before opening its actions.")
            return
        }
        XCTAssertTrue(edit.waitForExistence(timeout: 3))
        edit.tap()
    }

    private func openListActions(named name: String, in app: XCUIApplication) {
        let sidebarList = app.buttons["list-\(name)"]
        if sidebarList.exists {
            sidebarList.press(forDuration: 1)
        } else {
            compactListTab(named: name, in: app).press(forDuration: 0.7)
        }
    }

    func selectList(
        named name: String,
        in app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        tapVisibleSelectorTab(listControl(named: name, in: app), in: app, file: file, line: line)
        XCTAssertTrue(libraryPage(named: name, in: app).waitForExistence(timeout: 3), file: file, line: line)
    }

    func listControl(named name: String, in app: XCUIApplication) -> XCUIElement {
        let sidebarList = app.buttons["list-\(name)"]
        if sidebarList.exists { return sidebarList }
        return compactListTab(named: name, in: app)
    }

    enum DuoPose: String, CustomStringConvertible {
        case open, closed, halfOpen = "half-open"

        var description: String { rawValue }
        /// Window width on the lit panel.
        var windowWidth: CGFloat { self == .closed ? 466 : 951 }
    }

    func duoFoldDirectory() throws -> URL {
        guard let directory = ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_FOLD_DIR"] else {
            throw XCTSkip("Folding needs TEST_RUNNER_SNIP_SNAP_UI_TEST_FOLD_DIR and a host that answers its requests.")
        }
        return URL(fileURLWithPath: directory)
    }

    /// Asks the host for a pose with `NN-<pose>.request`, waits for `NN-<pose>.done`, then for the app's window.
    func fold(
        to pose: DuoPose, through folds: URL, in app: XCUIApplication,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let previous = (try? FileManager.default.contentsOfDirectory(atPath: folds.path))?
            .filter { $0.hasSuffix(".request") }.count ?? 0
        let request = String(format: "%02d-%@", previous + 1, pose.rawValue)
        XCTAssertNoThrow(try Data().write(to: folds.appendingPathComponent("\(request).request")), file: file, line: line)
        let reply = folds.appendingPathComponent("\(request).done").path
        let folded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: reply)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [folded], timeout: 60), .completed, "The host did not fold to \(pose)", file: file, line: line)
        let window = app.windows.firstMatch
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.frame.width == pose.windowWidth
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 30), .completed, "The app did not move to the \(pose) panel", file: file, line: line)
    }

    func assertNavigationReturnsWithoutComposerFocus(
        _ composer: XCUIElement, after pose: DuoPose, in app: XCUIApplication,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard composer.value(forKey: "hasKeyboardFocus") as? Bool != true else { return }
        let paste = app.buttons["paste-to-clipboard"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "Paste stayed hidden after \(pose)", file: file, line: line)
        XCTAssertTrue(paste.isHittable, "Paste is not reachable after \(pose)", file: file, line: line)
        let selector = app.descendants(matching: .any)["list-selector"]
        if pose == .closed {
            XCTAssertTrue(selector.waitForExistence(timeout: 5), "The list tabs stayed hidden after \(pose)", file: file, line: line)
        } else {
            // The sidebar layout keeps Paste in the toolbar and turns it back on only once the
            // composer's focus has cleared.
            let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: paste)
            XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed,
                           "Composer focus stayed set after \(pose)", file: file, line: line)
            XCTAssertFalse(selector.exists, "The sidebar layout must not show list tabs", file: file, line: line)
        }
    }

    func compactListTab(named name: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@ AND label == %@",
                "list-tab-",
                name
            )
        ).firstMatch
    }

    /// Scroll-to-visible fails once a tab sits far outside the compact strip.
    func revealCompactList(named name: String, in app: XCUIApplication, scrollLimit: Int = 24) {
        guard app.descendants(matching: .any)["list-selector"].exists else { return }
        var previousFrame: CGRect?
        for gesture in 0...scrollLimit {
            guard let state = try? app.snapshot() else {
                XCTFail("The selector snapshot was unavailable.")
                return
            }
            let manager = matchingSnapshots(identifiedBy: "list-management-panel", in: state)
                .filter { $0.isEnabled && $0.frame.intersects(state.frame) }
            let editor = matchingSnapshots(identifiedBy: "list-name", in: state)
                .filter { $0.isEnabled && $0.frame.intersects(state.frame) }
            let selectors = matchingSnapshots(identifiedBy: "list-selector", in: state)
            guard manager.isEmpty, editor.isEmpty, selectors.count == 1,
                  let selector = selectors.first, selector.isEnabled else {
                attachUIState("Selector ownership changed during reveal", in: app)
                XCTFail("List reveal must stop when a manager or editor replaces the selector.")
                return
            }
            func tabs(in node: any XCUIElementSnapshot) -> [any XCUIElementSnapshot] {
                (node.identifier.hasPrefix("list-tab-") || node.identifier == "clipboard-tab" ? [node] : [])
                    + node.children.flatMap { tabs(in: $0) }
            }
            let capturedTabs = tabs(in: selector)
            let targets = capturedTabs.filter { $0.label == name }
            let owners = capturedTabs.filter(\.isSelected)
            guard targets.count == 1, let target = targets.first, !target.frame.isEmpty,
                  owners.count == 1 else {
                attachUIState("Ambiguous selector during reveal", in: app)
                XCTFail("Reveal needs one destination and one selected owner in the same snapshot.")
                return
            }
            let clip = selector.frame.intersection(state.frame).insetBy(dx: 4, dy: 4)
            guard !clip.isEmpty, !clip.isNull else {
                XCTFail("The selector must have a visible gesture area.")
                return
            }
            let frame = target.frame
            if frame.minX >= clip.minX, frame.maxX <= clip.maxX,
               frame.intersection(clip).height >= 32 { return }
            guard gesture < scrollLimit, frame != previousFrame else {
                attachUIState("List reveal stopped making progress", in: app)
                XCTFail("List reveal stopped at gesture \(gesture)/\(scrollLimit): target=\(frame), previous=\(String(describing: previousFrame)), selector=\(selector.frame), owner=\(owners[0].identifier).")
                return
            }
            previousFrame = frame
            let towardRight = frame.minX < clip.minX
            // The selector contracts before XCTest dispatches; its center remains inside both widths.
            let startX = clip.midX
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
                dx: startX - state.frame.minX, dy: clip.midY - state.frame.minY
            ))
            let screen = state.frame.insetBy(dx: 4, dy: 4)
            let availableTravel = towardRight ? screen.maxX - startX : startX - screen.minX
            let dx = (towardRight ? 1 : -1) * min(clip.width * 0.8, availableTravel)
            start.press(
                forDuration: 0.02,
                thenDragTo: start.withOffset(CGVector(dx: dx, dy: 0))
            )
        }
    }

    func enterSelection(in app: XCUIApplication) {
        let actions = app.buttons["library-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 3))
        actions.tap()
        let select = app.buttons["select-snips"]
        XCTAssertTrue(select.waitForExistence(timeout: 3))
        select.tap()
        let selectionActions = app.buttons["selection-actions"]
        XCTAssertTrue(selectionActions.waitForExistence(timeout: 5))
    }

    func openSettings(in app: XCUIApplication) {
        let actions = app.buttons["library-actions"]
        for _ in 0..<3 {
            if actions.exists { break }
            if app.buttons["BackButton"].exists {
                app.buttons["BackButton"].tap()
            } else if app.navigationBars.buttons.firstMatch.exists {
                app.navigationBars.buttons.firstMatch.tap()
            }
        }
        XCTAssertTrue(actions.exists || actions.waitForExistence(timeout: 5))
        actions.tap()
        let settings = app.buttons["settings"]
        XCTAssertTrue(settings.exists || settings.waitForExistence(timeout: 3))
        settings.tap()
    }

    func toggle(_ element: XCUIElement) {
        let control = element.switches.firstMatch
        if control.exists {
            control.tap()
        } else {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
    }

    func createList(_ name: String, color: String? = nil, in app: XCUIApplication) {
        openNewList(in: app)
        let field = app.textFields["list-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.tap()
        field.typeText(name)
        if let color { app.buttons["list-color-\(color)"].tap() }
        let save = app.buttons["save-list"]
        if save.exists, save.isEnabled, !save.frame.isEmpty, app.frame.intersects(save.frame) {
            var savePoint: CGVector?
            var lastObservation = "No footer snapshot was captured."
            let footerReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let state = try? app.snapshot() else {
                    lastObservation = "The application snapshot was unavailable."
                    return false
                }
                let matches = self.matchingSnapshots(identifiedBy: "save-list", in: state)
                    .filter { $0.elementType == .button }
                guard matches.count == 1, let button = matches.first else {
                    lastObservation = "Save footer snapshot matches: \(matches.count)."
                    return false
                }
                let frame = button.frame
                let keyboard = self.keyboardObservation(in: state)
                let isAboveKeyboard = keyboard.visibleFrame.map { frame.maxY <= $0.minY }
                    ?? keyboard.rawFrames.isEmpty
                lastObservation = "app=\(state.frame), save=\(frame), enabled=\(button.isEnabled), keyboard=\(keyboard)"
                guard button.isEnabled, !frame.isEmpty, state.frame.contains(frame), isAboveKeyboard else { return false }
                savePoint = CGVector(dx: frame.midX - state.frame.minX, dy: frame.midY - state.frame.minY)
                return true
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [footerReady], timeout: 3), .completed, lastObservation)
            if let savePoint {
                app.coordinate(withNormalizedOffset: .zero).withOffset(savePoint).tap()
            }
        } else {
            let done = app.keyboards.buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 3))
            done.tap()
        }
        let editorClosed = field.waitForNonExistence(timeout: 5)
        if !editorClosed { attachUIState("List editor after Save", in: app) }
        XCTAssertTrue(editorClosed)
        XCTAssertTrue(libraryPage(named: name, in: app).waitForExistence(timeout: 3))
    }

    func returnToCollection(in app: XCUIApplication) {
        let back = app.buttons["BackButton"]
        if back.exists { back.tap() }
    }

    func openNewList(in app: XCUIApplication) {
        returnToLists(in: app)
        if app.buttons["new-list"].exists {
            app.buttons["new-list"].tap()
            return
        }
        let selected = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'list-tab-' AND selected == true")
        ).firstMatch
        selected.tap()
        XCTAssertTrue(app.buttons["list-management-new"].waitForExistence(timeout: 3))
        app.buttons["list-management-new"].tap()
    }

    func returnToLists(in app: XCUIApplication) {
        dismissComposerKeyboard(in: app)
        returnToCollection(in: app)
        if app.descendants(matching: .any)["list-selector"].exists { return }
        if !app.buttons["new-list"].exists, app.buttons["BackButton"].exists {
            app.buttons["BackButton"].tap()
        }
        XCTAssertTrue(app.buttons["new-list"].waitForExistence(timeout: 3))
    }
}

/// Reduce Motion for the simulator the tests run on, through the accessibility setting UIKit
/// reads. XCTest has no switch for it, so only simulator runs change it.
enum ReduceMotionSetting {
    private typealias Read = @convention(c) () -> UInt8
    private typealias Write = @convention(c) (UInt8) -> Void

    /// Turns Reduce Motion on until the test ends.
    static func enable(for test: XCTestCase) throws {
        #if targetEnvironment(simulator)
        let previous = unsafeBitCast(try symbol("_AXSReduceMotionEnabled"), to: Read.self)()
        let write = unsafeBitCast(try symbol("_AXSSetReduceMotionEnabled"), to: Write.self)
        write(1)
        test.addTeardownBlock { write(previous) }
        #else
        throw XCTSkip("Only a simulator's Reduce Motion setting is changed by tests.")
        #endif
    }

    /// Turns Reduce Motion off, as the other tests expect.
    static func reset() {
        #if targetEnvironment(simulator)
        guard let write = try? symbol("_AXSSetReduceMotionEnabled") else { return }
        unsafeBitCast(write, to: Write.self)(0)
        #endif
    }

    private static func symbol(_ name: String) throws -> UnsafeMutableRawPointer {
        try XCTUnwrap(dlsym(dlopen(nil, RTLD_NOW), name), "No Reduce Motion setting")
    }
}
