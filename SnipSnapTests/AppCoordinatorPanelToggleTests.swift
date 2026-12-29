import XCTest
import SnipSnapCore
import AppKit
import Combine
@testable import SnipSnap
@testable import SnipSnapPersistence

extension AppCoordinatorTests {
    @MainActor
    func testCopyClipboardEntryRestoresContentWithoutClosingThePanel() throws {
        let pasteboard = NSPasteboard(
            name: .init("world.sree.snipsnap.coordinator-copy-tests.\(UUID().uuidString)")
        )
        let defaultsName = "Snip SnapCoordinatorCopyTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let history = ClipboardHistory(
            pasteboard: pasteboard,
            defaults: defaults,
            storeURL: try storeURL().deletingLastPathComponent().appendingPathComponent("clipboard.json")
        )
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults,
            clipboardHistory: history
        )
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults),
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        let entry = ClipboardEntry(
            sourceApplication: "Tests",
            items: [
                ClipboardPayloadItem(
                    representations: [
                        ClipboardRepresentation(
                            type: NSPasteboard.PasteboardType.string.rawValue,
                            data: Data("Copied from history".utf8)
                        )
                    ]
                )
            ]
        )

        XCTAssertTrue(model.placeOnClipboard(.clipboardEntry(entry), feedback: .notify))

        XCTAssertEqual(pasteboard.string(forType: .string), "Copied from history")
        XCTAssertTrue(panel.isVisible)
        XCTAssertNil(model.presentedError)
    }

    @MainActor
    func testToggleHidesAVisiblePanelOnActiveSpace() throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let coordinator = AppCoordinator(
            model: AppModel(library: repository, defaults: defaults()),
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        panel.orderFront(nil)
        XCTAssertTrue(panel.isVisible)

        coordinator.togglePanel()

        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testReopeningShowsAHiddenPanelAndLeavesAnOpenOneAlone() throws {
        let model = AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults())
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        defer { panel.orderOut(nil) }

        coordinator.reopenPanel()
        XCTAssertTrue(panel.isVisible)

        model.showClipboard()
        coordinator.reopenPanel()
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(model.isShowingClipboard)

        coordinator.hidePanel()
        coordinator.reopenPanel()
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(model.isShowingClipboard)

        model.enterSearch()
        model.query = "receipt"
        coordinator.hidePanel()
        coordinator.reopenPanel()
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(model.query, "receipt")
    }

    @MainActor
    func testTestHostRunsInTheBackground() {
        // Tests that show panels rely on this to leave the user's app in front.
        XCTAssertEqual(NSApp.activationPolicy(), .prohibited)
    }

    @MainActor
    func testTakingKeyboardFocusFailsTheTest() {
        let wasEnforced = KeyboardFocusGuard.isEnforced
        KeyboardFocusGuard.isEnforced = true
        defer { KeyboardFocusGuard.isEnforced = wasEnforced }
        for name in [NSWindow.didBecomeKeyNotification, NSApplication.didBecomeActiveNotification] {
            // Announces the change without making it, so this never takes focus itself.
            XCTExpectFailure("The guard must fail a test that takes focus.") {
                NotificationCenter.default.post(name: name, object: nil)
            }
        }
    }

    @MainActor
    func testShowingAndHidingThePanelRequestsFocusWithoutTakingIt() throws {
        let thisProcess = ProcessInfo.processInfo.processIdentifier
        let previousApplication = try XCTUnwrap(
            NSWorkspace.shared.runningApplications.first { $0.processIdentifier != thisProcess }
        )
        let recorder = ApplicationFocusRecorder(frontmostApplication: previousApplication)
        let coordinator = AppCoordinator(
            model: AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults()),
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults(),
            applicationFocus: recorder.focus
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        defer { panel.orderOut(nil) }

        coordinator.togglePanel()

        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(recorder.requests, [.snipSnap])

        coordinator.hidePanel()

        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(
            recorder.requests,
            [.snipSnap, .application(previousApplication.processIdentifier)]
        )
    }

    @MainActor
    func testToggleFromHiddenClipboardSearchOpensTheActiveListComposer() async throws {
        let model = AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults())
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        defer { panel.orderOut(nil) }
        let focusRequested = expectation(description: "Composer focus requested")
        let observation = coordinator.panelFocusRequests.sink { request in
            if case .inlineEntry = request { focusRequested.fulfill() }
        }
        defer { observation.cancel() }

        model.showClipboard()
        model.enterSearch()
        model.query = "draft"
        coordinator.togglePanel()

        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(model.isShowingClipboard)
        XCTAssertFalse(model.isSearchExpanded)
        XCTAssertEqual(model.query, "")
        await fulfillment(of: [focusRequested], timeout: 1)
        withExtendedLifetime(coordinator) {}
    }

    @MainActor
    func testClipboardShortcutOpensClipboardThenHidesIt() throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let model = AppModel(library: repository, defaults: defaults())
        model.query = "old search"
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)

        coordinator.toggleClipboard()

        XCTAssertTrue(model.isShowingClipboard)
        XCTAssertEqual(model.query, "")
        XCTAssertTrue(panel.isVisible)

        coordinator.toggleClipboard()

        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testClipboardShortcutExitsSearchBeforeTogglingClipboard() async throws {
        let model = AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults())
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }
        let focusRequested = expectation(description: "Clipboard focus requested")
        let observation = coordinator.panelFocusRequests.sink { request in
            if case .clipboard = request { focusRequested.fulfill() }
        }
        defer { observation.cancel() }

        model.showClipboard()
        model.query = "search"
        model.enterSearch()
        coordinator.toggleClipboard()

        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(model.isShowingClipboard)
        XCTAssertFalse(model.isSearchExpanded)
        XCTAssertEqual(model.query, "")
        await fulfillment(of: [focusRequested], timeout: 1)
        withExtendedLifetime(coordinator) {}
    }

    @MainActor
    func testClipboardShortcutReopensHiddenPanelWithoutLosingAnEdit() async throws {
        let snip = Snip(content: "Editing", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.waitForInitialLoad()
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        defer { panel.orderOut(nil) }
        let opened = await model.beginEditing(snip.id)
        XCTAssertTrue(opened)

        coordinator.toggleClipboard()

        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(model.editingID, snip.id)
        XCTAssertFalse(model.isShowingClipboard)
    }

    @MainActor
    func testSearchShortcutOpensHiddenPanelAndRequestsSearchFocus() async throws {
        let model = AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults())
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        defer { panel.orderOut(nil) }
        let focusRequested = expectation(description: "Search focus requested")
        let observation = coordinator.panelFocusRequests.sink { request in
            if case .search = request { focusRequested.fulfill() }
        }
        defer { observation.cancel() }

        coordinator.focusPanelSearch()

        XCTAssertTrue(panel.isVisible)
        await fulfillment(of: [focusRequested], timeout: 1)
        withExtendedLifetime(coordinator) {}
    }

    @MainActor
    func testLaterClipboardShortcutSupersedesQueuedSearchFocus() async throws {
        let model = AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults())
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        defer { panel.orderOut(nil) }
        var requests: [PanelFocusRequest] = []
        let clipboardFocusRequested = expectation(description: "Clipboard focus requested")
        let observation = coordinator.panelFocusRequests.sink { request in
            requests.append(request)
            if case .clipboard = request { clipboardFocusRequested.fulfill() }
        }
        defer { observation.cancel() }

        coordinator.focusPanelSearch()
        coordinator.toggleClipboard()

        await fulfillment(of: [clipboardFocusRequested], timeout: 1)
        withExtendedLifetime(coordinator) {}
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(model.isShowingClipboard)
        XCTAssertFalse(model.isSearchExpanded)
    }

    func testHidingRestoresThePreviousAppOnlyWhenAPanelWindowWasKey() {
        XCTAssertTrue(AppCoordinator.shouldRestorePreviousApplication(panelIsKey: true, dialogIsKey: false))
        XCTAssertTrue(AppCoordinator.shouldRestorePreviousApplication(panelIsKey: false, dialogIsKey: true))
        XCTAssertTrue(
            AppCoordinator.shouldRestorePreviousApplication(
                panelIsKey: false, dialogIsKey: false, filePanelIsKey: true
            )
        )
        XCTAssertFalse(AppCoordinator.shouldRestorePreviousApplication(panelIsKey: false, dialogIsKey: false))
    }

    func testToggleHidesWhenVisibleOnActiveSpaceOrDialogIsPresented() {
        XCTAssertTrue(
            AppCoordinator.shouldHidePanel(
                isVisible: true,
                isMiniaturized: false,
                isOnActiveSpace: true
            )
        )
        XCTAssertFalse(
            AppCoordinator.shouldHidePanel(
                isVisible: true,
                isMiniaturized: false,
                isOnActiveSpace: false
            )
        )
        XCTAssertFalse(
            AppCoordinator.shouldHidePanel(
                isVisible: false,
                isMiniaturized: false,
                isOnActiveSpace: true
            )
        )
        XCTAssertFalse(
            AppCoordinator.shouldHidePanel(
                isVisible: true,
                isMiniaturized: true,
                isOnActiveSpace: true
            )
        )
        XCTAssertTrue(
            AppCoordinator.shouldHidePanel(
                isDialogPresented: true,
                isVisible: true,
                isMiniaturized: false,
                isOnActiveSpace: false
            )
        )
    }
}
