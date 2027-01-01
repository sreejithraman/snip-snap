import XCTest
import SnipSnapCore
import AppKit
import Combine
import SwiftUI
@testable import SnipSnap
@testable import SnipSnapPersistence

extension PanelTests {
    func testRailReorderMovesNeighborsAndStopsAtBothEnds() {
        let ids = (0..<4).map { _ in UUID() }
        var reorder = PanelRailReorder(id: ids[1], order: ids, startScrollOffset: 0)
        XCTAssertEqual(reorder.finalOrder, ids)

        reorder.pointerTravel = PanelRailMetrics.itemHeight * 1.6
        XCTAssertEqual(reorder.finalOrder, [ids[0], ids[2], ids[3], ids[1]])
        XCTAssertEqual(reorder.shift(for: ids[0]), 0)
        XCTAssertEqual(reorder.shift(for: ids[2]), -PanelRailMetrics.itemHeight)
        XCTAssertEqual(reorder.shift(for: ids[3]), -PanelRailMetrics.itemHeight)

        reorder.pointerTravel = 1_000
        XCTAssertEqual(reorder.travel, PanelRailMetrics.itemHeight * 2)
        reorder.pointerTravel = -1_000
        XCTAssertEqual(reorder.travel, -PanelRailMetrics.itemHeight)
        XCTAssertEqual(reorder.finalOrder, [ids[1], ids[0], ids[2], ids[3]])
    }

    func testRailReorderCountsScrollingDuringTheDrag() {
        let ids = (0..<3).map { _ in UUID() }
        var reorder = PanelRailReorder(id: ids[0], order: ids, startScrollOffset: 20)
        reorder.scrollOffset = 20 + PanelRailMetrics.itemHeight
        XCTAssertEqual(reorder.finalOrder, [ids[1], ids[0], ids[2]])
    }

    func testRailDragStaysInViewPastEitherEnd() {
        let scroll = PanelRailScroll(offset: 0, maximumOffset: 100, viewportHeight: 200)
        XCTAssertEqual(scroll.visibleTravel(30, from: 80), 30)
        XCTAssertEqual(scroll.visibleTravel(500, from: 80), 200 - PanelRailMetrics.itemHeight - 80)
        XCTAssertEqual(scroll.visibleTravel(-500, from: 80), -80)
        // A rail that fits has nothing to clip.
        XCTAssertEqual(PanelRailScroll().visibleTravel(500, from: 80), 500)
    }

    func testRailArrangementKeepsInboxInPlace() {
        let first = SnipList(id: UUID(), name: "First", systemImage: "folder", position: 1)
        let second = SnipList(id: UUID(), name: "Second", systemImage: "folder", position: 2)
        let lists = [SnipList.inbox, first, second]
        XCTAssertEqual(
            PanelRailReorder.arrange(lists, by: [second.id, first.id]).map(\.id),
            [SnipList.inboxID, second.id, first.id]
        )
        XCTAssertEqual(PanelRailReorder.arrange(lists, by: []).map(\.id), lists.map(\.id))
    }

    func testTrackpadSwipeSwitchesOncePerHorizontalGesture() {
        var swipe = PanelTrackpadSwipeState()

        XCTAssertEqual(swipe.update(horizontal: 30, vertical: 2, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 43, vertical: 1, phase: .changed), .navigate(.previous))
        XCTAssertEqual(swipe.update(horizontal: 100, vertical: 0, phase: .changed), .consume)
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 0, phase: .ended), .consume)
        XCTAssertEqual(swipe.update(horizontal: -40, vertical: 0, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: -35, vertical: 0, phase: .changed), .navigate(.next))
    }

    func testTrackpadSwipeLeavesVerticalScrollingAndCancelledGesturesAlone() {
        var swipe = PanelTrackpadSwipeState()

        XCTAssertEqual(swipe.update(horizontal: 5, vertical: 25, phase: .began), .pass)
        XCTAssertEqual(swipe.update(horizontal: 100, vertical: 0, phase: .changed), .pass)
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 0, phase: .cancelled), .pass)
        XCTAssertEqual(swipe.update(horizontal: 40, vertical: 0, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 40, vertical: 0, phase: .changed), .navigate(.previous))
    }

    func testHorizontalTrackpadSwipeConsumesVerticalDriftAndMomentum() {
        var swipe = PanelTrackpadSwipeState()

        XCTAssertEqual(swipe.update(horizontal: 12, vertical: 3, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 65, vertical: 7, phase: .changed), .navigate(.previous))
        XCTAssertEqual(swipe.update(horizontal: 4, vertical: 5, phase: .changed), .consume)
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 0, phase: .ended), .consume)
        XCTAssertEqual(swipe.update(horizontal: 2, vertical: 6, phase: [], momentumPhase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 0, phase: [], momentumPhase: .ended), .consume)

        XCTAssertEqual(swipe.update(horizontal: 2, vertical: 18, phase: .began), .pass)
        XCTAssertEqual(swipe.update(horizontal: 1, vertical: 20, phase: .changed), .pass)
    }

    func testHorizontalSwipeKeepsAdmissionWhenDestinationExcludesItsStartPoint() {
        let bounds = NSRect(x: 0, y: 0, width: 400, height: 500)
        let point = NSPoint(x: 200, y: 30)
        XCTAssertTrue(PanelTrackpadSwipeRegion.contains(point, in: bounds, excludingBottom: 0))
        var swipe = PanelTrackpadSwipeState()
        XCTAssertEqual(swipe.update(horizontal: 40, vertical: 0, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 40, vertical: 0, phase: .changed), .navigate(.previous))

        XCTAssertFalse(PanelTrackpadSwipeRegion.contains(point, in: bounds, excludingBottom: 48))
        XCTAssertTrue(swipe.keepsHorizontalAdmission(for: .changed))
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 70, phase: .changed), .consume)
        XCTAssertTrue(swipe.keepsHorizontalAdmission(for: .ended))
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 0, phase: .ended), .consume)
        XCTAssertFalse(swipe.keepsHorizontalAdmission(for: .began))
    }

    func testOpeningDirectionDeterminesTrackpadGestureAxis() {
        var swipe = PanelTrackpadSwipeState()

        XCTAssertEqual(swipe.update(horizontal: 3, vertical: 5, phase: .began), .pass)
        XCTAssertEqual(swipe.update(horizontal: 100, vertical: 0, phase: .changed), .pass)

        swipe.reset()
        XCTAssertEqual(swipe.update(horizontal: 10, vertical: 9, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 70, vertical: 0, phase: .changed), .navigate(.previous))

        swipe.reset()
        XCTAssertEqual(swipe.update(horizontal: 2, vertical: 7, phase: .began), .pass)
        XCTAssertEqual(swipe.update(horizontal: 100, vertical: 0, phase: .changed), .pass)
    }

    func testHorizontalOpeningKeepsVerticalDriftFromScrolling() {
        var swipe = PanelTrackpadSwipeState()

        XCTAssertEqual(swipe.update(horizontal: 5, vertical: 3, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 40, phase: .changed), .consume)
        XCTAssertEqual(swipe.update(horizontal: 100, vertical: 0, phase: .changed), .navigate(.previous))
    }

    func testTrackpadSwipeKeepsItsOpeningHorizontalDirectionUntilLift() {
        var swipe = PanelTrackpadSwipeState()

        XCTAssertEqual(swipe.update(horizontal: 10, vertical: 0, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: -100, vertical: 0, phase: .changed), .consume)
        XCTAssertEqual(swipe.update(horizontal: 65, vertical: 0, phase: .changed), .navigate(.previous))
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 0, phase: .ended), .consume)

        XCTAssertEqual(swipe.update(horizontal: -10, vertical: 0, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 100, vertical: 0, phase: .changed), .consume)
        XCTAssertEqual(swipe.update(horizontal: -65, vertical: 0, phase: .changed), .navigate(.next))
    }

    func testDiagonalHorizontalTrackpadGestureStillNavigates() {
        var swipe = PanelTrackpadSwipeState()

        XCTAssertEqual(swipe.update(horizontal: 5, vertical: 4, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 100, vertical: 80, phase: .changed), .navigate(.previous))
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 100, phase: .changed), .consume)
    }

    func testShortVerticalTrackpadScrollPassesThrough() {
        var swipe = PanelTrackpadSwipeState()

        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 5, phase: .began), .pass)
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 5, phase: .changed), .pass)
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 0, phase: .ended), .pass)

        XCTAssertEqual(swipe.update(horizontal: 1, vertical: 5, phase: .began), .pass)
        XCTAssertEqual(swipe.update(horizontal: 1, vertical: 5, phase: .changed), .pass)

        XCTAssertEqual(swipe.update(horizontal: 2, vertical: 4, phase: .began), .pass)
        XCTAssertEqual(swipe.update(horizontal: 2, vertical: 4, phase: .changed), .pass)
    }

    func testOnePointOpeningNoiseDoesNotChooseSwipeAxis() {
        var swipe = PanelTrackpadSwipeState()

        XCTAssertEqual(swipe.update(horizontal: 1, vertical: 0, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 5, phase: .changed), .pass)

        swipe.reset()
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 1, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 5, vertical: 0, phase: .changed), .consume)
        XCTAssertEqual(swipe.update(horizontal: 70, vertical: 0, phase: .changed), .navigate(.previous))
    }

    func testTwoPointOpeningNoiseDoesNotLockTheWrongAxis() {
        var swipe = PanelTrackpadSwipeState()

        XCTAssertEqual(swipe.update(horizontal: 1, vertical: 2, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 100, vertical: 0, phase: .changed), .navigate(.previous))

        swipe.reset()
        XCTAssertEqual(swipe.update(horizontal: 2, vertical: 1, phase: .began), .consume)
        XCTAssertEqual(swipe.update(horizontal: 0, vertical: 100, phase: .changed), .pass)
    }

    func testDiagonalTrackpadScrollResolvesToVertical() {
        var swipe = PanelTrackpadSwipeState()

        XCTAssertEqual(swipe.update(horizontal: 12, vertical: 12, phase: .began), .pass)
        XCTAssertEqual(swipe.update(horizontal: 12, vertical: 12, phase: .changed), .pass)
        XCTAssertEqual(swipe.update(horizontal: 100, vertical: 0, phase: .changed), .pass)
    }

    func testTrackpadSwipeRegionExcludesInlineComposer() {
        let bounds = NSRect(x: 0, y: 0, width: 400, height: 500)

        XCTAssertFalse(PanelTrackpadSwipeRegion.contains(
            NSPoint(x: 200, y: 30), in: bounds, excludingBottom: 48
        ))
        XCTAssertTrue(PanelTrackpadSwipeRegion.contains(
            NSPoint(x: 200, y: 250), in: bounds, excludingBottom: 48
        ))
        XCTAssertFalse(PanelTrackpadSwipeRegion.contains(
            NSPoint(x: 500, y: 250), in: bounds, excludingBottom: 48
        ))
    }

    @MainActor
    func testTabPagerDisablesDepartingPagesAndRecoversAfterReversal() async throws {
        let probe = PanelPagerProbe()
        let host = NSHostingView(rootView: PanelPagerTestView(probe: probe))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 500)
        let window = NSWindow(contentRect: host.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = host
        processLifetimePanelSearchWindows.append(window)
        let mounted = await layOut(host) {
            probe.picker.target(forNumber: 1) == .clipboardEntry(probe.clipboardID)
        }
        XCTAssertTrue(mounted)
        XCTAssertNotNil(probe.dragController.inspection(atWindowPoint: NSPoint(x: 200, y: 250)))
        probe.selection = .list(SnipList.inboxID)
        let departed = await layOut(host) { probe.interactions[.clipboard] != true }
        XCTAssertTrue(departed)
        XCTAssertNil(probe.picker.target(forNumber: 1))
        XCTAssertNil(probe.dragController.inspection(atWindowPoint: NSPoint(x: 200, y: 250)))
        probe.selection = .clipboard
        let returned = await layOut(host) { probe.interactions == [.clipboard: true] }
        XCTAssertTrue(returned)
        XCTAssertEqual(probe.picker.target(forNumber: 1), .clipboardEntry(probe.clipboardID))
        XCTAssertNotNil(probe.dragController.inspection(atWindowPoint: NSPoint(x: 200, y: 250)))
    }

    func testTabSlideDirectionMatchesClipboardAndListOrder() {
        let work = SnipList(id: UUID(), name: "Work", systemImage: "briefcase", position: 1)
        let pages = PanelTabPage.ordered(lists: [.inbox, work])
        XCTAssertEqual(pages, [.clipboard, .list(SnipList.inboxID), .list(work.id)])
        XCTAssertEqual(
            PanelTabPage.list(SnipList.inboxID).adjacent(
                .previous, in: pages, layoutDirection: .leftToRight
            ),
            .clipboard
        )
        XCTAssertEqual(
            PanelTabPage.clipboard.adjacent(
                .next, in: pages, layoutDirection: .leftToRight
            ),
            .list(SnipList.inboxID)
        )
        XCTAssertEqual(
            PanelTabPage.clipboard.adjacent(
                .previous, in: pages, layoutDirection: .leftToRight
            ),
            nil
        )
        XCTAssertEqual(
            PanelTabPage.clipboard.adjacent(
                .previous, in: pages, layoutDirection: .rightToLeft
            ),
            .list(SnipList.inboxID)
        )
        for (index, source) in pages.enumerated() {
            for (otherIndex, target) in pages.enumerated() where source != target {
                XCTAssertEqual(source.precedes(target, in: pages), index < otherIndex)
            }
        }
        XCTAssertFalse(PanelTabPage.list(work.id).precedes(.clipboard, in: pages))
    }

    @MainActor
    func testTabPagerDoesNotAnimateFromARemovedPage() async throws {
        let probe = PanelPagerProbe()
        let host = NSHostingView(rootView: PanelPagerTestView(probe: probe))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 500)
        let window = NSWindow(contentRect: host.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = host
        processLifetimePanelSearchWindows.append(window)
        let mounted = await layOut(host) { probe.picker.target(forNumber: 1) != nil }
        XCTAssertTrue(mounted)

        probe.pages = [.list(SnipList.inboxID)]
        probe.selection = .list(SnipList.inboxID)
        let settled = await layOut(host) { probe.interactions == [.list(SnipList.inboxID): true] }

        XCTAssertTrue(settled)
        XCTAssertEqual(probe.picker.target(forNumber: 1), .snip(probe.snipID))
    }
}

@MainActor
private final class PanelPagerProbe: ObservableObject {
    @Published var selection = PanelTabPage.clipboard
    @Published var pages = [PanelTabPage.clipboard, .list(SnipList.inboxID)]
    var interactions: [PanelTabPage: Bool] = [:]
    let picker = CommandNumberPicker()
    let clipboardID = UUID()
    let snipID = UUID()
    let dragController = PanelDragSessionController()
    let entry = ClipboardEntry(sourceApplication: "Tests", items: [])
}

private struct PanelPagerTestView: View {
    @ObservedObject var probe: PanelPagerProbe

    var body: some View {
        PanelTabPager(
            selectedPage: probe.selection,
            pages: probe.pages,
            onSelectionChange: { probe.picker.setOrderedTargets([]) }
        ) { identity, interactive in
            Color.clear
                .background {
                    PanelDragSourceRegion(
                        controller: probe.dragController,
                        regionID: identity == .clipboard ? .clipboardEntry(probe.clipboardID) : .snip(probe.snipID),
                        adapter: .exporting(
                            makeExport: { ClipboardEntryDragExportPackage(entries: [probe.entry]) },
                            previewImage: { _, context in NSImage(size: context.sourceFrame.size) }
                        )
                    )
                }
                .onChange(of: interactive, initial: true) { _, value in
                    probe.interactions[identity] = value
                    if value {
                        probe.picker.setOrderedTargets([
                            identity == .clipboard ? .clipboardEntry(probe.clipboardID) : .snip(probe.snipID)
                        ])
                    }
                }
                .onDisappear { probe.interactions[identity] = nil }
        }
    }
}
