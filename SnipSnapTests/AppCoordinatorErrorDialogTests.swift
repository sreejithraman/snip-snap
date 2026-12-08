import XCTest
import SnipSnapCore
import AppKit
import SwiftUI
@testable import SnipSnap
@testable import SnipSnapPersistence

extension AppCoordinatorTests {
    func testPendingErrorsWaitForAUsablePanel() {
        XCTAssertTrue(AppCoordinator.shouldPresentPendingError(
            isVisible: true,
            isMiniaturized: false,
            isOnActiveSpace: true
        ))
        XCTAssertFalse(AppCoordinator.shouldPresentPendingError(
            isVisible: false,
            isMiniaturized: false,
            isOnActiveSpace: true
        ))
        XCTAssertFalse(AppCoordinator.shouldPresentPendingError(
            isVisible: true,
            isMiniaturized: true,
            isOnActiveSpace: true
        ))
        XCTAssertFalse(AppCoordinator.shouldPresentPendingError(
            isVisible: true,
            isMiniaturized: false,
            isOnActiveSpace: false
        ))
    }

    @MainActor
    func testMountedErrorDialogResetsCopyConfirmationForAReplacementIncident() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { true }
        )
        let parent = SnipSnapPanel.make(
            contentViewController: NSHostingController(rootView: Text("Panel")),
            frameAutosaveName: nil
        )
        coordinator.attachPanelWindow(parent)
        parent.makeKeyAndOrderFront(nil)
        let pasteboard = NSPasteboard.general
        let originalClipboard = try XCTUnwrap(PasteboardSnapshotStore.snapshot(pasteboard))
        var copiedRevision = originalClipboard.changeCount
        defer {
            coordinator.dismissPanelDialog(id: .error)
            parent.orderOut(nil)
            _ = PasteboardSnapshotStore.restore(
                originalClipboard, to: pasteboard, ifChangeCountIs: copiedRevision
            )
        }

        model.presentError("Private incident A")
        coordinator.updatePresentedError()
        let firstFailure = try XCTUnwrap(model.dialogFailure)
        let errorWindow = try XCTUnwrap(parent.childWindows?.first)
        let mountedController = try XCTUnwrap(errorWindow.contentViewController)
        let root = try XCTUnwrap(errorWindow.contentView)
        let accessibility = try MountedAccessibility(root: root)
        let copyLabel = String(localized: "Copy error details")
        let copiedLabel = String(localized: "Error details copied")
        let firstCopyButton = try await accessibility.button(identifier: "copy-error-details", label: copyLabel)

        XCTContext.runActivity(named: "Copy details for the first incident") { _ in
            XCTAssertTrue(accessibility.press(firstCopyButton))
        }
        _ = try await accessibility.button(identifier: "copy-error-details", label: copiedLabel)
        copiedRevision = pasteboard.changeCount
        let firstReport = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertTrue(firstReport.contains(firstFailure.id.uuidString))
        XCTAssertFalse(firstReport.contains("Private incident A"))

        model.presentError("Private incident B")
        coordinator.updatePresentedError()
        let replacement = try XCTUnwrap(model.dialogFailure)

        XCTAssertNotEqual(replacement.id, firstFailure.id)
        XCTAssertTrue(parent.childWindows?.first === errorWindow)
        XCTAssertTrue(errorWindow.contentViewController === mountedController)
        let replacementCopyButton = try await accessibility.button(identifier: "copy-error-details", label: copyLabel)
        XCTAssertEqual(pasteboard.string(forType: .string), firstReport)
        XCTContext.runActivity(named: "Copy details for the replacement incident") { _ in
            XCTAssertTrue(accessibility.press(replacementCopyButton))
        }
        _ = try await accessibility.button(identifier: "copy-error-details", label: copiedLabel)
        copiedRevision = pasteboard.changeCount
        let replacementReport = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertTrue(replacementReport.contains(replacement.id.uuidString))
        XCTAssertFalse(replacementReport.contains(firstFailure.id.uuidString))
        XCTAssertFalse(replacementReport.contains("Private incident B"))
    }

    @MainActor
    func testVisiblePanelPresentsUndoFailureWithTheSameMessageAsAnInlineFailure() async throws {
        let defaultsName = "SnipSnapEqualMessageDialogTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let snip = Snip(content: "Recover this completion", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [snip])
        let model = AppModel(
            library: library,
            defaults: defaults
        )
        await model.reload()
        await model.setDoneAfterExternalDropNow(versions: [snip.id: snip.updatedAt])
        let undo = try XCTUnwrap(model.toast)
        model.closeSnackbar(undo)
        let settings = ShortcutSettings(defaults: defaults)
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: settings,
            isAccessibilityTrusted: { true }
        )
        let content = ContentView(
            coordinator: coordinator,
            fileDropController: PanelFileDropController(),
            dragSessionController: PanelDragSessionController()
        )
        .environmentObject(model)
        .environmentObject(settings)
        let parent = SnipSnapPanel.make(
            contentViewController: NSHostingController(rootView: content),
            frameAutosaveName: nil
        )
        coordinator.attachPanelWindow(parent)
        parent.makeKeyAndOrderFront(nil)
        defer {
            coordinator.dismissPanelDialog(id: .error)
            parent.orderOut(nil)
        }
        model.presentError(SnipLibraryError.storeUnavailable, operation: "clipboard.write")
        let presentedInline = await waitForTransition(within: .seconds(2)) { model.presentedError != nil }
        XCTAssertTrue(presentedInline)
        let inlineMessage = model.presentedError
        XCTAssertNil(model.dialogFailure)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)

        await library.failNextCheckedRead()
        await model.performToastActionNow(undo)

        XCTAssertEqual(model.presentedError, inlineMessage)
        XCTAssertEqual(model.dialogFailure?.operation, "snip.undo_done")
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !coordinator.panelDialogs.isPresented, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        let errorWindow = try XCTUnwrap(parent.childWindows?.first)
        XCTAssertTrue(errorWindow.canBecomeKey)
        XCTAssertNil(errorWindow.attachedSheet)
        XCTAssertTrue(model.canRetryErrorAction)

        model.presentError(SnipLibraryError.storeUnavailable, operation: "clipboard.write")
        let newerFailure = try XCTUnwrap(model.latestFailure)
        let dismissalDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while coordinator.panelDialogs.isPresented, ContinuousClock.now < dismissalDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        let pendingUndo = try XCTUnwrap(model.pendingUndoFailure)
        let renderedPanel = try XCTUnwrap(parent.contentView)
        renderedPanel.layoutSubtreeIfNeeded()
        renderedPanel.displayIfNeeded()
        let bitmap = try XCTUnwrap(renderedPanel.bitmapImageRepForCachingDisplay(in: renderedPanel.bounds))
        renderedPanel.cacheDisplay(in: renderedPanel.bounds, to: bitmap)
        let image = NSImage(size: renderedPanel.bounds.size)
        image.addRepresentation(bitmap)
        let attachment = XCTAttachment(image: image)
        attachment.name = "Mac retained Undo recovery in the main panel"
        attachment.lifetime = .keepAlways
        add(attachment)

        await model.retryPendingUndoNow(pendingUndo)

        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == snip.id }).isDone)
        XCTAssertNil(model.pendingUndoFailure)
        XCTAssertEqual(model.latestFailure?.id, newerFailure.id)
    }

    @MainActor
    func testRootErrorUsesAnOwnedGlassDialog() throws {
        let defaultsName = "Snip SnapPanelErrorTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults
        )
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults),
            isAccessibilityTrusted: { false }
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }

        model.presentError("A root action failed")
        coordinator.updatePresentedError()

        let errorWindow = try XCTUnwrap(panel.childWindows?.first)
        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        XCTAssertTrue(errorWindow.canBecomeKey)
        XCTAssertFalse(errorWindow.isOpaque)
        XCTAssertTrue(panel.childWindows?.contains(errorWindow) == true)
        XCTAssertNil(errorWindow.attachedSheet)

        coordinator.togglePanel()

        XCTAssertFalse(panel.isVisible)
        XCTAssertNotNil(model.presentedError)

        coordinator.togglePanel()

        let reopenedErrorWindow = try XCTUnwrap(panel.childWindows?.first)
        XCTAssertFalse(reopenedErrorWindow.isOpaque)
        XCTAssertTrue(panel.childWindows?.contains(reopenedErrorWindow) == true)

        model.dismissPresentedError()
        coordinator.updatePresentedError()

        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        XCTAssertNil(panel.childWindows?.first)
    }

    @MainActor
    func testRootConfirmationsUseOwnedGlassDialogs() throws {
        let defaultsName = "Snip SnapPanelConfirmationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults
        )
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults),
            isAccessibilityTrusted: { false }
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        panel.orderFront(nil)
        defer { panel.orderOut(nil) }

        let dialogIDs: [PanelDialogID] = [
            .backupImport,
            .clearClipboardHistory,
            .deleteList(UUID())
        ]
        for id in dialogIDs {
            coordinator.presentPanelDialog(id: id, title: "Test") {} content: {
                PanelConfirmationDialog(
                    title: "Confirm",
                    message: "Check this action.",
                    confirmTitle: "Continue",
                    onConfirm: {},
                    onCancel: {}
                )
            }

            let dialog = try XCTUnwrap(panel.childWindows?.first)
            XCTAssertTrue(dialog.canBecomeKey)
            XCTAssertFalse(dialog.isOpaque)
            XCTAssertTrue(panel.childWindows?.contains(dialog) == true)
            XCTAssertNil(dialog.attachedSheet)

            coordinator.dismissPanelDialog(id: id)
            XCTAssertNil(panel.childWindows?.first)
        }
    }

    @MainActor
    func testPendingFormErrorMovesToAnOwnedDialogAfterHideAndReopen() async throws {
        let defaultsName = "Snip SnapPendingPanelErrorTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults
        )
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults),
            isAccessibilityTrusted: { false }
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        panel.makeKeyAndOrderFront(nil)
        defer { panel.orderOut(nil) }

        coordinator.presentPanelDialog(id: .newList, title: "Test") {} content: {
            Text("Dialog").padding()
        }
        let formWindow = try XCTUnwrap(panel.childWindows?.first)
        model.presentError("Dialog save failed")
        let attached = await waitForTransition(within: .seconds(2)) { formWindow.attachedSheet != nil }
        XCTAssertTrue(attached)

        coordinator.togglePanel()

        XCTAssertFalse(panel.isVisible)
        XCTAssertNotNil(model.presentedError)
        XCTAssertNil(panel.childWindows?.first)

        coordinator.togglePanel()

        let errorWindow = try XCTUnwrap(panel.childWindows?.first)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(errorWindow.isOpaque)
        XCTAssertTrue(panel.childWindows?.contains(errorWindow) == true)
        XCTAssertNil(errorWindow.attachedSheet)

        model.dismissPresentedError()
        coordinator.updatePresentedError()
    }

    @MainActor
    func testPendingFormErrorMovesToAnOwnedDialogAfterNormalDismissal() async throws {
        let defaultsName = "Snip SnapDismissedFormErrorTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults
        )
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults),
            isAccessibilityTrusted: { false }
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        panel.makeKeyAndOrderFront(nil)
        defer { panel.orderOut(nil) }

        coordinator.presentPanelDialog(id: .newList, title: "Test") {} content: {
            Text("Dialog").padding()
        }
        XCTAssertNotNil(panel.childWindows?.first)
        model.presentError("Dialog save failed")

        coordinator.dismissPanelDialog(id: .newList)
        let presented = await waitForTransition(within: .seconds(2)) { panel.childWindows?.first != nil }
        XCTAssertTrue(presented)

        let errorWindow = try XCTUnwrap(panel.childWindows?.first)
        XCTAssertFalse(errorWindow.isOpaque)
        XCTAssertTrue(panel.childWindows?.contains(errorWindow) == true)
        XCTAssertNil(errorWindow.attachedSheet)
        XCTAssertNotNil(model.presentedError)

        model.dismissPresentedError()
        coordinator.updatePresentedError()
    }

    @MainActor
    func testErrorWaitsForTheUserToOpenAHiddenPanel() throws {
        let defaultsName = "Snip SnapHiddenPanelErrorTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults
        )
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults),
            isAccessibilityTrusted: { false }
        )
        let panel = NSWindow()
        coordinator.attachPanelWindow(panel)
        panel.orderOut(nil)
        defer { panel.orderOut(nil) }

        model.presentError("A hidden action failed")
        coordinator.updatePresentedError()

        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(panel.childWindows?.first)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        XCTAssertNotNil(model.presentedError)

        coordinator.togglePanel()

        let errorWindow = try XCTUnwrap(panel.childWindows?.first)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(errorWindow.isOpaque)
        XCTAssertTrue(panel.childWindows?.contains(errorWindow) == true)
        XCTAssertNil(errorWindow.attachedSheet)

        model.dismissPresentedError()
        coordinator.updatePresentedError()
    }
}
