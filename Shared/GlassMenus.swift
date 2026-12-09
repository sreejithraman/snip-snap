import Observation
import SwiftUI

enum GlassMenuLayout {
    case attached
    case expanding(preferredSize: CGSize)
}

@Observable
final class GlassMenuPresentation {
    private(set) var activeID: UUID?
    @ObservationIgnored private var cancelActive: (() -> Void)?

    var isPresented: Bool { activeID != nil }

    func present(id: UUID, cancel: @escaping () -> Void) {
        let previous = activeID == id ? nil : cancelActive
        activeID = id
        cancelActive = cancel
        previous?()
    }

    func finish(id: UUID) {
        guard activeID == id else { return }
        activeID = nil
        cancelActive = nil
    }

    func requestDismissal() {
        cancelActive?()
    }
}

private struct GlassMenuPresentationKey: EnvironmentKey {
    static var defaultValue: GlassMenuPresentation? { nil }
}

extension EnvironmentValues {
    var glassMenuPresentation: GlassMenuPresentation? {
        get { self[GlassMenuPresentationKey.self] }
        set { self[GlassMenuPresentationKey.self] = newValue }
    }
}

/// Follows a press that opened a glass menu as it slides over the menu's rows, like a system menu:
/// the row under the finger highlights, lifting on it chooses it, and lifting outside the menu after
/// reaching the rows cancels. Lifting before reaching any row, or inside the menu between rows, leaves it open.
@MainActor
@Observable
final class GlassMenuDragSelection<ID: Hashable> {
    enum Release: Equatable {
        case choose(ID)
        case cancel
        case stayOpen
    }

    private(set) var highlighted: ID?
    /// The edge the finger rests against while rows are hidden past it, so the menu can scroll them in.
    private(set) var scrollEdge: VerticalEdge?
    /// Runs each time the finger comes to rest on a different row.
    @ObservationIgnored var selectionChanged: (() -> Void)?
    @ObservationIgnored private var hasBegunPress = false
    @ObservationIgnored private var isFollowing = false
    @ObservationIgnored private var point: CGPoint?
    @ObservationIgnored private var hasReachedRows = false
    @ObservationIgnored private var isInteractive = false
    @ObservationIgnored private var rowFrames: [ID: CGRect] = [:]
    @ObservationIgnored private var visibleFrame = CGRect.null
    @ObservationIgnored private var panelFrame = CGRect.null

    private let rowSpacing: CGFloat = 2
    private let scrollBand: CGFloat = 24

    /// Starts tracking once per press. Returns false when this press already began, even if its menu was since dismissed.
    func beginPress() -> Bool {
        guard !hasBegunPress else { return false }
        hasBegunPress = true
        isFollowing = true
        point = nil
        hasReachedRows = false
        update()
        return true
    }

    /// Stops following the press, for example when something else dismissed the menu. Later moves and the release do nothing.
    func stopTracking() {
        isFollowing = false
        point = nil
        update()
    }

    /// Ends the press, ready for the next one.
    func endPress() {
        hasBegunPress = false
        stopTracking()
    }

    func track(to point: CGPoint) {
        guard isFollowing else { return }
        self.point = point
        update()
    }

    func release() -> Release {
        defer { stopTracking() }
        guard isFollowing, let point else { return .stayOpen }
        if let highlighted { return .choose(highlighted) }
        if isInteractive && panelFrame.contains(point) { return .stayOpen }
        return hasReachedRows ? .cancel : .stayOpen
    }

    func setRowFrame(_ frame: CGRect?, for id: ID) {
        rowFrames[id] = frame
        update()
    }

    /// The menu's visible rows area. Rows scrolled outside it can't be chosen.
    func setVisibleFrame(_ frame: CGRect) {
        visibleFrame = frame
        update()
    }

    /// The whole menu, heading and insets included. Lifting anywhere inside it leaves the menu open.
    func setPanelFrame(_ frame: CGRect) {
        panelFrame = frame
    }

    /// Rows can be chosen only once the menu has finished opening and accepts input.
    func setInteractive(_ interactive: Bool) {
        isInteractive = interactive
        update()
    }

    /// The next row to scroll in while the finger still rests against `edge`, or nil once it has left.
    func scrollStep(toward edge: VerticalEdge) -> ID? {
        scrollEdge == edge ? nextHiddenRow(toward: edge) : nil
    }

    /// The nearest row hidden past `edge`, to scroll into view next.
    func nextHiddenRow(toward edge: VerticalEdge) -> ID? {
        switch edge {
        case .top: rowFrames.filter { $0.value.minY < visibleFrame.minY - 0.5 }.max { $0.value.minY < $1.value.minY }?.key
        case .bottom: rowFrames.filter { $0.value.maxY > visibleFrame.maxY + 0.5 }.min { $0.value.minY < $1.value.minY }?.key
        }
    }

    /// Re-matches the finger against the current rows, so the highlight follows rows that move or scroll under it.
    private func update() {
        let row = point.flatMap(row(at:))
        if row != highlighted {
            highlighted = row
            if row != nil {
                hasReachedRows = true
                selectionChanged?()
            }
        }
        let edge = point.flatMap(edge(at:))
        if edge != scrollEdge { scrollEdge = edge }
    }

    /// Spans the full menu width and the spacing between rows, so the highlight never flickers off between them.
    private func row(at point: CGPoint) -> ID? {
        guard isInteractive, visibleFrame.contains(point) else { return nil }
        return rowFrames.first { _, frame in
            frame.minY - rowSpacing / 2 <= point.y && point.y < frame.maxY + rowSpacing / 2
        }?.key
    }

    private func edge(at point: CGPoint) -> VerticalEdge? {
        guard isInteractive, visibleFrame.contains(point) else { return nil }
        if point.y < visibleFrame.minY + scrollBand, nextHiddenRow(toward: .top) != nil { return .top }
        if point.y > visibleFrame.maxY - scrollBand, nextHiddenRow(toward: .bottom) != nil { return .bottom }
        return nil
    }
}

/// The app's selection feedback for a press moving between glass menu rows.
struct GlassMenuSelectionFeedback {
    /// Runs when a press opens the menu, so the first row's tick plays without delay.
    let prepare: @MainActor () -> Void
    /// Runs each time the press comes to rest on a different row.
    let changed: @MainActor () -> Void
}

private struct GlassMenuSelectionFeedbackKey: EnvironmentKey {
    static var defaultValue: GlassMenuSelectionFeedback? { nil }
}

extension EnvironmentValues {
    var glassMenuSelectionFeedback: GlassMenuSelectionFeedback? {
        get { self[GlassMenuSelectionFeedbackKey.self] }
        set { self[GlassMenuSelectionFeedbackKey.self] = newValue }
    }
}

private struct GlassMenuAnchor {
    let id: UUID
    let bounds: Anchor<CGRect>
    let layout: GlassMenuLayout
    let label: String
    let identifier: String
    let isPresented: Bool
    let cancel: () -> Void
    let projectedControl: AnyView?
    let sizeProbe: AnyView?
    let menu: (Bool) -> AnyView
}

private struct GlassMenuAnchorKey: PreferenceKey {
    static var defaultValue: [GlassMenuAnchor] { [] }
    static func reduce(value: inout [GlassMenuAnchor], nextValue: () -> [GlassMenuAnchor]) {
        value += nextValue()
    }
}

private struct GlassMenuSource<MenuContent: View>: ViewModifier {
    @Environment(\.glassMenuPresentation) private var presentation
    @State private var localID = UUID()
    @AccessibilityFocusState private var sourceIsFocused: Bool
    let sourceID: UUID?
    @Binding var isPresented: Bool
    let layout: GlassMenuLayout
    let label: String
    let identifier: String
    let isAvailable: Bool
    let projectedControl: AnyView?
    let sizeProbe: AnyView?
    let sourceFocus: ((Bool) -> Void)?
    @ViewBuilder let menu: (Bool) -> MenuContent

    private var id: UUID { sourceID ?? localID }

    func body(content: Content) -> some View {
        Group {
            if sourceFocus == nil { content.accessibilityFocused($sourceIsFocused) }
            else { content }
        }
        .anchorPreference(key: GlassMenuAnchorKey.self, value: .bounds) { bounds in
            guard isAvailable else { return [] }
            return [GlassMenuAnchor(
                id: id, bounds: bounds, layout: layout, label: label, identifier: identifier,
                isPresented: isPresented, cancel: { isPresented = false },
                projectedControl: projectedControl, sizeProbe: sizeProbe, menu: { AnyView(menu($0)) }
            )]
        }
        .onChange(of: isPresented, initial: true) { _, presented in
            if presented {
                setSourceFocus(false)
                guard isAvailable else { isPresented = false; return }
                presentation?.present(id: id, cancel: { isPresented = false })
            }
        }
        .onChange(of: presentation?.activeID) { previous, active in
            if active != nil {
                setSourceFocus(false)
            } else if previous == id && !isPresented && isAvailable {
                setSourceFocus(true)
            }
        }
        .onChange(of: isAvailable) { _, available in
            if !available {
                isPresented = false
                presentation?.finish(id: id)
            }
        }
        .onDisappear {
            isPresented = false
            presentation?.finish(id: id)
        }
    }

    private func setSourceFocus(_ focused: Bool) {
        if let sourceFocus { sourceFocus(focused) }
        else { sourceIsFocused = focused }
    }
}

private struct GlassMenuHost: ViewModifier {
    @State private var presentation = GlassMenuPresentation()
    @Environment(\.scenePhase) private var scenePhase
    let isBlocked: Bool

    func body(content: Content) -> some View {
        content
            .environment(\.glassMenuPresentation, presentation)
            .overlayPreferenceValue(GlassMenuAnchorKey.self) { anchors in
                GeometryReader { geometry in
                    ZStack {
                        if presentation.isPresented {
                            dismissalBackdrop
                                .ignoresSafeArea()
                                .contentShape(Rectangle())
                                .onTapGesture { presentation.requestDismissal() }
                                .accessibilityHidden(true)
                                .zIndex(1)
                        }
                        ForEach(anchors, id: \.id) { anchor in
                            let presented = anchor.isPresented && anchor.id == presentation.activeID
                            ZStack {
                                GlassMenuSurface(
                                    anchor: anchor, source: geometry[anchor.bounds],
                                    availableSize: geometry.size, isPresented: presented,
                                    isActive: anchor.id == presentation.activeID,
                                    finishPresentation: { presentation.finish(id: anchor.id) }
                                )
                                projectedControl(anchor, in: geometry)
                            }
                            .allowsHitTesting(!presentation.isPresented || presented)
                            .accessibilityHidden(
                                (presentation.isPresented && !presented)
                                    || (!presented && anchor.projectedControl == nil)
                            )
                            .accessibilityElement(children: .contain)
                            .accessibilityAddTraits(anchor.id == presentation.activeID ? .isModal : [])
                            .accessibilityRemoveTraits(anchor.id == presentation.activeID ? [] : .isModal)
                            .zIndex(anchor.id == presentation.activeID ? 2 : 0)
                        }
                    }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { presentation.requestDismissal() }
            }
            .onChange(of: isBlocked) { _, blocked in
                if blocked { presentation.requestDismissal() }
            }
    }

    private func projectedControl(_ anchor: GlassMenuAnchor, in geometry: GeometryProxy) -> some View {
        let source = geometry[anchor.bounds]
        return anchor.projectedControl
            .frame(width: source.width, height: source.height)
            .position(x: source.midX, y: source.midY)
    }

    private var dismissalBackdrop: Color {
        #if os(macOS)
        // The floating window has a transparent effect gutter. Keep the
        // dismissal shield invisible so it does not darken the desktop.
        .clear
        #else
        .black.opacity(0.10)
        #endif
    }
}

private enum GlassMenuTransition: Equatable {
    case closed
    case opening(UUID)
    case open
    case closing(UUID)

    var isMounted: Bool { self != .closed }
    var isInteractive: Bool { self == .open }

    var isExpanded: Bool {
        switch self {
        case .opening, .open: true
        case .closed, .closing: false
        }
    }
}

private struct GlassMenuSurface: View {
    let anchor: GlassMenuAnchor
    let source: CGRect
    let availableSize: CGSize
    let isPresented: Bool
    /// The host's presentation belongs to this menu, whether or not its source still asks for it.
    let isActive: Bool
    let finishPresentation: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var transition = GlassMenuTransition.closed
    @AccessibilityFocusState private var menuIsFocused: Bool

    private var isInteractive: Bool { transition.isInteractive }

    private let edgeInset: CGFloat = 12
    private let menuGap: CGFloat = 8
    private let cornerRadius: CGFloat = 24

    private var maximumSize: CGSize {
        switch anchor.layout {
        case .attached:
            let above = max(0, source.minY - menuGap - edgeInset)
            let below = max(0, availableSize.height - source.maxY - menuGap - edgeInset)
            return CGSize(width: min(264, max(0, availableSize.width - edgeInset * 2)),
                          height: min(360, max(above, below)))
        case .expanding(let preferred):
            return CGSize(width: min(preferred.width, max(0, availableSize.width - edgeInset * 2)),
                          height: min(preferred.height, max(0, source.maxY - edgeInset)))
        }
    }

    var body: some View {
        GlassMenuPositionLayout(
            source: source, availableSize: availableSize, layout: anchor.layout,
            layoutDirection: layoutDirection
        ) {
            if isPresented || transition.isMounted {
                Group {
                    switch anchor.layout {
                    case .attached:
                        GlassMenuContentLayout(maximumSize: maximumSize) {
                            (anchor.sizeProbe ?? anchor.menu(false)).hidden().accessibilityHidden(true)
                            if anchor.sizeProbe != nil {
                                anchor.menu(isInteractive)
                            } else {
                                ScrollView { anchor.menu(isInteractive) }
                                    .scrollIndicators(.hidden)
                            }
                        }
                    case .expanding:
                        anchor.menu(isInteractive)
                            .frame(width: maximumSize.width, height: maximumSize.height)
                    }
                }
                .modifier(GlassMenuReveal(
                    isExpanded: transition.isExpanded, reduceMotion: reduceMotion,
                    reduceTransparency: reduceTransparency, source: source, layout: anchor.layout,
                    layoutDirection: layoutDirection, cornerRadius: cornerRadius
                ))
                .opacity(isPresented || transition.isExpanded ? 1 : 0)
                .allowsHitTesting(isPresented && isInteractive)
                .accessibilityHidden(!isPresented || !isInteractive)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(anchor.label)
                .accessibilityIdentifier(isPresented ? anchor.identifier : "")
                .accessibilityFocused($menuIsFocused)
                .accessibilityAction(.escape, anchor.cancel)
            }
        }
        .onChange(of: isPresented, initial: true) { _, presented in
            if presented { beginOpening() } else { beginClosing() }
        }
        .onChange(of: isActive) { _, active in
            if active && !isPresented { releaseUnshownPresentation() }
        }
        .onDisappear(perform: finishPresentation)
        .onChange(of: reduceMotion) { _, _ in settleWithoutAnimation() }
    }

    private var transitionAnimation: Animation? {
        reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.06)
    }

    // Mounting and interactivity do not change visibly inside these animated writes:
    // `isPresented` already mounts an opening menu, and interactivity only gates input.
    // Without an animation, a completion can be dropped when a reopen lands as a close
    // settles, so the transition settles directly instead.
    private func beginOpening() {
        guard let transitionAnimation else { return settleWithoutAnimation() }
        let token = UUID()
        withAnimation(transitionAnimation, completionCriteria: .removed) {
            transition = .opening(token)
        } completion: {
            guard transition == .opening(token) else { return }
            transition = .open
            menuIsFocused = true
        }
    }

    private func beginClosing() {
        guard transition.isExpanded else { return }
        guard let transitionAnimation else { return settleWithoutAnimation() }
        menuIsFocused = false
        let token = UUID()
        withAnimation(transitionAnimation, completionCriteria: .removed) {
            transition = .closing(token)
        } completion: {
            guard transition == .closing(token) else { return }
            transition = .closed
            finishPresentation()
        }
    }

    /// A dismissal can land between the source claiming the host and this surface seeing it.
    private func releaseUnshownPresentation() {
        guard transition == .closed else { return }
        finishPresentation()
    }

    private func settleWithoutAnimation() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            transition = isPresented ? .open : .closed
            menuIsFocused = isPresented
        }
        if !isPresented { finishPresentation() }
    }
}

private struct GlassMenuPositionLayout: Layout {
    let source: CGRect
    let availableSize: CGSize
    let layout: GlassMenuLayout
    let layoutDirection: LayoutDirection

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        availableSize
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let surface = subviews.first else { return }
        let size = surface.sizeThatFits(.unspecified)
        let proposedX: CGFloat
        let bottom: CGFloat
        switch layout {
        case .attached:
            proposedX = layoutDirection == .rightToLeft ? source.minX + size.width / 2 : source.maxX - size.width / 2
            let fitsAbove = source.minY - 8 - size.height >= 12
            bottom = fitsAbove ? source.minY - 8 : source.maxY + 8 + size.height
        case .expanding:
            proposedX = source.midX
            bottom = source.maxY
        }
        let x = min(max(proposedX, size.width / 2 + 12), availableSize.width - size.width / 2 - 12)
        surface.place(at: CGPoint(x: bounds.minX + x - size.width / 2, y: bounds.minY + bottom - size.height),
                      proposal: ProposedViewSize(size))
    }
}

private struct GlassMenuReveal: ViewModifier {
    let isExpanded: Bool
    let reduceMotion: Bool
    let reduceTransparency: Bool
    let source: CGRect
    let layout: GlassMenuLayout
    let layoutDirection: LayoutDirection
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .opacity(isExpanded ? 1 : 0)
            .background {
                GeometryReader { geometry in
                    let alignment = revealAlignment(height: geometry.size.height)
                    let size = isExpanded || reduceMotion ? geometry.size : source.size
                    let shape = RoundedRectangle(cornerRadius: isExpanded ? cornerRadius : source.size.height / 2)
                    Group {
                        if reduceTransparency {
#if os(macOS)
                            shape.fill(Color(nsColor: .windowBackgroundColor))
#else
                            shape.fill(Color(uiColor: .secondarySystemGroupedBackground))
#endif
                        } else {
                            Color.clear.glassEffect(.regular, in: shape)
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                }
            }
            .mask {
                GeometryReader { geometry in
                    let alignment = revealAlignment(height: geometry.size.height)
                    RoundedRectangle(cornerRadius: isExpanded ? cornerRadius : source.size.height / 2)
                        .frame(width: isExpanded || reduceMotion ? geometry.size.width : source.size.width,
                               height: isExpanded || reduceMotion ? geometry.size.height : source.size.height)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                }
            }
    }

    private func revealAlignment(height: CGFloat) -> Alignment {
        switch layout {
        case .expanding: return .bottom
        case .attached:
            let above = source.minY - 8 - height >= 12
            if layoutDirection == .rightToLeft { return above ? .bottomLeading : .topLeading }
            return above ? .bottomTrailing : .topTrailing
        }
    }
}

private struct GlassMenuContentLayout: Layout {
    let maximumSize: CGSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let probe = subviews.first else { return .zero }
        let width = min(maximumSize.width, max(180, probe.sizeThatFits(.unspecified).width))
        let height = min(maximumSize.height, probe.sizeThatFits(ProposedViewSize(width: width, height: nil)).height)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.last?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

struct GlassMenuActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var isHighlighted = false

    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
                .labelStyle(.titleAndIcon)
            Spacer(minLength: 0)
        }
        .appFont(.body)
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .foregroundStyle(!isEnabled ? Color.secondary : configuration.role == .destructive ? Color.red : Color.primary)
        .background(configuration.isPressed || isHighlighted ? SnipSnapTheme.selectionFill : .clear, in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
    }
}

extension View {
    func glassMenuHost(isBlocked: Bool = false) -> some View {
        modifier(GlassMenuHost(isBlocked: isBlocked))
    }

    func glassMenu<MenuContent: View>(
        sourceID: UUID? = nil, isPresented: Binding<Bool>, layout: GlassMenuLayout = .attached,
        label: String, identifier: String, isAvailable: Bool = true,
        projectedControl: AnyView? = nil, sizeProbe: AnyView? = nil,
        sourceFocus: ((Bool) -> Void)? = nil, @ViewBuilder menu: @escaping (Bool) -> MenuContent
    ) -> some View {
        modifier(GlassMenuSource(
            sourceID: sourceID, isPresented: isPresented, layout: layout, label: label,
            identifier: identifier, isAvailable: isAvailable, projectedControl: projectedControl, sizeProbe: sizeProbe,
            sourceFocus: sourceFocus, menu: menu
        ))
    }
}
