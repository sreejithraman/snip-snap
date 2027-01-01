import XCTest
import SnipSnapCore
import AppKit
import SwiftUI
@testable import SnipSnap
@testable import SnipSnapPersistence

extension AppCoordinatorTests {
    @MainActor
    func testBackupImporterAcceptsOneFolderOrJSONFile() {
        let panel = BackupImportOpenPanel.makePanel()

        XCTAssertTrue(panel.canChooseFiles)
        XCTAssertTrue(panel.canChooseDirectories)
        XCTAssertFalse(panel.allowsMultipleSelection)
        XCTAssertTrue(panel.allowedContentTypes.contains(.folder))
        XCTAssertTrue(panel.allowedContentTypes.contains(.json))
    }

    @MainActor
    func testDialogRequestedDuringOpenPanelAppearsAfterPickerCloses() async throws {
        let defaultsName = "Snip SnapDeferredDialogTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        var panelCompletion: ((NSApplication.ModalResponse) -> Void)?
        let coordinator = AppCoordinator(
            model: AppModel(
                library: try JSONSnipLibrary(fileURL: storeURL()),
                defaults: defaults
            ),
            shortcutSettings: ShortcutSettings(defaults: defaults),
            isAccessibilityTrusted: { false },
            accessibilitySetupDefaults: isolatedDefaults(),
            beginFilePanel: { _, _, completion in panelCompletion = completion }
        )
        let parent = NSWindow()
        coordinator.attachPanelWindow(parent)
        parent.orderFront(nil)
        defer { parent.orderOut(nil) }
        let importer = StandaloneFileImporter.makePanel()
        coordinator.presentOpenPanel(importer) { _ in }
        coordinator.presentPanelDialog(id: .backupImport, title: "Import") {} content: {
            Text("Review backup")
        }

        XCTAssertNil(parent.childWindows?.first)

        panelCompletion?(.cancel)
        await Task.yield()

        XCTAssertNotNil(parent.childWindows?.first)
        XCTAssertEqual(parent.childWindows?.first?.isOpaque, false)
        coordinator.dismissPanelDialog(id: .backupImport)
    }

    @MainActor
    func testOpenPanelBlocksParentActionsAndClearsAfterCompletion() async throws {
        try skipUnlessCIForRealKeyWindow()
        let defaultsName = "Snip SnapOpenPanelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        // Exercise native key restoration without requiring app activation
        // permission for the XCTest host.
        let parent = SnipSnapPanel(
            contentRect: NSRect(origin: .zero, size: AppWindowDefaults.defaultSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        parent.becomesKeyOnlyIfNeeded = false
        let pickerFocusWindow = NSPanel(
            contentRect: NSRect(x: 20, y: 20, width: 200, height: 100),
            styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        pickerFocusWindow.becomesKeyOnlyIfNeeded = false
        defer {
            pickerFocusWindow.orderOut(nil)
            parent.orderOut(nil)
        }
        let importer = StandaloneFileImporter.makePanel()
        var panelCompletion: ((NSApplication.ModalResponse) -> Void)?
        var importedURLs: [URL]?
        var keyTransitions: [String] = []
        let importFinished = expectation(description: "File picker completion handled")
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults
        )
        model.setAppearance(.light)
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults),
            isAccessibilityTrusted: { false },
            accessibilitySetupDefaults: isolatedDefaults(),
            beginFilePanel: { panel, sheetParent, completion in
                XCTAssertTrue(panel === importer)
                XCTAssertTrue(sheetParent === parent)
                panelCompletion = completion
                pickerFocusWindow.makeKeyAndOrderFront(nil)
            }
        )
        coordinator.attachPanelWindow(parent)

        // Keep opening a hidden parent out of this picker-focus test, so the
        // parent's own key transition cannot race the simulated picker.
        parent.makeKeyAndOrderFront(nil)
        let pickerBecameKey = expectation(
            forNotification: NSWindow.didBecomeKeyNotification,
            object: pickerFocusWindow
        ) { _ in
            MainActor.assumeIsolated {
                keyTransitions.append("picker")
                return true
            }
        }
        XCTAssertTrue(coordinator.presentOpenPanel(importer) {
            importedURLs = $0
            importFinished.fulfill()
        })
        await fulfillment(of: [pickerBecameKey], timeout: 2)

        // Native key transitions are the contract; desktop focus may move again
        // before XCTest resumes or while AppKit delivers the notification.
        XCTAssertEqual(keyTransitions, ["picker"])
        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        XCTAssertFalse(parent.canBecomeKey)
        XCTAssertEqual(parent.alphaValue, 0.45, accuracy: 0.001)
        XCTAssertEqual(importer.appearance?.name, .aqua)
        XCTAssertNil(parent.childWindows?.first)
        XCTAssertFalse(parent.childWindows?.contains(importer) == true)
        XCTAssertFalse(coordinator.presentOpenPanel(NSOpenPanel()) { _ in })

        let parentRegainedKey = expectation(
            forNotification: NSWindow.didBecomeKeyNotification,
            object: parent
        ) { _ in
            MainActor.assumeIsolated {
                keyTransitions.append("parent")
                return true
            }
        }
        pickerFocusWindow.orderOut(nil)
        panelCompletion?(.cancel)
        await fulfillment(of: [parentRegainedKey, importFinished], timeout: 2)

        XCTAssertEqual(keyTransitions, ["picker", "parent"])
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        XCTAssertTrue(parent.canBecomeKey)
        XCTAssertEqual(parent.alphaValue, 1, accuracy: 0.001)
        XCTAssertNil(importedURLs)
    }

    @MainActor
    func testSavePanelUsesTheOwnedFilePanelFlow() async throws {
        let defaultsName = "Snip SnapSavePanelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let parent = NSWindow()
        let exporter = NSSavePanel()
        var panelCompletion: ((NSApplication.ModalResponse) -> Void)?
        var exportedURL: URL?
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults
        )
        model.setAppearance(.dark)
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: ShortcutSettings(defaults: defaults),
            isAccessibilityTrusted: { false },
            accessibilitySetupDefaults: isolatedDefaults(),
            beginFilePanel: { panel, sheetParent, completion in
                XCTAssertTrue(panel === exporter)
                XCTAssertTrue(sheetParent === parent)
                XCTAssertTrue(parent.isVisible)
                panelCompletion = completion
            }
        )
        coordinator.attachPanelWindow(parent)
        defer { parent.orderOut(nil) }

        XCTAssertTrue(coordinator.presentSavePanel(exporter) { exportedURL = $0 })
        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        XCTAssertEqual(parent.alphaValue, 0.45, accuracy: 0.001)
        XCTAssertEqual(exporter.appearance?.name, .darkAqua)

        panelCompletion?(.cancel)
        await Task.yield()

        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        XCTAssertEqual(parent.alphaValue, 1, accuracy: 0.001)
        XCTAssertNil(exportedURL)
    }

    @MainActor
    func testReusingPickerIgnoresCompletionFromPreviousPresentation() async throws {
        let parent = NSWindow()
        defer { parent.orderOut(nil) }
        let picker = NSOpenPanel()
        var completions: [(NSApplication.ModalResponse) -> Void] = []
        let coordinator = AppCoordinator(
            model: AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults()),
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { false },
            accessibilitySetupDefaults: isolatedDefaults(),
            beginFilePanel: { _, _, completion in completions.append(completion) }
        )
        coordinator.attachPanelWindow(parent)
        var firstCompletionCount = 0
        var secondCompletionCount = 0
        XCTAssertTrue(coordinator.presentOpenPanel(picker) { _ in
            firstCompletionCount += 1
            XCTAssertTrue(coordinator.presentOpenPanel(picker) { _ in secondCompletionCount += 1 })
        })
        completions[0](.cancel)
        await Task.yield()
        XCTAssertEqual(firstCompletionCount, 1)

        completions[0](.cancel)
        await Task.yield()

        XCTAssertTrue(coordinator.panelDialogs.isPresented)
        XCTAssertEqual(parent.alphaValue, 0.45, accuracy: 0.001)
        XCTAssertEqual(secondCompletionCount, 0)
        completions[1](.cancel)
        await Task.yield()
        XCTAssertEqual(secondCompletionCount, 1)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        XCTAssertEqual(parent.alphaValue, 1, accuracy: 0.001)
    }

    @MainActor
    func testHidingRetiresPickerBeforeCallbacksAndCleansUpReentrantRequests() async throws {
        let parent = SnipSnapPanel(
            contentRect: NSRect(origin: .zero, size: AppWindowDefaults.defaultSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        parent.alphaValue = 0.8
        defer { parent.orderOut(nil) }
        let picker = NSOpenPanel()
        var nativeCompletion: ((NSApplication.ModalResponse) -> Void)?
        var events: [String] = []
        var coordinator: AppCoordinator!
        coordinator = AppCoordinator(
            model: AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults()),
            shortcutSettings: ShortcutSettings(defaults: defaults()),
            isAccessibilityTrusted: { false },
            accessibilitySetupDefaults: isolatedDefaults(),
            beginFilePanel: { _, _, completion in nativeCompletion = completion },
            cancelFilePanel: { _ in
                XCTAssertEqual(parent.alphaValue, 0.8, accuracy: 0.001)
                XCTAssertTrue(parent.canBecomeKey)
                XCTAssertTrue(coordinator.panelDialogs.isPresented)
                XCTAssertFalse(coordinator.presentOpenPanel(NSOpenPanel()) { _ in })
                nativeCompletion?(.cancel)
                coordinator.presentPanelDialog(id: .recovery, title: "During cancel") {
                    events.append("cancel request dismissed")
                } content: { Text("Recovery") }
            }
        )
        coordinator.attachPanelWindow(parent)
        XCTAssertTrue(coordinator.presentOpenPanel(picker) { urls in
            XCTAssertNil(urls)
            events.append("picker completed")
            XCTAssertFalse(coordinator.presentOpenPanel(NSOpenPanel()) { _ in })
            coordinator.presentPanelDialog(id: .accessibility, title: "During completion") {
                events.append("completion request dismissed")
            } content: { Text("New list") }
        })
        coordinator.presentPanelDialog(id: .backupImport, title: "Already pending") {
            events.append("pending dismissed")
        } content: { Text("Import") }

        coordinator.hidePanel(restoringPreviousApplication: false)
        await Task.yield()

        XCTAssertEqual(events, [
            "picker completed", "pending dismissed", "cancel request dismissed",
            "completion request dismissed"
        ])
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        XCTAssertFalse(parent.isVisible)
        XCTAssertEqual(parent.alphaValue, 0.8, accuracy: 0.001)
        coordinator.togglePanel()
        XCTAssertTrue(parent.isVisible)
        XCTAssertNil(parent.childWindows?.first)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
    }

    @MainActor
    func testHidingPanelCancelsOwnedOpenPanel() throws {
        let defaultsName = "Snip SnapOpenPanelHideTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let parent = NSWindow()
        let importer = StandaloneFileImporter.makePanel()
        var didCancel = false
        var didComplete = false
        let coordinator = AppCoordinator(
            model: AppModel(
                library: try JSONSnipLibrary(fileURL: storeURL()),
                defaults: defaults
            ),
            shortcutSettings: ShortcutSettings(defaults: defaults),
            isAccessibilityTrusted: { false },
            accessibilitySetupDefaults: isolatedDefaults(),
            beginFilePanel: { _, _, _ in },
            cancelFilePanel: { panel in
                XCTAssertTrue(panel === importer)
                didCancel = true
            }
        )
        coordinator.attachPanelWindow(parent)
        parent.orderFront(nil)
        defer { parent.orderOut(nil) }
        coordinator.presentOpenPanel(importer) { urls in
            XCTAssertNil(urls)
            didComplete = true
        }

        coordinator.hidePanel(restoringPreviousApplication: false)

        XCTAssertTrue(didCancel)
        XCTAssertTrue(didComplete)
        XCTAssertFalse(coordinator.panelDialogs.isPresented)
        XCTAssertEqual(parent.alphaValue, 1, accuracy: 0.001)
        XCTAssertFalse(parent.isVisible)
    }
}
