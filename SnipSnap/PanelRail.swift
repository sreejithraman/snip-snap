import AppKit
import SnipSnapCore
import SwiftUI

enum PanelRailMetrics {
    static let width: CGFloat = 40
    static let itemHeight: CGFloat = 40
    static let lensLength: CGFloat = 34
    /// Width the rail and its gap take beside the page.
    static let pageInset = width + SnipSnapSpacing.relatedContent
}

/// One list being dragged along the rail. Inbox and Clipboard stay put, so `order` leaves them out.
struct PanelRailReorder: Equatable {
    let id: UUID
    let order: [UUID]
    let startScrollOffset: CGFloat
    static let scrollStartDistance: CGFloat = 12
    private(set) var pointerY: CGFloat = 0
    /// Whether this drag may scroll the rail. A list can start at an edge, where a nudge shouldn't.
    private(set) var canScroll = false
    var pointerTravel: CGFloat = 0
    var scrollOffset: CGFloat = 0

    /// Scrolling waits until the pointer leaves the edge it started at or clearly heads for it.
    mutating func movePointer(to y: CGFloat, translation: CGFloat, edge: Int) {
        pointerY = y
        if edge == 0 || CGFloat(edge) * translation >= Self.scrollStartDistance { canScroll = true }
    }

    private var source: Int { order.firstIndex(of: id) ?? 0 }

    /// How far the list has moved, held between the first and last places it can take.
    var travel: CGFloat {
        let length = PanelRailMetrics.itemHeight
        let raw = pointerTravel + scrollOffset - startScrollOffset
        return min(max(raw, -CGFloat(source) * length), CGFloat(order.count - 1 - source) * length)
    }

    private var destination: Int {
        source + Int((travel / PanelRailMetrics.itemHeight).rounded())
    }

    /// How far to draw a list from its saved place.
    func shift(for listID: UUID) -> CGFloat {
        guard listID != id else { return travel }
        guard let index = order.firstIndex(of: listID) else { return 0 }
        if index > source, index <= destination { return -PanelRailMetrics.itemHeight }
        if index < source, index >= destination { return PanelRailMetrics.itemHeight }
        return 0
    }

    var finalOrder: [UUID] { Self.moving(id, to: destination, in: order) }

    static func moving(_ id: UUID, to index: Int, in order: [UUID]) -> [UUID] {
        guard order.contains(id), order.indices.contains(index) else { return order }
        var order = order.filter { $0 != id }
        order.insert(id, at: index)
        return order
    }

    /// Puts lists in `order`, leaving every list it doesn't name where it is.
    static func arrange(_ lists: [SnipList], by order: [UUID]) -> [SnipList] {
        let named = Set(order)
        var queue = order.compactMap { id in lists.first { $0.id == id } }[...]
        return lists.map { named.contains($0.id) ? queue.popFirst() ?? $0 : $0 }
    }
}

/// How far the rail has scrolled and how far it can.
struct PanelRailScroll: Equatable {
    /// Dragging a list this close to either end scrolls the rail.
    static let edgeLength: CGFloat = 24
    static let step: CGFloat = 4

    var offset: CGFloat = 0
    var maximumOffset: CGFloat = 0
    /// The height where lists show clear of the New List button.
    var viewportHeight: CGFloat = 0

    func direction(at y: CGFloat) -> Int {
        guard maximumOffset > 0 else { return 0 }
        if y < Self.edgeLength { return -1 }
        return y > viewportHeight - Self.edgeLength ? 1 : 0
    }

    /// Limits a drag so a list that started at `top` stays in view when the pointer goes past an end.
    func visibleTravel(_ travel: CGFloat, from top: CGFloat) -> CGFloat {
        guard maximumOffset > 0 else { return travel }
        let lowest = viewportHeight - PanelRailMetrics.itemHeight - top
        return min(max(travel, min(-top, 0)), max(lowest, 0))
    }

    func offset(steppedIn direction: Int) -> CGFloat {
        min(max(offset + CGFloat(direction) * Self.step, 0), maximumOffset)
    }

    /// The nearest offset that shows the whole list at `top`, measured from the first item.
    func offset(revealing top: CGFloat) -> CGFloat {
        let lowest = top + PanelRailMetrics.itemHeight - viewportHeight
        return min(max(min(max(offset, lowest), top), 0), maximumOffset)
    }

    /// Whether the New List button covers this distance from the first item.
    func isCovered(at y: CGFloat) -> Bool {
        maximumOffset > 0 && y - offset >= viewportHeight
    }
}

/// The list under the pointer on the rail, and the middle of its edge beside the page.
struct PanelRailHover {
    let name: String
    let edge: Anchor<CGPoint>
}

struct PanelRailHoverKey: PreferenceKey {
    static var defaultValue: PanelRailHover? { nil }

    static func reduce(value: inout PanelRailHover?, nextValue: () -> PanelRailHover?) {
        value = value ?? nextValue()
    }
}

/// Goes outside the panel's glass container, which draws the page's glass over anything inside it.
struct PanelRailHoverName: View {
    private static let height: CGFloat = 26
    let hover: PanelRailHover?

    var body: some View {
        if let hover {
            GeometryReader { geometry in
                Text(hover.name)
                    .appFont(.subheadline, weight: .semibold)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, SnipSnapSpacing.controlContentInset)
                    .frame(height: Self.height)
                    .background(.regularMaterial, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(SnipSnapColors.contentCardEdge, lineWidth: PanelEdgeThickness.subtle)
                    }
                    .padding(.leading, PanelRailMetrics.width + 6)
                    .padding(.top, geometry[hover.edge].y - Self.height / 2)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Reports how far down the rail's items the pointer is, or nil when it leaves. SwiftUI's `onHover`
/// stopped reporting in the panel after a key press, while AppKit still received every move.
struct PanelRailPointerReader: NSViewRepresentable {
    let onMove: (CGFloat?) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView() }

    func updateNSView(_ view: ReaderView, context: Context) { view.onMove = onMove }

    final class ReaderView: NSView {
        var onMove: (CGFloat?) -> Void = { _ in }

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self
            ))
        }

        override func mouseEntered(with event: NSEvent) { report(event) }
        override func mouseMoved(with event: NSEvent) { report(event) }
        override func mouseExited(with event: NSEvent) { onMove(nil) }

        private func report(_ event: NSEvent) { onMove(convert(event.locationInWindow, from: nil).y) }
    }
}

/// Moves the panel once a press travels past a click's natural wobble. `WindowDragGesture` claims the
/// press at the first movement, which loses slightly shaky clicks on the lists.
struct PanelRailWindowDrag: ViewModifier {
    @GestureState private var isMoving = false

    func body(content: Content) -> some View {
        content.highPriorityGesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .global)
                .updating($isMoving) { _, isMoving, _ in
                    guard !isMoving, let event = NSApp.currentEvent, event.type == .leftMouseDragged else { return }
                    isMoving = true
                    event.window?.performDrag(with: event)
                }
        )
    }
}

/// A drag on one of the user's lists reorders it. Anywhere else on the rail, it moves the panel.
struct PanelRailItemDrag: ViewModifier {
    let reorder: AnyGesture<Void>?

    func body(content: Content) -> some View {
        if let reorder {
            content.highPriorityGesture(reorder)
        } else {
            content.modifier(PanelRailWindowDrag())
        }
    }
}

extension View {
    /// macOS sends presses on fully clear pixels to the window behind, and glass counts as clear.
    /// This fill is too faint to see but keeps every press on the panel.
    func panelPressArea<S: Shape>(in shape: S, opacity: Double = 0.02) -> some View {
        background { shape.fill(Color.black.opacity(opacity)).accessibilityHidden(true) }
    }
}
