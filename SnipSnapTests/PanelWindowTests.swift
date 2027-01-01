import XCTest
import SnipSnapCore
import AppKit
import SwiftUI
@testable import SnipSnap
@testable import SnipSnapPersistence

extension PanelTests {
    @MainActor
    func testPanelHostingViewDoesNotDriveTheResizableWindowSize() {
        let hostingView = PanelFileDropHostingView(
            rootView: EmptyView(),
            controller: PanelFileDropController(),
            dragSessionController: PanelDragSessionController()
        )

        XCTAssertTrue(hostingView.sizingOptions.isEmpty)
    }

    @MainActor
    func testFileDroppedOnTextInputReachesThePanel() throws {
        let controller = PanelFileDropController()
        let hostingView = PanelFileDropHostingView(
            rootView: PanelTextInputFileDropCatcher(isFocused: true)
                .frame(width: 200, height: 40)
                .background { PanelFileDropRegion(controller: controller, isEnabled: true) },
            controller: controller,
            dragSessionController: PanelDragSessionController()
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let editor = NSTextView(frame: hostingView.bounds)
        hostingView.addSubview(editor)
        XCTAssertNil(fileDropCatcher(in: hostingView))
        XCTAssertTrue(window.makeFirstResponder(editor))
        let catcher = try XCTUnwrap(fileDropCatcher(in: editor))
        // Text drags must pass to the editor below.
        XCTAssertEqual(catcher.registeredDraggedTypes, [.fileURL])

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        try Data("note".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([file as NSURL]))
        var received: [URL] = []
        let subscription = controller.fileDrops.sink { received += $0 }
        defer { subscription.cancel() }
        let drag = FileDragInfo(window: window, location: NSPoint(x: 100, y: 20), pasteboard: pasteboard)

        XCTAssertEqual(catcher.draggingEntered(drag), .copy)
        XCTAssertTrue(controller.isTargeted)
        XCTAssertTrue(catcher.performDragOperation(drag))
        XCTAssertEqual(received.map(\.standardizedFileURL), [file.standardizedFileURL])
        XCTAssertFalse(controller.isTargeted)

        window.makeFirstResponder(nil)
        XCTAssertNil(fileDropCatcher(in: editor))
    }

    @MainActor
    private func fileDropCatcher(in view: NSView) -> PanelTextInputFileDropCatcherView? {
        if let view = view as? PanelTextInputFileDropCatcherView { return view }
        return view.subviews.lazy.compactMap { self.fileDropCatcher(in: $0) }.first
    }

    @MainActor
    func testSnipSnapPanelWindowPolicy() {
        let panel = SnipSnapPanel.make(
            contentViewController: NSViewController(),
            frameAutosaveName: nil
        )

        XCTAssertFalse(panel.styleMask.contains(.resizable))
        XCTAssertFalse(panel.styleMask.contains(.titled))
        XCTAssertFalse(panel.styleMask.contains(.closable))
        XCTAssertFalse(panel.styleMask.contains(.fullSizeContentView))
        XCTAssertFalse(panel.styleMask.contains(.utilityWindow))
        // Explicit SwiftUI surfaces own window movement.
        XCTAssertFalse(panel.isMovableByWindowBackground)
        XCTAssertEqual(panel.level, .floating)
        XCTAssertFalse(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(panel.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertTrue(panel.collectionBehavior.contains(.transient))
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertFalse(panel.becomesKeyOnlyIfNeeded)
        XCTAssertTrue(panel.isExcludedFromWindowsMenu)
        XCTAssertEqual(panel.minSize, AppWindowDefaults.minimumSize)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertFalse(panel.isOpaque)
        XCTAssertFalse(panel.hasShadow)
    }

    @MainActor
    func testBackgroundLaunchPlacesThePanelOnlyOnTheRequestedDisplay() {
        XCTAssertNil(BackgroundPanelLaunch.requestedDisplayID(in: [:]))
        XCTAssertEqual(
            BackgroundPanelLaunch.requestedDisplayID(in: ["SNIP_SNAP_BACKGROUND_DISPLAY_ID": "7"]), 7
        )
        // A malformed ID still asks for the background, on no display, so nothing takes focus.
        XCTAssertEqual(
            BackgroundPanelLaunch.requestedDisplayID(in: ["SNIP_SNAP_BACKGROUND_DISPLAY_ID": "main"]),
            kCGNullDirectDisplay
        )

        let frames: [CGDirectDisplayID: CGRect] = [
            2: CGRect(x: 0, y: 0, width: 2048, height: 2304),
            7: CGRect(x: 2048, y: 100, width: 1600, height: 900)
        ]
        let size = CGSize(width: 430, height: 500)
        XCTAssertEqual(
            BackgroundPanelLaunch.panelFrame(size: size, displayID: 7, visibleFrames: frames),
            CGRect(x: 2633, y: 300, width: 430, height: 500)
        )
        XCTAssertNil(BackgroundPanelLaunch.panelFrame(size: size, displayID: 9, visibleFrames: frames))
    }

    @MainActor
    func testQuittingABackgroundLaunchKeepsTheSavedPanelPosition() throws {
        for isBackgroundLaunch in [false, true] {
            let autosaveName = NSWindow.FrameAutosaveName("PanelWindowTests-\(UUID().uuidString)")
            defer { NSWindow.removeFrame(usingName: autosaveName) }
            let suite = "PanelWindowTests-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let storeURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: storeURL) }
            let coordinator = AppCoordinator(
                model: AppModel(
                    library: try JSONSnipLibrary(fileURL: storeURL.appendingPathComponent("items.json")),
                    defaults: defaults
                ),
                shortcutSettings: ShortcutSettings(defaults: defaults),
                isAccessibilityTrusted: { true },
                accessibilitySetupDefaults: defaults,
                floatingPanels: FloatingPanelPlacement(isBackgroundLaunch: isBackgroundLaunch) { nil }
            )
            let panel = SnipSnapPanel.make(contentViewController: NSViewController(), frameAutosaveName: nil)
            coordinator.attachPanelWindow(panel)

            coordinator.savePanelWindowFrame(using: autosaveName)

            XCTAssertEqual(
                UserDefaults.standard.string(forKey: "NSWindow Frame \(autosaveName)") == nil, isBackgroundLaunch
            )
        }
    }

    @MainActor
    func testBackgroundSequencePanelStaysOnItsDisplayWithoutAShortcut() throws {
        let suite = "PanelWindowTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var bounds: CGRect? = CGRect(x: 20_000, y: 100, width: 1600, height: 900)
        let settings = ShortcutSettings(defaults: defaults)
        XCTAssertTrue(ClipboardSequencePanel.canUseShortcut(in: settings))
        let panel = ClipboardSequencePanel(
            settings: settings, placement: FloatingPanelPlacement(isBackgroundLaunch: true) { bounds }
        )
        defer { panel.close() }

        panel.show(completed: 1, total: 3, destination: nil, advance: {}, cancel: {})
        XCTAssertNil(panel.shortcut)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame.origin, CGPoint(x: 20_605, y: 136))

        bounds = nil
        panel.show(completed: 2, total: 3, destination: nil, advance: {}, cancel: {})
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testBackgroundCaptureFeedbackStaysOnItsDisplay() throws {
        var bounds: CGRect? = CGRect(x: 20_000, y: 100, width: 1600, height: 900)
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        let hud = CaptureHUDController(placement: FloatingPanelPlacement(isBackgroundLaunch: true) { bounds })
        hud.show(message: "Saved", symbol: "scissors")
        let panel = try XCTUnwrap(NSApp.windows.first { !existing.contains(ObjectIdentifier($0)) })
        defer { panel.orderOut(nil) }
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame.midX, 20_800)
        XCTAssertEqual(panel.frame.minY, 136)

        bounds = nil
        hud.show(message: "Saved", symbol: "scissors")
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor
    func testSnipSnapPanelKeepsModalWindowEligibleForKeyboardFocus() {
        let panel = SnipSnapPanel.make(
            contentViewController: NSViewController(),
            frameAutosaveName: nil
        )
        let dialog = NSWindow()

        panel.setPresentedModalWindow(dialog)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertTrue(dialog.canBecomeKey)

        panel.setPresentedModalWindow(nil)
        XCTAssertTrue(panel.canBecomeKey)
    }

    @MainActor
    func testSnipSnapPanelRestoresItsSavedSizeAndPosition() {
        let autosaveName = NSWindow.FrameAutosaveName("PanelTests-\(UUID().uuidString)")
        defer { NSWindow.removeFrame(usingName: autosaveName) }
        let savedFrame = NSRect(x: 180, y: 220, width: 510, height: 740)
        let firstPanel = SnipSnapPanel.make(
            contentViewController: NSViewController(),
            frameAutosaveName: autosaveName
        )
        firstPanel.setFrame(savedFrame, display: false)
        firstPanel.saveFrame(usingName: autosaveName)
        firstPanel.setFrameAutosaveName("")

        let restoredPanel = SnipSnapPanel.make(
            contentViewController: NSViewController(),
            frameAutosaveName: autosaveName
        )

        XCTAssertTrue(restoredPanel.restoredSavedFrame)
        XCTAssertEqual(restoredPanel.frame, savedFrame)
        XCTAssertEqual(restoredPanel.frameAutosaveName, autosaveName)
    }

    /// Saves `frame` as an earlier launch would, upgrades it, then opens the panel on the result.
    @MainActor
    private func launchPanel(
        savedAs frame: CGRect?, named name: NSWindow.FrameAutosaveName, defaults: UserDefaults, isRightToLeft: Bool = false
    ) -> SnipSnapPanel {
        if let frame {
            NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true).saveFrame(usingName: name)
        }
        PanelRailFrameUpgrade.run(frameAutosaveName: name, isRightToLeft: isRightToLeft, defaults: defaults)
        let content = NSHostingController(rootView: Color.clear.frame(
            minWidth: AppWindowDefaults.minimumContentSize.width + AppWindowDefaults.effectGutter * 2,
            minHeight: AppWindowDefaults.minimumContentSize.height + AppWindowDefaults.effectGutter * 2
        ))
        let panel = SnipSnapPanel.make(contentViewController: content, frameAutosaveName: name)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.setFrameAutosaveName("")
        return panel
    }

    @MainActor
    func testUpgradeWidensASavedBarFrameOnceAndKeepsThePageInPlace() throws {
        let visible = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        // The smallest and a larger size from before the rail.
        for size in [CGSize(width: 388, height: 468), CGSize(width: 460, height: 540)] {
            for isRightToLeft in [false, true] {
                let name = NSWindow.FrameAutosaveName("PanelTests-\(UUID().uuidString)")
                defer { NSWindow.removeFrame(usingName: name) }
                let defaults = isolatedDefaults()
                let bar = CGRect(origin: CGPoint(x: visible.minX + 200, y: visible.minY + 100), size: size)

                let upgraded = launchPanel(
                    savedAs: bar, named: name, defaults: defaults, isRightToLeft: isRightToLeft
                ).frame
                XCTAssertEqual(upgraded.width, bar.width + 48)
                XCTAssertEqual(upgraded.height, bar.height)
                XCTAssertEqual(upgraded.minY, bar.minY)
                XCTAssertEqual(isRightToLeft ? upgraded.minX : upgraded.maxX, isRightToLeft ? bar.minX : bar.maxX)

                for _ in 0..<2 {
                    let relaunched = launchPanel(
                        savedAs: nil, named: name, defaults: defaults, isRightToLeft: isRightToLeft
                    )
                    XCTAssertEqual(relaunched.frame, upgraded)
                }
            }
        }
    }

    @MainActor
    func testFreshInstallOpensAtTheDefaultSizeAndNeverWidensLater() {
        let name = NSWindow.FrameAutosaveName("PanelTests-\(UUID().uuidString)")
        defer { NSWindow.removeFrame(usingName: name) }
        let defaults = isolatedDefaults()

        let first = launchPanel(savedAs: nil, named: name, defaults: defaults)
        XCTAssertFalse(first.restoredSavedFrame)
        XCTAssertEqual(first.frame.size, AppWindowDefaults.defaultSize)
        XCTAssertEqual(AppWindowDefaults.defaultSize.width, 478)
        XCTAssertEqual(AppWindowDefaults.minimumSize.width, 436)

        first.saveFrame(usingName: name)
        // macOS lifts a restored panel clear of the Dock, so only its size has to match.
        XCTAssertEqual(launchPanel(savedAs: nil, named: name, defaults: defaults).frame.size, first.frame.size)
    }

    @MainActor
    func testUpgradeLeavesAFrameTheDevRailAlreadyWidened() throws {
        let visible = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        let frame = CGRect(x: visible.minX + 200, y: visible.minY + 100, width: 500, height: 540)
        // Zero means the Dev build last showed the bar, so its frame has no room for the rail.
        for (appliedWidth, expectedWidth) in [(48.0, 500.0), (0.0, 548.0)] {
            let name = NSWindow.FrameAutosaveName("PanelTests-\(UUID().uuidString)")
            defer { NSWindow.removeFrame(usingName: name) }
            let defaults = isolatedDefaults()
            defaults.set(appliedWidth, forKey: PanelRailFrameUpgrade.prototypeWidthKey)

            let panel = launchPanel(savedAs: frame, named: name, defaults: defaults)
            XCTAssertEqual(panel.frame.width, expectedWidth)
            XCTAssertEqual(panel.frame.maxX, frame.maxX)
            XCTAssertEqual(launchPanel(savedAs: nil, named: name, defaults: defaults).frame, panel.frame)
        }
    }

    @MainActor
    func testUpgradeKeepsTheWidenedPanelOnItsScreen() {
        let screen = CGRect(x: 1000, y: 0, width: 1440, height: 900)
        func widened(_ x: CGFloat, width: CGFloat = 430, rightToLeft: Bool = false) -> CGRect {
            PanelRailFrameUpgrade.widened(
                CGRect(x: x, y: 50, width: width, height: 500), visibleFrame: screen, isRightToLeft: rightToLeft
            )
        }
        // The glass touches the screen's edge when the window's gutter hangs off it.
        XCTAssertEqual(widened(976), CGRect(x: 976, y: 50, width: 478, height: 500))
        XCTAssertEqual(widened(1000), CGRect(x: 976, y: 50, width: 478, height: 500))
        XCTAssertEqual(widened(2034), CGRect(x: 1986, y: 50, width: 478, height: 500))
        XCTAssertEqual(widened(2034, rightToLeft: true), CGRect(x: 1986, y: 50, width: 478, height: 500))
        XCTAssertEqual(widened(976, rightToLeft: true), CGRect(x: 976, y: 50, width: 478, height: 500))
        // A panel already as wide as the screen has nowhere to grow.
        for rightToLeft in [false, true] {
            XCTAssertEqual(
                widened(976, width: 1488, rightToLeft: rightToLeft), CGRect(x: 976, y: 50, width: 1488, height: 500)
            )
        }
    }

    @MainActor
    func testSnipSnapPanelKeepsTheDefaultSizeWhenThereIsNoSavedFrame() {
        let autosaveName = NSWindow.FrameAutosaveName("PanelTests-\(UUID().uuidString)")
        defer { NSWindow.removeFrame(usingName: autosaveName) }
        let contentViewController = NSHostingController(
            rootView: EmptyView()
                .frame(
                    minWidth: AppWindowDefaults.minimumContentSize.width,
                    minHeight: AppWindowDefaults.minimumContentSize.height
                )
        )

        let panel = SnipSnapPanel.make(
            contentViewController: contentViewController,
            frameAutosaveName: autosaveName
        )

        XCTAssertFalse(panel.restoredSavedFrame)
        XCTAssertEqual(panel.frame.size, AppWindowDefaults.defaultSize)
    }

    @MainActor
    func testSnipSnapPanelKeepsTrafficLightsHiddenAfterContentLayout() {
        let contentViewController = NSHostingController(
            rootView: List { Text("Item") }
        )
        let panel = SnipSnapPanel.make(
            contentViewController: contentViewController,
            frameAutosaveName: nil
        )
        panel.makeKeyAndOrderFront(nil)
        defer { panel.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))

        XCTAssertNil(panel.standardWindowButton(.closeButton))
        XCTAssertNil(panel.standardWindowButton(.miniaturizeButton))
        XCTAssertNil(panel.standardWindowButton(.zoomButton))
    }

    @MainActor
    func testPanelContentTracksResize() {
        let contentViewController = NSViewController()
        let panel = SnipSnapPanel.make(
            contentViewController: contentViewController,
            frameAutosaveName: nil
        )
        let resized = NSSize(width: 480, height: 700)

        panel.setContentSize(resized)
        panel.contentView?.layoutSubtreeIfNeeded()

        XCTAssertEqual(panel.contentView?.bounds.size, resized)
        XCTAssertEqual(contentViewController.view.frame.size, resized)
        XCTAssertTrue(panel.contentViewController === contentViewController)
    }

    @MainActor
    private func makeResizeView() -> (window: NSWindow, view: PanelResizeView) {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 300, height: 400),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let view = PanelResizeView(
            frame: window.contentView?.bounds ?? .zero,
            screenMouseLocation: { [unowned window] event in
                window.convertPoint(
                    toScreen: event?.locationInWindow ?? CGPoint(x: 150, y: 200)
                )
            }
        )
        window.contentView = view
        return (window, view)
    }

    func testVisiblePaneResizeHitTestingCoversEveryEdgeAndCorner() {
        let bounds = CGRect(x: 0, y: 0, width: 300, height: 400)

        XCTAssertEqual(PanelResizeHitTesting.edges(at: CGPoint(x: 2, y: 200), in: bounds), .left)
        XCTAssertEqual(PanelResizeHitTesting.edges(at: CGPoint(x: 298, y: 200), in: bounds), .right)
        XCTAssertEqual(PanelResizeHitTesting.edges(at: CGPoint(x: 150, y: 2), in: bounds), .bottom)
        XCTAssertEqual(PanelResizeHitTesting.edges(at: CGPoint(x: 150, y: 398), in: bounds), .top)
        XCTAssertEqual(PanelResizeHitTesting.edges(at: CGPoint(x: 8, y: 8), in: bounds), [.left, .bottom])
        XCTAssertEqual(PanelResizeHitTesting.edges(at: CGPoint(x: 292, y: 8), in: bounds), [.right, .bottom])
        XCTAssertEqual(PanelResizeHitTesting.edges(at: CGPoint(x: 8, y: 392), in: bounds), [.left, .top])
        XCTAssertEqual(PanelResizeHitTesting.edges(at: CGPoint(x: 292, y: 392), in: bounds), [.right, .top])
        XCTAssertTrue(PanelResizeHitTesting.edges(at: CGPoint(x: 150, y: 200), in: bounds).isEmpty)
    }

    func testVisiblePaneResizeRimStaysCloseToTheGlassEdge() {
        let bounds = CGRect(x: 0, y: 0, width: 300, height: 400)

        XCTAssertEqual(
            PanelResizeHitTesting.edges(at: CGPoint(x: 4, y: 200), in: bounds),
            .left
        )
        XCTAssertTrue(
            PanelResizeHitTesting.edges(at: CGPoint(x: 6, y: 200), in: bounds).isEmpty
        )
        XCTAssertTrue(
            PanelResizeHitTesting.edges(at: CGPoint(x: -1, y: 200), in: bounds).isEmpty
        )
    }

    func testRestrictedResizeSurfaceIgnoresOtherEdges() {
        let bounds = CGRect(x: 0, y: 0, width: 40, height: 200)

        XCTAssertEqual(PanelResizeHitTesting.edges(at: CGPoint(x: 2, y: 100), in: bounds, allowed: .left), .left)
        XCTAssertTrue(PanelResizeHitTesting.edges(at: CGPoint(x: 38, y: 100), in: bounds, allowed: .left).isEmpty)
        XCTAssertTrue(PanelResizeHitTesting.edges(at: CGPoint(x: 20, y: 2), in: bounds, allowed: .left).isEmpty)
        XCTAssertTrue(PanelResizeHitTesting.edges(at: CGPoint(x: 2, y: 2), in: bounds, allowed: .left).isEmpty)
    }

    func testVisiblePaneResizeTrackingRegionsCoverTheRimWithoutOverlap() {
        let bounds = CGRect(x: 0, y: 0, width: 300, height: 400)
        let regions = PanelResizeHitTesting.regions(in: bounds)

        XCTAssertEqual(regions.count, 8)
        for (index, region) in regions.enumerated() {
            XCTAssertFalse(region.rect.isEmpty)
            XCTAssertFalse(region.edges.isEmpty)
            for other in regions.dropFirst(index + 1) {
                XCTAssertTrue(
                    region.rect.intersection(other.rect).isEmpty,
                    "Resize cursor regions must not compete for the same point"
                )
            }
        }
    }

    func testVisiblePaneResizeKeepsOppositeEdgesAnchored() {
        let frame = CGRect(x: 100, y: 200, width: 400, height: 500)
        let limits = CGSize(width: 200, height: 250)
        let maximum = CGSize(width: 900, height: 900)

        let leftBottom = PanelResizeGeometry.frame(
            from: frame,
            dragDelta: CGPoint(x: -40, y: -30),
            edges: [.left, .bottom],
            minimumSize: limits,
            maximumSize: maximum
        )
        XCTAssertEqual(leftBottom, CGRect(x: 60, y: 170, width: 440, height: 530))

        let rightTop = PanelResizeGeometry.frame(
            from: frame,
            dragDelta: CGPoint(x: 50, y: 60),
            edges: [.right, .top],
            minimumSize: limits,
            maximumSize: maximum
        )
        XCTAssertEqual(rightTop, CGRect(x: 100, y: 200, width: 450, height: 560))
    }

    func testVisiblePaneResizeClampsAtMinimumSize() {
        let frame = CGRect(x: 100, y: 200, width: 400, height: 500)
        let resized = PanelResizeGeometry.frame(
            from: frame,
            dragDelta: CGPoint(x: 350, y: 400),
            edges: [.left, .bottom],
            minimumSize: CGSize(width: 300, height: 350),
            maximumSize: CGSize(width: 900, height: 900)
        )

        XCTAssertEqual(resized, CGRect(x: 200, y: 350, width: 300, height: 350))
    }

    func testVisiblePaneResizeClampsAtMaximumSize() {
        let frame = CGRect(x: 100, y: 200, width: 400, height: 500)
        let resized = PanelResizeGeometry.frame(
            from: frame,
            dragDelta: CGPoint(x: 900, y: 900),
            edges: [.right, .top],
            minimumSize: CGSize(width: 300, height: 350),
            maximumSize: CGSize(width: 600, height: 650)
        )

        XCTAssertEqual(resized, CGRect(x: 100, y: 200, width: 600, height: 650))
    }

    @MainActor
    func testVisiblePaneResizeViewTakesOnlyPerimeterInput() {
        let view = PanelResizeView(
            frame: CGRect(x: 0, y: 0, width: 300, height: 400)
        )

        XCTAssertNil(view.hitTest(CGPoint(x: 150, y: 200)))
        XCTAssertTrue(view.hitTest(CGPoint(x: 2, y: 200)) === view)
        XCTAssertTrue(view.hitTest(CGPoint(x: 292, y: 392)) === view)
    }

    @MainActor
    func testVisiblePaneResizeTracksHoverWhileTheAppIsInactive() throws {
        let (_, view) = makeResizeView()

        view.updateTrackingAreas()
        let resizeAreas = view.trackingAreas.filter {
            $0.options.contains(.mouseEnteredAndExited)
        }
        let leftArea = try leftEdgeArea(in: resizeAreas)

        XCTAssertEqual(resizeAreas.count, 8)
        XCTAssertTrue(resizeAreas.allSatisfy {
            $0.options.contains(.activeAlways)
        })

        NSCursor.arrow.set()
        view.mouseEntered(with: PanelResizeTrackingEvent(trackingArea: leftArea))

        XCTAssertEqual(
            NSCursor.current.image.tiffRepresentation,
            NSCursor.frameResize(position: .left, directions: .all)
                .image.tiffRepresentation
        )
    }

    @MainActor
    func testVisiblePaneResizeRefreshesHoverWhenTrackingAreasChange() throws {
        let (_, view) = makeResizeView()
        view.updateTrackingAreas()
        let leftArea = try leftEdgeArea(in: view.trackingAreas)
        view.mouseEntered(with: PanelResizeTrackingEvent(trackingArea: leftArea))

        view.updateTrackingAreas()

        XCTAssertEqual(
            NSCursor.current.image.tiffRepresentation,
            NSCursor.arrow.image.tiffRepresentation
        )
    }

    @MainActor
    func testVisiblePaneResizeDoesNotClaimCursorOnAnUnrelatedTrackingUpdate() {
        let (_, view) = makeResizeView()
        NSCursor.iBeam.set()

        view.updateTrackingAreas()

        XCTAssertEqual(
            NSCursor.current.image.tiffRepresentation,
            NSCursor.iBeam.image.tiffRepresentation
        )
    }

    @MainActor
    func testVisiblePaneResizeViewKeepsDirectionalCursorForActiveDrag() throws {
        let (window, view) = makeResizeView()
        let edgeEvent = try mouseEvent(.leftMouseDown, at: CGPoint(x: 2, y: 200), in: window)
        let dragEvent = try mouseEvent(.leftMouseDragged, at: CGPoint(x: 20, y: 200), in: window)
        let upEvent = try mouseEvent(.leftMouseUp, at: CGPoint(x: 20, y: 200), in: window)

        view.mouseDown(with: edgeEvent)
        XCTAssertFalse(window.areCursorRectsEnabled)
        NSCursor.arrow.set()
        view.mouseDragged(with: dragEvent)

        XCTAssertEqual(
            NSCursor.current.image.tiffRepresentation,
            NSCursor.frameResize(position: .left, directions: .all)
                .image.tiffRepresentation
        )

        view.mouseUp(with: upEvent)
        XCTAssertTrue(window.areCursorRectsEnabled)
    }

    @MainActor
    func testVisiblePaneResizeViewChangesTheWindowFrameDuringDrag() throws {
        let (window, view) = makeResizeView()
        let downEvent = try mouseEvent(
            .leftMouseDown,
            at: CGPoint(x: 298, y: 200),
            in: window
        )
        let dragEvent = try mouseEvent(
            .leftMouseDragged,
            at: CGPoint(x: 318, y: 200),
            in: window
        )
        let upEvent = try mouseEvent(
            .leftMouseUp,
            at: CGPoint(x: 318, y: 200),
            in: window
        )

        view.mouseDown(with: downEvent)
        view.mouseDragged(with: dragEvent)
        view.mouseUp(with: upEvent)

        XCTAssertEqual(window.frame.width, 320)
    }

    @MainActor
    func testVisiblePaneResizeClearsStaleHoverAfterDraggingAwayFromTheEdge() throws {
        let (window, view) = makeResizeView()
        view.updateTrackingAreas()
        let leftArea = try leftEdgeArea(in: view.trackingAreas)
        let downEvent = try mouseEvent(
            .leftMouseDown,
            at: CGPoint(x: 2, y: 200),
            in: window
        )
        let dragEvent = try mouseEvent(
            .leftMouseDragged,
            at: CGPoint(x: 20, y: 200),
            in: window
        )
        let upEvent = try mouseEvent(
            .leftMouseUp,
            at: CGPoint(x: 100, y: 200),
            in: window
        )

        view.mouseEntered(with: PanelResizeTrackingEvent(trackingArea: leftArea))
        view.mouseDown(with: downEvent)
        view.mouseDragged(with: dragEvent)
        view.mouseUp(with: upEvent)

        XCTAssertEqual(
            NSCursor.current.image.tiffRepresentation,
            NSCursor.arrow.image.tiffRepresentation
        )
    }

    @MainActor
    func testVisiblePaneResizeRefreshesHoverWhenEscapeCancelsTheDrag() throws {
        let (window, view) = makeResizeView()
        view.updateTrackingAreas()
        let leftArea = try leftEdgeArea(in: view.trackingAreas)
        let downEvent = try mouseEvent(
            .leftMouseDown,
            at: CGPoint(x: 2, y: 200),
            in: window
        )
        let dragEvent = try mouseEvent(
            .leftMouseDragged,
            at: CGPoint(x: 20, y: 200),
            in: window
        )

        view.mouseEntered(with: PanelResizeTrackingEvent(trackingArea: leftArea))
        view.mouseDown(with: downEvent)
        view.mouseDragged(with: dragEvent)
        view.cancelOperation(nil)

        XCTAssertEqual(
            NSCursor.current.image.tiffRepresentation,
            NSCursor.arrow.image.tiffRepresentation
        )
    }

    @MainActor
    func testVisiblePaneResizeForwardsEscapeWhenNoDragIsActive() {
        let view = PanelResizeView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        let responder = PanelResizeCancelResponder()
        view.nextResponder = responder

        view.cancelOperation(nil)

        XCTAssertTrue(responder.didCancel)
    }

    @MainActor
    func testVisiblePaneResizeRestoresCursorManagementWhenRemovedDuringDrag() throws {
        let (window, view) = makeResizeView()
        let edgeEvent = try mouseEvent(.leftMouseDown, at: CGPoint(x: 2, y: 200), in: window)

        view.mouseDown(with: edgeEvent)
        XCTAssertFalse(window.areCursorRectsEnabled)

        view.removeFromSuperview()

        XCTAssertTrue(window.areCursorRectsEnabled)
    }

    /// The tracking area that resizes from the left edge.
    @MainActor
    private func leftEdgeArea(in areas: [NSTrackingArea]) throws -> NSTrackingArea {
        try XCTUnwrap(
            areas.first { area in
                (area.userInfo?[PanelResizeView.trackingEdgesKey] as? Int)
                    == PanelResizeEdges.left.rawValue
            }
        )
    }
}

private final class PanelResizeTrackingEvent: NSEvent {
    private let generatingTrackingArea: NSTrackingArea

    override var trackingArea: NSTrackingArea? { generatingTrackingArea }

    init(trackingArea: NSTrackingArea) {
        generatingTrackingArea = trackingArea
        super.init()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class PanelResizeCancelResponder: NSResponder {
    private(set) var didCancel = false

    override func cancelOperation(_ sender: Any?) {
        didCancel = true
    }
}

@MainActor
private final class FileDragInfo: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingLocation: NSPoint
    let draggingPasteboard: NSPasteboard
    let draggingSourceOperationMask: NSDragOperation = .copy
    let draggedImageLocation = NSPoint.zero
    let draggedImage: NSImage? = nil
    let draggingSource: Any? = nil
    let draggingSequenceNumber = 1
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight = NSSpringLoadingHighlight.none

    init(window: NSWindow, location: NSPoint, pasteboard: NSPasteboard) {
        draggingDestinationWindow = window
        draggingLocation = location
        draggingPasteboard = pasteboard
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
    func resetSpringLoading() {}
}
