import XCTest
import SnipSnapCore
import AppKit
import SwiftUI
@testable import SnipSnap
@testable import SnipSnapPersistence

extension PanelTests {
    @MainActor
    func testLongComposerInsertionDoesNotGrowThePanelPastFiveLines() throws {
        let defaultsName = "Snip SnapLongComposerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        addTeardownBlock { defaults.removePersistentDomain(forName: defaultsName) }
        let pasteboard = NSPasteboard(
            name: .init("world.sree.snipsnap.long-composer-tests.\(UUID().uuidString)")
        )
        addTeardownBlock { pasteboard.releaseGlobally() }
        let clipboardURL = try storeURL()
            .deletingLastPathComponent()
            .appendingPathComponent("clipboard.json")
        let history = ClipboardHistory(
            pasteboard: pasteboard,
            defaults: defaults,
            storeURL: clipboardURL
        )
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults,
            clipboardHistory: history
        )
        let settings = ShortcutSettings(defaults: defaults)
        let coordinator = AppCoordinator(
            model: model,
            shortcutSettings: settings,
            isAccessibilityTrusted: { true },
            accessibilitySetupDefaults: isolatedDefaults()
        )
        let fileDropController = PanelFileDropController()
        let dragSessionController = PanelDragSessionController()
        let rootView = ContentView(
            coordinator: coordinator,
            fileDropController: fileDropController,
            dragSessionController: dragSessionController
        )
        .environmentObject(model)
        .environmentObject(settings)
        let hostingView = PanelFileDropHostingView(
            rootView: rootView,
            controller: fileDropController,
            dragSessionController: dragSessionController
        )
        let contentViewController = NSViewController()
        contentViewController.view = hostingView
        let panel = SnipSnapPanel.make(
            contentViewController: contentViewController,
            frameAutosaveName: nil
        )
        coordinator.attachPanelWindow(panel)
        panel.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let baselineHeight = panel.frame.height
        let textField = try XCTUnwrap(
            findTextField(in: hostingView, placeholder: "Add to Inbox…")
        )
        XCTAssertLessThanOrEqual(
            textField.frame.height,
            PanelControlMetrics.compactComposerHeight
        )
        XCTAssertTrue(panel.makeFirstResponder(textField))
        let fieldEditor = try XCTUnwrap(panel.firstResponder as? NSTextView)
        let longText = (0..<20).map { "line \($0)" }.joined(separator: "\n")
        XCTAssertLessThan(longText.count, LargePastedText.attachmentCharacterLimit)

        fieldEditor.insertText(longText, replacementRange: fieldEditor.selectedRange())
        // Wait for the composer to grow, then for any panel growth it causes.
        let grewDeadline = Date().addingTimeInterval(2)
        while textField.frame.height <= PanelControlMetrics.compactComposerHeight, Date() < grewDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertGreaterThan(textField.frame.height, PanelControlMetrics.compactComposerHeight)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        XCTAssertEqual(fieldEditor.string, longText)
        XCTAssertEqual(textField.stringValue, longText)
        XCTAssertLessThanOrEqual(panel.frame.height, baselineHeight + 160)
        XCTAssertLessThanOrEqual(
            textField.frame.height,
            PanelComposerMetrics.maximumTextInputHeight
        )
        let textContainer = try XCTUnwrap(fieldEditor.textContainer)
        let layoutManager = try XCTUnwrap(fieldEditor.layoutManager)
        layoutManager.ensureLayout(for: textContainer)
        XCTAssertGreaterThan(
            layoutManager.usedRect(for: textContainer).height,
            textField.frame.height
        )
        panel.makeFirstResponder(nil)
        panel.orderOut(nil)
        processLifetimePanelSearchWindows.append(panel)
    }

    func testComposerGeometryIgnoresDuplicateAndSubpixelReports() {
        XCTAssertFalse(
            PanelGeometryChange.shouldApply(current: 56, proposed: 56)
        )
        XCTAssertFalse(
            PanelGeometryChange.shouldApply(current: 56, proposed: 56.25)
        )
        XCTAssertTrue(
            PanelGeometryChange.shouldApply(current: 56, proposed: 56.5)
        )
    }

    func testComposerHeightRejectsRunawayLayoutMeasurements() {
        XCTAssertEqual(
            PanelComposerLayout.clampedEntryHeight(.infinity),
            PanelControlMetrics.inlineEntryBaseHeight
        )
        XCTAssertEqual(
            PanelComposerLayout.clampedEntryHeight(5_612),
            PanelComposerMetrics.maximumInlineEntryHeight
        )
    }

    func testComposerHeightCacheRetainsAHiddenListHeightForActivation() {
        let first = UUID()
        let second = UUID()
        var heights: [UUID: CGFloat] = [:]

        XCTAssertTrue(
            PanelComposerHeightCache.update(
                96,
                for: second,
                in: &heights
            )
        )

        XCTAssertEqual(
            PanelComposerHeightCache.height(for: first, in: heights),
            PanelControlMetrics.inlineEntryBaseHeight
        )
        XCTAssertEqual(PanelComposerHeightCache.height(for: second, in: heights), 96)
    }

    @MainActor
    func testCompactPanelTextInputCentersItsRenderedGlyphLine() throws {
        let input = PanelMultilineTextInput(
            "Add to Inbox…",
            text: .constant("sfafd"),
            lineRange: 1...5,
            isFocused: true,
            onFocusChange: { _ in },
            onSubmit: {}
        )
        let window = NSWindow(
            contentRect: CGRect(
                x: 0,
                y: 0,
                width: 320,
                height: PanelControlMetrics.compactComposerHeight
            ),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let hostingView = NSHostingView(rootView: input)
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()

        let textField = try XCTUnwrap(findTextField(in: hostingView))
        let cell = try XCTUnwrap(textField.cell)
        let textBounds = cell.titleRect(forBounds: textField.bounds)
        let textBoundsInInput = textField.convert(textBounds, to: hostingView)

        XCTAssertEqual(
            textBoundsInInput.midY,
            hostingView.bounds.midY,
            accuracy: 0.5,
            "Rendered text bounds: \(textBoundsInInput); input bounds: \(hostingView.bounds)"
        )
    }
}
