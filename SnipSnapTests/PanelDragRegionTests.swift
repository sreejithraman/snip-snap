import XCTest
import SnipSnapCore
import AppKit
import SwiftUI
@testable import SnipSnap
@testable import SnipSnapPersistence

extension PanelTests {
    @MainActor
    func testSnipDragDoesNotRunAlongsideAnotherDragGesture() throws {
        let controller = PanelDragSessionController()
        let hostView = NSView()
        controller.attach(to: hostView)
        let snipPan = try XCTUnwrap(
            hostView.gestureRecognizers.first { $0 is NSPanGestureRecognizer }
        )
        let otherDrag = NSPanGestureRecognizer()

        XCTAssertFalse(
            controller.gestureRecognizer(
                snipPan,
                shouldRecognizeSimultaneouslyWith: otherDrag
            )
        )
        XCTAssertTrue(snipPan.canPrevent(otherDrag))
        XCTAssertFalse(snipPan.canBePrevented(by: otherDrag))
    }

    @MainActor
    func testRemovingMatchingDragRegionClearsPendingSession() throws {
        let window = borderlessWindow()
        let host = try XCTUnwrap(window.contentView)
        let controller = PanelDragSessionController()
        controller.attach(to: host)
        let id = UUID()
        let row = snipDragRegionView(
            controller: controller,
            id: id,
            text: "Pending"
        )
        row.frame = NSRect(x: 20, y: 20, width: 200, height: 60)
        host.addSubview(row)
        let recognizer = try XCTUnwrap(
            host.gestureRecognizers.first { $0 is NSPanGestureRecognizer }
        )
        let event = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 50, y: 50),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )

        XCTAssertTrue(
            controller.gestureRecognizer(
                recognizer,
                shouldAttemptToRecognizeWith: event
            )
        )
        XCTAssertTrue(controller.hasPendingRegionForTesting)

        row.removeFromController()

        XCTAssertFalse(controller.hasPendingRegionForTesting)
    }

    @MainActor
    func testClippedDragRegionCannotStartOutsideItsVisibleRect() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let host = try XCTUnwrap(window.contentView)
        let clipView = NSClipView(frame: host.bounds)
        let documentView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let controller = PanelDragSessionController()
        let row = snipDragRegionView(
            controller: controller,
            id: UUID(),
            text: "Clipped"
        )
        row.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        documentView.addSubview(row)
        clipView.documentView = documentView
        host.addSubview(clipView)

        XCTAssertNotNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 50)))
        XCTAssertNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 150)))
    }

    @MainActor
    func testStickyHeaderBlocksTheSnipHiddenBelowIt() throws {
        let window = borderlessWindow()
        let host = try XCTUnwrap(window.contentView)
        let controller = PanelDragSessionController()
        let snipView = snipDragRegionView(
            controller: controller,
            id: UUID(),
            text: "Hidden snip"
        )
        snipView.frame = NSRect(x: 0, y: 180, width: 300, height: 100)
        let headerView = PanelDragBlockingRegionView(controller: controller)
        headerView.frame = NSRect(x: 0, y: 240, width: 300, height: 40)
        host.addSubview(snipView)
        host.addSubview(headerView)

        XCTAssertNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 260)))
        XCTAssertNotNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 220)))
    }

    @MainActor
    func testCompactPageHeaderLeavesTheRowJustBelowItDraggable() throws {
        let window = borderlessWindow()
        let host = try XCTUnwrap(window.contentView)
        let controller = PanelDragSessionController()
        let snipView = snipDragRegionView(controller: controller, id: UUID(), text: "Row")
        snipView.frame = host.bounds
        host.addSubview(snipView)
        let header = NSHostingView(rootView: PanelListHeader(
            "List", style: .page(.primary), hasScrolledFromTop: true, dragSessionController: controller
        ))
        header.frame = NSRect(x: 0, y: 252, width: 300, height: 48)
        host.addSubview(header)
        header.layoutSubtreeIfNeeded()

        XCTAssertNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 300 - 16)))
        XCTAssertNotNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 300 - 40)))
    }

    @MainActor
    func testReplacingStickyHeaderKeepsTheNewHeaderDragBlock() throws {
        let window = borderlessWindow()
        let host = try XCTUnwrap(window.contentView)
        let controller = PanelDragSessionController()
        let snipView = snipDragRegionView(
            controller: controller,
            id: UUID(),
            text: "Hidden snip"
        )
        snipView.frame = host.bounds
        host.addSubview(snipView)
        let oldHeader = PanelDragBlockingRegionView(controller: controller)
        oldHeader.frame = NSRect(x: 0, y: 240, width: 300, height: 40)
        host.addSubview(oldHeader)
        let pinnedHeader = PanelDragBlockingRegionView(controller: controller)
        pinnedHeader.frame = oldHeader.frame
        host.addSubview(pinnedHeader)

        oldHeader.removeFromSuperview()
        oldHeader.removeFromController()

        XCTAssertNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 260)))
        XCTAssertNotNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 220)))
        pinnedHeader.removeFromSuperview()
        pinnedHeader.removeFromController()
        XCTAssertNotNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 260)))
    }

    @MainActor
    func testStickyHeaderBlocksTheClipboardEntryHiddenBelowIt() throws {
        let window = borderlessWindow()
        let host = try XCTUnwrap(window.contentView)
        let controller = PanelDragSessionController()
        let entry = ClipboardEntry(
            sourceApplication: "Tests",
            items: [
                ClipboardPayloadItem(
                    representations: [
                        ClipboardRepresentation(
                            type: NSPasteboard.PasteboardType.string.rawValue,
                            data: Data("Hidden clipboard entry".utf8)
                        )
                    ]
                )
            ]
        )
        let entryView = PanelDragSourceRegionView(
            controller: controller,
            regionID: .clipboardEntry(entry.id),
            adapter: .exporting(
                makeExport: {
                    ClipboardEntryDragExportPackage(entries: [entry])
                },
                previewImage: { _, context in NSImage(size: context.sourceFrame.size) }
            )
        )
        entryView.frame = NSRect(x: 0, y: 180, width: 300, height: 100)
        let headerView = PanelDragBlockingRegionView(controller: controller)
        headerView.frame = NSRect(x: 0, y: 240, width: 300, height: 40)
        host.addSubview(entryView)
        host.addSubview(headerView)

        XCTAssertNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 260)))
        XCTAssertNotNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 220)))
    }

    @MainActor
    func testDepartingDuplicateDragRegionCannotUnregisterTheActiveRegion() throws {
        let window = borderlessWindow()
        let host = try XCTUnwrap(window.contentView)
        let controller = PanelDragSessionController()
        controller.attach(to: host)
        let id = UUID()
        let departing = snipDragRegionView(controller: controller, id: id, text: "Shared")
        let active = snipDragRegionView(controller: controller, id: id, text: "Shared")
        departing.frame = host.bounds
        active.frame = host.bounds
        host.addSubview(departing)
        host.addSubview(active)

        departing.removeFromSuperview()
        departing.removeFromController()

        XCTAssertEqual(
            controller.inspection(atWindowPoint: NSPoint(x: 150, y: 150))?.regionID,
            .snip(id)
        )
    }

    @MainActor
    func testTabBarBlocksTheSnipHiddenBelowItAcrossItsFullWidth() throws {
        let window = borderlessWindow()
        let host = try XCTUnwrap(window.contentView)
        let controller = PanelDragSessionController()
        let snipView = snipDragRegionView(
            controller: controller,
            id: UUID(),
            text: "Hidden snip"
        )
        snipView.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        let tabBarView = PanelDragBlockingRegionView(controller: controller)
        tabBarView.frame = NSRect(x: 0, y: 0, width: 300, height: 40)
        host.addSubview(snipView)
        host.addSubview(tabBarView)

        XCTAssertNil(controller.inspection(atWindowPoint: NSPoint(x: 5, y: 20)))
        XCTAssertNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 20)))
        XCTAssertNil(controller.inspection(atWindowPoint: NSPoint(x: 295, y: 20)))
        XCTAssertNotNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 60)))
    }

    @MainActor
    func testResizeRimBlocksTheSnipHiddenBelowIt() throws {
        let window = borderlessWindow()
        let host = try XCTUnwrap(window.contentView)
        let controller = PanelDragSessionController()
        let snipView = snipDragRegionView(
            controller: controller,
            id: UUID(),
            text: "Hidden snip"
        )
        snipView.frame = host.bounds
        let resizeView = PanelResizeView(frame: host.bounds)
        host.addSubview(snipView)
        host.addSubview(resizeView)
        controller.attach(to: host)

        XCTAssertNil(controller.inspection(atWindowPoint: NSPoint(x: 2, y: 150)))
        XCTAssertNotNil(controller.inspection(atWindowPoint: NSPoint(x: 150, y: 150)))
    }

    func testListBottomPaddingKeepsTheComposerHeightScrollable() {
        XCTAssertEqual(
            PanelOverlayLayout.listBottomPadding(composerHeight: 56),
            66
        )
        XCTAssertEqual(
            PanelOverlayLayout.listBottomPadding(composerHeight: -20),
            PanelOverlayLayout.listBaseBottomPadding
        )
    }

    func testBlankDragRegionFillsUnusedViewportBelowContent() {
        XCTAssertEqual(
            PanelBlankDragRegion.height(viewportHeight: 480, contentHeight: 160),
            320
        )
        XCTAssertEqual(
            PanelBlankDragRegion.height(viewportHeight: 480, contentHeight: 480),
            0
        )
        XCTAssertEqual(
            PanelBlankDragRegion.height(viewportHeight: 480, contentHeight: 600),
            0
        )
        XCTAssertEqual(
            PanelBlankDragRegion.height(viewportHeight: 480, contentHeight: 0),
            0
        )
        XCTAssertEqual(
            PanelBlankDragRegion.height(viewportHeight: 0, contentHeight: 160),
            0
        )
    }

    func testPinnedListHeaderSurfaceAppearsOnlyAfterScrollingAtTheTopEdge() {
        XCTAssertFalse(
            PinnedListHeaderSurface.isVisible(
                hasScrolledFromTop: false,
                headerMinY: 0
            )
        )
        XCTAssertTrue(
            PinnedListHeaderSurface.isVisible(
                hasScrolledFromTop: true,
                headerMinY: 0
            )
        )
        XCTAssertFalse(
            PinnedListHeaderSurface.isVisible(
                hasScrolledFromTop: true,
                headerMinY: 12
            )
        )
    }

    /// A borderless 300-by-300-point window to host drag regions.
    @MainActor
    private func borderlessWindow() -> NSWindow {
        NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 300),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
    }

    @MainActor
    private func snipDragRegionView(
        controller: PanelDragSessionController,
        id: UUID,
        text: String
    ) -> PanelDragSourceRegionView {
        let payload = SnipDragPayload(ids: [UUID()], text: text)
        return PanelDragSourceRegionView(
            controller: controller,
            regionID: .snip(id),
            adapter: .exporting(
                makeExport: { SnipDragExportPackage(payload: payload) },
                previewImage: { _, context in NSImage(size: context.sourceFrame.size) }
            )
        )
    }
}
