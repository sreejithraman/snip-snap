// PROTOTYPE: compares ways to switch lists in the Mac panel. Not for release.
// The rail is the pick. Once it has had some real use, delete the bar and the picker.
import AppKit
import SnipSnapCore
import SwiftUI

enum PanelListSwitcherStyle: String, CaseIterable {
    case bar
    case rail

    static let storageKey = "prototypeListSwitcher"

    /// Dev builds open on the rail. Release builds and tests keep the shipping bar.
    static var initial: Self {
#if DEBUG
        DevelopmentBuildIdentity.current == nil ? .bar : .rail
#else
        .bar
#endif
    }

    var name: String {
        switch self {
        case .bar: "Bar"
        case .rail: "Rail"
        }
    }

    /// Width the switcher takes beside the page, which the panel grows by.
    var extraPanelWidth: CGFloat {
        self == .rail ? PanelRailMetrics.width + SnipSnapSpacing.relatedContent : 0
    }

    /// Where a resize drag stops. The bar keeps today's behavior.
    var minimumPanelSize: CGSize? {
        guard self == .rail else { return nil }
        let size = AppWindowDefaults.minimumSize
        return CGSize(width: size.width + extraPanelWidth, height: size.height)
    }
}

enum PanelRailMetrics {
    static let width: CGFloat = 40
    static let itemHeight: CGFloat = 40
    static let lensLength: CGFloat = 34
}

/// One list being dragged along the rail. Inbox and Clipboard stay put, so `order` leaves them out.
struct PanelRailReorder: Equatable {
    let id: UUID
    let order: [UUID]
    let startScrollOffset: CGFloat
    var pointerY: CGFloat = 0
    var pointerTravel: CGFloat = 0
    var scrollOffset: CGFloat = 0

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
struct PanelSwitcherWindowDrag: ViewModifier {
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
            content.modifier(PanelSwitcherWindowDrag())
        }
    }
}

extension View {
    /// macOS sends presses on fully clear pixels to the window behind, and glass counts as clear.
    /// This fill is too faint to see but keeps every press on the switcher.
    func panelSwitcherPressArea<S: Shape>(in shape: S, opacity: Double = 0.02) -> some View {
        background { shape.fill(Color.black.opacity(opacity)).accessibilityHidden(true) }
    }
}

/// Glass behind the selected list. Solid when the system asks for less transparency or more contrast.
struct PanelListLens: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let color: Color

    var body: some View {
        if reduceTransparency || contrast == .increased {
            Circle()
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay { Circle().strokeBorder(color, lineWidth: PanelEdgeThickness.prominent) }
        } else {
            GlassEffectContainer {
                Color.clear.glassEffect(.regular.tint(color.opacity(0.28)), in: Circle())
            }
        }
    }
}

#if DEBUG
/// Sits in the empty gutter under the panel, clear of the interface being compared.
struct PanelListSwitcherPicker: View {
    @Binding var style: PanelListSwitcherStyle

    var body: some View {
        HStack(spacing: 2) {
            Text(verbatim: "PROTOTYPE")
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            ForEach(PanelListSwitcherStyle.allCases, id: \.self) { option in
                Button { style = option } label: {
                    Text(verbatim: option.name)
                        .padding(.horizontal, 8)
                        .frame(height: 16)
                        .background(
                            option == style ? Color.primary.opacity(0.18) : .clear, in: Capsule()
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(option == style ? .isSelected : [])
                .accessibilityIdentifier("prototype-switcher-\(option.rawValue)")
            }
        }
        .font(AppTypography.font(size: 10, weight: .semibold))
        .padding(.horizontal, 2)
        .frame(height: 20)
        .background(Color(nsColor: .windowBackgroundColor), in: Capsule())
        .overlay { Capsule().strokeBorder(Color.primary.opacity(0.2), lineWidth: PanelEdgeThickness.subtle) }
    }
}

/// Grows or shrinks the panel by the switcher's width, keeping the page where it is on screen.
@MainActor
enum PanelListSwitcherWindow {
    private static let widthKey = "prototypeListSwitcherAppliedWidth"
    private static var appliedWidth: CGFloat?

    static func apply(_ style: PanelListSwitcherStyle, isRightToLeft: Bool) {
        guard let panel = NSApp.windows.lazy.compactMap({ $0 as? SnipSnapPanel }).first else { return }
        // A restored frame already includes the width from last time; a new default frame doesn't.
        let applied = appliedWidth
            ?? (panel.restoredSavedFrame ? CGFloat(UserDefaults.standard.double(forKey: widthKey)) : 0)
        let extra = style.extraPanelWidth
        appliedWidth = extra
        // A background launch doesn't save its frame, so it must not save this either.
        if !panel.frameAutosaveName.isEmpty { UserDefaults.standard.set(Double(extra), forKey: widthKey) }

        panel.minSize.width = AppWindowDefaults.minimumSize.width + extra
        var frame = panel.frame
        let width = max(panel.minSize.width, frame.width + extra - applied)
        if !isRightToLeft { frame.origin.x -= width - frame.width }
        frame.size.width = width
        if let bounds = panel.screen?.visibleFrame {
            frame.origin.x = max(bounds.minX - AppWindowDefaults.effectGutter, frame.origin.x)
        }
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
    }
}
#endif
