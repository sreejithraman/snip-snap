import XCTest
import SnipSnapCore
import AppKit
import Combine
import SwiftUI
@testable import SnipSnap
@testable import SnipSnapPersistence

extension AppCoordinatorTests {
    @MainActor
    func testRailListPreviewKeepsTheChosenColorAndFallsBackToAutomaticOnlyWithAListID() throws {
        let session = RailListSession(.create([]))
        let draft = session.draft
        XCTAssertEqual(draft.appearanceTab, .icon)
        XCTAssertNil(draft.accent.preset)
        draft.name = "  Weekend Plans  "
        draft.color = .yellow
        let preview = try XCTUnwrap(session.preview)
        XCTAssertEqual(preview.name, "Weekend Plans")
        XCTAssertEqual(preview.displayMark, .letters("WP"))
        XCTAssertEqual(draft.accent.preset, .yellow)
        draft.systemImage = "star.fill"
        XCTAssertEqual(session.preview?.displayMark, .icon("star.fill"))
        draft.color = nil
        XCTAssertNil(draft.accent.preset)

        let edit = RailListSession(.edit(preview))
        edit.draft.color = nil
        XCTAssertEqual(edit.accent.preset, SnipList.automaticColor(for: preview.id))
        XCTAssertEqual(edit.preview?.id, preview.id)
        XCTAssertEqual(preview.color, .yellow)
    }

    @MainActor
    func testRailListDraftBlocksOtherActionsUntilCancelledOrHidden() throws {
        let (model, coordinator) = try untrustedCoordinator()
        let parent = NSWindow()
        coordinator.attachPanelWindow(parent)
        parent.makeKeyAndOrderFront(nil)
        defer { parent.orderOut(nil) }
        let initialLists = model.lists

        coordinator.presentRailList(.create([]))
        let session = try XCTUnwrap(coordinator.panelDialogs.railList)
        let draft = session.draft
        draft.name = "Weekend"
        draft.color = .violet
        XCTAssertEqual(session.preview?.name, "Weekend")
        XCTAssertEqual(session.preview?.color, .violet)
        XCTAssertNil(parent.childWindows?.first)
        XCTAssertFalse(coordinator.acceptsDeliveryActions)
        coordinator.toggleClipboard()
        XCTAssertFalse(model.isShowingClipboard)
        coordinator.presentRailList(.create([]))
        XCTAssertTrue(coordinator.panelDialogs.railList === session)
        coordinator.dismissRailList(session)
        XCTAssertTrue(coordinator.acceptsDeliveryActions)
        XCTAssertEqual(model.lists, initialLists)

        coordinator.presentRailList(.create([]))
        coordinator.dismissRailList(session)
        XCTAssertNotNil(coordinator.panelDialogs.railList)
        coordinator.hidePanel(restoringPreviousApplication: false)
        XCTAssertNil(coordinator.panelDialogs.railList)
        XCTAssertEqual(model.lists, initialLists)
    }

    @MainActor
    func testRailListEditorWaitsForAClipboardEditToEnd() throws {
        let (model, coordinator) = try untrustedCoordinator()
        model.editingClipboardEntryID = UUID()
        for action in [RailListSession.Action.create([]), .edit(.inbox), .delete(.inbox)] {
            coordinator.presentRailList(action)
            XCTAssertNil(coordinator.panelDialogs.railList)
        }
        model.editingClipboardEntryID = nil
        coordinator.presentRailList(.create([]))
        XCTAssertNotNil(coordinator.panelDialogs.railList)
    }

    /// Mounts the rail's list editor and returns a closure that presses Return, its main action.
    @MainActor
    private func mountRailListEditor(
        _ action: RailListSession.Action, library: InMemorySnipLibrary
    ) async throws -> (model: AppModel, coordinator: AppCoordinator, session: RailListSession, pressReturn: () -> Void) {
        let suite = defaults()
        let model = AppModel(library: library, defaults: suite)
        await model.reload()
        let coordinator = AppCoordinator(
            model: model, shortcutSettings: ShortcutSettings(defaults: suite),
            isAccessibilityTrusted: { true }, accessibilitySetupDefaults: isolatedDefaults()
        )
        coordinator.presentRailList(action)
        let session = try XCTUnwrap(coordinator.panelDialogs.railList)
        let controller = NSViewController()
        let host = NSHostingView(rootView: RailListEditor(session: session, model: model, coordinator: coordinator))
        controller.view = host
        let panel = SnipSnapPanel.make(contentViewController: controller, frameAutosaveName: nil)
        panel.orderFront(nil)
        addTeardownBlock { @MainActor in panel.orderOut(nil) }
        return (model, coordinator, session, {
            host.layoutSubtreeIfNeeded()
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            ) else { return XCTFail("Could not make a Return key press") }
            XCTAssertTrue(host.performKeyEquivalent(with: event))
        })
    }

    @MainActor
    func testRailListEditorCreatesAListAndCloses() async throws {
        let (model, coordinator, session, pressReturn) = try await mountRailListEditor(
            .create([]), library: InMemorySnipLibrary(snips: [])
        )
        session.draft.name = "  Weekend  "
        session.draft.color = .violet
        try await Task.sleep(for: .milliseconds(100))
        pressReturn()

        let closed = await waitForTransition { coordinator.panelDialogs.railList == nil }
        XCTAssertTrue(closed)
        let created = try XCTUnwrap(model.lists.last)
        XCTAssertEqual(model.lists.count, 2)
        XCTAssertEqual(created.name, "Weekend")
        XCTAssertEqual(created.color, .violet)
        XCTAssertEqual(model.activeListID, created.id)
    }

    @MainActor
    func testRailListEditorSavesChangesToAList() async throws {
        let work = SnipList(id: UUID(), name: "Work", systemImage: "briefcase", position: 1)
        let (model, coordinator, session, pressReturn) = try await mountRailListEditor(
            .edit(work), library: InMemorySnipLibrary(snips: [], lists: [.inbox, work])
        )
        session.draft.name = "Studio"
        try await Task.sleep(for: .milliseconds(100))
        pressReturn()

        let closed = await waitForTransition { coordinator.panelDialogs.railList == nil }
        XCTAssertTrue(closed)
        XCTAssertEqual(model.lists.map(\.name), ["Inbox", "Studio"])
        XCTAssertEqual(model.lists.last?.id, work.id)
    }

    @MainActor
    func testRailListEditorKeepsTheDraftAfterAFailedSaveAndRetries() async throws {
        let library = InMemorySnipLibrary(snips: [])
        let (model, coordinator, session, pressReturn) = try await mountRailListEditor(.create([]), library: library)
        session.draft.name = "Weekend"
        try await Task.sleep(for: .milliseconds(100))
        await library.failBeforeNextWrite()
        pressReturn()

        let failed = await waitForTransition { session.failure != nil }
        XCTAssertTrue(failed)
        XCTAssertFalse(session.isSaving)
        XCTAssertTrue(coordinator.panelDialogs.railList === session)
        XCTAssertEqual(session.draft.name, "Weekend")
        XCTAssertEqual(model.lists.count, 1)

        try await Task.sleep(for: .milliseconds(100))
        pressReturn()
        let closed = await waitForTransition { coordinator.panelDialogs.railList == nil }
        XCTAssertTrue(closed)
        XCTAssertEqual(model.lists.map(\.name), ["Inbox", "Weekend"])
        XCTAssertNil(model.inlineFailure)
    }

    @MainActor
    func testGlobalPanelActionsKeepDialogOwnershipAndHideWithoutReopeningParent() async throws {
        let (model, coordinator) = try untrustedCoordinator()
        let panel = NSWindow()
        panel.setContentSize(NSSize(width: 382, height: 500))
        coordinator.attachPanelWindow(panel)
        panel.makeKeyAndOrderFront(nil)
        defer { panel.orderOut(nil) }
        var didDismiss = false
        var focusRequestCount = 0
        let focusRequest = coordinator.panelFocusRequests.sink { _ in
            focusRequestCount += 1
        }
        defer { focusRequest.cancel() }

        coordinator.presentPanelDialog(id: .accessibility, title: "Test") {
            didDismiss = true
        } content: {
            Text("Dialog").padding()
        }

        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        XCTAssertFalse(panel.ignoresMouseEvents)
        let dialog = try XCTUnwrap(panel.childWindows?.first)
        XCTAssertFalse(dialog.isOpaque)
        XCTAssertTrue(panel.childWindows?.contains(dialog) == true)
        XCTAssertNil(panel.attachedSheet)
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.001)
        panel.setFrameOrigin(NSPoint(x: 180, y: 180))
        let recentered = await waitForTransition(within: .seconds(2)) {
            abs(dialog.frame.midX - panel.frame.midX) <= 0.5
                && abs(dialog.frame.midY - panel.frame.midY) <= 0.5
        }
        XCTAssertTrue(recentered, "The dialog follows its moved panel")

        model.presentError("Dialog save failed")
        let attached = await waitForTransition(within: .seconds(2)) { dialog.attachedSheet != nil }

        XCTAssertTrue(attached)
        XCTAssertTrue(panel.childWindows?.first === dialog)
        model.dismissPresentedError()
        let detached = await waitForTransition(within: .seconds(2)) { dialog.attachedSheet == nil }
        XCTAssertTrue(detached)

        coordinator.toggleClipboard()

        XCTAssertFalse(model.isShowingClipboard)
        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        XCTAssertTrue(panel.childWindows?.first === dialog)

        coordinator.captureSelection()

        XCTAssertFalse(coordinator.accessibilityPermissions.isRepairPresented)
        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        XCTAssertTrue(panel.childWindows?.first === dialog)

        coordinator.focusPanelSearch()

        XCTAssertEqual(focusRequestCount, 0)
        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        XCTAssertTrue(panel.childWindows?.first === dialog)

        coordinator.togglePanel()

        XCTAssertTrue(didDismiss)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(panel.childWindows?.first)
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.001)
    }

    @MainActor
    func testFileDropCannotChangeComposerDuringPanelDialog() async throws {
        let defaultsName = "Snip SnapDialogDropTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults
        )
        let settings = ShortcutSettings(defaults: defaults)
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: settings,
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let fileDrops = PanelFileDropController()
        let content = ContentView(
            coordinator: coordinator,
            fileDropController: fileDrops,
            dragSessionController: PanelDragSessionController()
        )
        .environmentObject(model)
        .environmentObject(settings)
        let hostingController = NSHostingController(rootView: content)
        let parent = SnipSnapPanel.make(
            contentViewController: hostingController,
            frameAutosaveName: nil
        )
        coordinator.attachPanelWindow(parent)
        parent.makeKeyAndOrderFront(nil)
        defer { parent.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(100))

        let firstFile = try storeURL().deletingLastPathComponent()
            .appendingPathComponent("first-drop.txt")
        let secondFile = try storeURL().deletingLastPathComponent()
            .appendingPathComponent("blocked-drop.txt")
        try Data().write(to: firstFile)
        try Data().write(to: secondFile)
        fileDrops.fileDrops.send([firstFile])
        let attachedFirst = await waitForTransition(within: .seconds(2)) {
            model.composerDraft(for: model.activeListID).attachments == [firstFile]
        }
        XCTAssertTrue(attachedFirst)

        coordinator.presentPanelDialog(id: .accessibility, title: "New list") {} content: {
            Text("Dialog")
        }
        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        XCTAssertFalse(parent.canBecomeKey)
        fileDrops.fileDrops.send([secondFile])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.composerDraft(for: model.activeListID).attachments, [firstFile])

        coordinator.dismissPanelDialog(id: .accessibility)
        XCTAssertTrue(parent.canBecomeKey)
    }

    @MainActor
    func testDialogRequestedWhileParentIsHiddenWaitsForReopen() throws {
        let coordinator = try untrustedCoordinator().coordinator
        let parent = NSWindow()
        coordinator.attachPanelWindow(parent)

        coordinator.presentPanelDialog(id: .backupImport, title: "Import") {} content: {
            Text("Review backup")
        }

        XCTAssertFalse(parent.isVisible)
        XCTAssertNil(parent.childWindows?.first)

        coordinator.togglePanel()

        XCTAssertTrue(parent.isVisible)
        XCTAssertNotNil(parent.childWindows?.first)
        XCTAssertEqual(parent.childWindows?.first?.isOpaque, false)
        coordinator.dismissPanelDialog(id: .backupImport)
    }

    @MainActor
    func testQueuedDialogRetriesWhenAppKitMakesParentUsable() async throws {
        try skipUnlessCIForRealKeyWindow()
        let coordinator = try untrustedCoordinator().coordinator
        // Receive native key notifications even when the XCTest host is inactive.
        let parent = SnipSnapPanel(
            contentRect: NSRect(origin: .zero, size: AppWindowDefaults.defaultSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        parent.becomesKeyOnlyIfNeeded = false
        coordinator.attachPanelWindow(parent)
        coordinator.presentPanelDialog(id: .backupImport, title: "Import") {} content: {
            Text("Review backup")
        }

        XCTAssertFalse(parent.isVisible)
        XCTAssertNil(parent.childWindows?.first)
        // Compare identities: Xcode 27.1 rejects the @Sendable handler capturing the panel itself.
        let parentID = ObjectIdentifier(parent)
        let dialogBecameKey = expectation(
            forNotification: NSWindow.didBecomeKeyNotification,
            object: nil
        ) { notification in
            let window = notification.object as? NSWindow
            return MainActor.assumeIsolated {
                window?.parent.map(ObjectIdentifier.init) == parentID
            }
        }

        parent.makeKeyAndOrderFront(nil)
        defer { parent.orderOut(nil) }
        await fulfillment(of: [dialogBecameKey], timeout: 2)

        XCTAssertNotNil(parent.childWindows?.first)
        XCTAssertEqual(parent.childWindows?.first?.isOpaque, false)
        coordinator.dismissPanelDialog(id: .backupImport)
    }

    @MainActor
    func testNewDialogWaitsForActiveDialogToClose() async throws {
        let coordinator = try untrustedCoordinator().coordinator
        let parent = NSWindow()
        coordinator.attachPanelWindow(parent)
        parent.orderFront(nil)
        defer { parent.orderOut(nil) }
        var didDismissNewList = false
        coordinator.presentPanelDialog(id: .accessibility, title: "New list") {
            didDismissNewList = true
        } content: {
            Text("New list form")
        }
        let newListWindow = try XCTUnwrap(parent.childWindows?.first)

        coordinator.presentPanelDialog(id: .backupImport, title: "Import") {} content: {
            Text("Review backup")
        }

        XCTAssertTrue(parent.childWindows?.first === newListWindow)
        XCTAssertFalse(didDismissNewList)

        coordinator.dismissPanelDialog(id: .accessibility)
        await Task.yield()

        XCTAssertTrue(didDismissNewList)
        XCTAssertNotNil(parent.childWindows?.first)
        XCTAssertFalse(parent.childWindows?.first === newListWindow)
        coordinator.dismissPanelDialog(id: .backupImport)
    }

    @MainActor
    func testActivePanelDialogKeepsCompletionUndoActionable() async throws {
        let snip = Snip(content: "Undo in dialog", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.reload()
        await model.setDoneAfterExternalDropNow(versions: [snip.id: snip.updatedAt])
        let (coordinator, parent) = panelWithOpenDialog(for: model)
        defer {
            coordinator.dismissPanelDialog(id: .accessibility)
            parent.orderOut(nil)
        }
        let dialog = try XCTUnwrap(parent.childWindows?.first)
        let root = try XCTUnwrap(dialog.contentView)
        let accessibility = try MountedAccessibility(root: root)
        let undo = try await accessibility.button(identifier: "toast-action")

        XCTAssertTrue(accessibility.press(undo))

        let restorationDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while model.snips.first?.isDone == true, ContinuousClock.now < restorationDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(try XCTUnwrap(model.snips.first).isDone)
        XCTAssertNil(model.toast)
        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        XCTAssertTrue(parent.childWindows?.first === dialog)
    }

    @MainActor
    func testSnackbarDetailsActionClosesTheSnackbarBeforeOpeningDetails() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        let (coordinator, parent) = panelWithOpenDialog(for: model)
        defer {
            coordinator.dismissPanelDialog(id: .accessibility)
            parent.orderOut(nil)
        }
        model.presentError(SnipLibraryError.attachmentCopyFailed, operation: "clipboard.export")
        let failure = try XCTUnwrap(model.latestFailure)
        XCTAssertEqual(model.toast?.action, .showErrorDetails(failure.id))
        let dialog = try XCTUnwrap(parent.childWindows?.first)
        let accessibility = try MountedAccessibility(root: try XCTUnwrap(dialog.contentView))
        let details = try await accessibility.button(identifier: "toast-action")

        XCTAssertTrue(accessibility.press(details))

        XCTAssertNil(model.toast, "The presenter must close the snackbar before its action runs.")
        XCTAssertNil(model.errorDetails)
        let detailsDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while model.errorDetails == nil, ContinuousClock.now < detailsDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.errorDetails?.id, failure.id)
        XCTAssertEqual(model.dialogFailure?.id, failure.id)
        XCTAssertNil(model.toast)
    }

    @MainActor
    func testHidingDialogsPreservesDismissalOrderAndBlocksCallbackPresentation() throws {
        let parent = NSWindow()
        parent.setContentSize(NSSize(width: 382, height: 500))
        defer { parent.orderOut(nil) }
        let coordinator = AppCoordinator(
            model: AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults()),
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { false },
            accessibilitySetupDefaults: isolatedDefaults(),
            beginFilePanel: { _, _, _ in XCTFail("No picker may begin during hide") }
        )
        coordinator.attachPanelWindow(parent)
        parent.makeKeyAndOrderFront(nil)
        var events: [String] = []
        coordinator.presentPanelDialog(id: .accessibility, title: "Active") {
            events.append("active dismissed")
            XCTAssertFalse(coordinator.presentOpenPanel(NSOpenPanel()) { _ in })
            coordinator.presentPanelDialog(id: .recovery, title: "During active dismissal") {
                events.append("reentrant dismissed")
            } content: { Text("Recovery") }
        } content: { Text("New list") }
        coordinator.presentPanelDialog(id: .backupImport, title: "Pending") {
            XCTAssertNil(parent.childWindows?.first)
            events.append("pending dismissed")
            XCTAssertFalse(coordinator.presentOpenPanel(NSOpenPanel()) { _ in })
            coordinator.togglePanel()
        } content: { Text("Import") }
        coordinator.presentPanelDialog(id: .error, title: "Pending error") {
            XCTFail("Parent hide must leave the model error unacknowledged")
        } content: { Text("Error") }

        coordinator.hidePanel(restoringPreviousApplication: false)

        XCTAssertEqual(events, ["pending dismissed", "active dismissed", "reentrant dismissed"])
        XCTAssertFalse(parent.isVisible)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        coordinator.togglePanel()
        XCTAssertTrue(parent.isVisible)
        XCTAssertNil(parent.childWindows?.first)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
    }

    @MainActor
    func testHidingCoalescesRetryRequestsRaisedByTerminalDismissal() throws {
        let parent = NSWindow()
        parent.setContentSize(NSSize(width: 382, height: 500))
        defer { parent.orderOut(nil) }
        let coordinator = try untrustedCoordinator().coordinator
        coordinator.attachPanelWindow(parent)
        parent.makeKeyAndOrderFront(nil)
        var cleanupCount = 0
        var originalDismissals: [String] = []
        func requestRetry() {
            coordinator.presentPanelDialog(id: .recovery, title: "Retry") {
                cleanupCount += 1
                // Bound the fixture so the old implementation fails without hanging.
                if cleanupCount < 3 { requestRetry() }
            } content: { Text("Recovery") }
        }
        coordinator.presentPanelDialog(id: .accessibility, title: "Active") {
            originalDismissals.append("active")
            requestRetry()
        } content: { Text("New list") }
        // The queued request shares the active workflow ID but owns its callback.
        coordinator.presentPanelDialog(id: .accessibility, title: "Pending") {
            originalDismissals.append("pending")
        } content: { Text("New list") }

        coordinator.hidePanel(restoringPreviousApplication: false)

        XCTAssertEqual(originalDismissals, ["pending", "active"])
        XCTAssertEqual(cleanupCount, 1)
        XCTAssertFalse(parent.isVisible)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        coordinator.togglePanel()
        XCTAssertTrue(parent.isVisible)
        XCTAssertNil(parent.childWindows?.first)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
    }

    @MainActor
    func testHidingTerminalCleanupCannotCascadeThroughFreshDialogIDs() throws {
        let parent = NSWindow()
        parent.setContentSize(NSSize(width: 382, height: 500))
        defer { parent.orderOut(nil) }
        let coordinator = try untrustedCoordinator().coordinator
        coordinator.attachPanelWindow(parent)
        parent.makeKeyAndOrderFront(nil)
        var cleanupCount = 0
        func requestAnotherListEditor() {
            coordinator.presentPanelDialog(id: .deleteClipboardEntry(UUID()), title: "Edit list") {
                cleanupCount += 1
                if cleanupCount < 3 { requestAnotherListEditor() }
            } content: { Text("Edit list") }
        }
        coordinator.presentPanelDialog(id: .accessibility, title: "Active") {
            requestAnotherListEditor()
        } content: { Text("New list") }

        coordinator.hidePanel(restoringPreviousApplication: false)

        XCTAssertEqual(cleanupCount, 1)
        XCTAssertFalse(parent.isVisible)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        coordinator.togglePanel()
        XCTAssertTrue(parent.isVisible)
        XCTAssertNil(parent.childWindows?.first)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
    }

    /// Shows a key panel for `model` with the New list dialog open over it.
    @MainActor
    private func panelWithOpenDialog(for model: AppModel) -> (coordinator: AppCoordinator, parent: SnipSnapPanel) {
        let coordinator = AppCoordinator(
            model: model, shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let parent = SnipSnapPanel.make(
            contentViewController: NSHostingController(rootView: Text("Panel")),
            frameAutosaveName: nil
        )
        coordinator.attachPanelWindow(parent)
        parent.makeKeyAndOrderFront(nil)
        coordinator.presentPanelDialog(id: .accessibility, title: "New list", onDismiss: {}) {
            Text("Dialog stays open")
        }
        return (coordinator, parent)
    }
}
