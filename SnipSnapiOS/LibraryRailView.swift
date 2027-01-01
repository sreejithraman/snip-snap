import SnipSnapCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension LibrarySidebarDefaults {
    @MainActor static var current: Self { UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone }
}

/// Launch-time switches for trying design candidates on a device. Release builds ignore them.
enum TryOverride {
    static func value<Value: RawRepresentable>(_ key: String) -> Value? where Value.RawValue == String {
#if DEBUG
        ProcessInfo.processInfo.environment[key].flatMap(Value.init(rawValue:))
#else
        nil
#endif
    }
}

extension EnvironmentValues {
    /// Paste and library actions ask for the system's trailing column of round buttons.
    @Entry var prefersSideButtons = false
}

extension View {
    /// Asks for side buttons only where the system shows a vertical bar, such as the open iPhone
    /// Duo. Elsewhere the rail keeps the iPad toolbar, where an explicit Search item would become
    /// a full field.
    func sideButtonsWhereVerticalBar() -> some View { modifier(VerticalBarSideButtons()) }
}

private struct VerticalBarSideButtons: ViewModifier {
    // Seeded from the scene so the first frame matches; the probe follows later changes.
    @State private var hasVerticalBar = VerticalBarProbe.sceneHasVerticalBar

    func body(content: Content) -> some View {
        content
            .environment(\.prefersSideButtons, hasVerticalBar)
            .background {
                VerticalBarProbe(hasVerticalBar: $hasVerticalBar)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
    }
}

/// SwiftUI has no environment value for the vertical bar, so this reads the UIKit trait.
private struct VerticalBarProbe: UIViewRepresentable {
    @Binding var hasVerticalBar: Bool

    static func hasVerticalBar(in traits: UITraitCollection?) -> Bool {
        guard #available(iOS 27.1, *), let traits else { return false }
        return traits.verticalBarEdge != .unspecified
    }

    static var sceneHasVerticalBar: Bool {
        hasVerticalBar(in: UIApplication.shared.connectedScenes
            .lazy.compactMap { $0 as? UIWindowScene }.first?.traitCollection)
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        // Reports can arrive while SwiftUI mounts the probe, where a state write is dropped.
        view.report = { [binding = $hasVerticalBar] value in
            DispatchQueue.main.async {
                if binding.wrappedValue != value { binding.wrappedValue = value }
            }
        }
    }

    final class ProbeView: UIView {
        var report: ((Bool) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            if #available(iOS 27.1, *) {
                registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) { (view: ProbeView, _: UITraitCollection) in
                    view.reportVerticalBar()
                }
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportVerticalBar()
        }

        func reportVerticalBar() {
            guard window != nil else { return }
            report?(VerticalBarProbe.hasVerticalBar(in: traitCollection))
        }
    }
}

extension ToolbarContent {
    /// Joins the open iPhone Duo's trailing column of round buttons. Without that column it stays put.
    @ToolbarContentBuilder
    func sideButton() -> some ToolbarContent {
        if #available(iOS 27.1, *) {
            axisBehavior(.verticalPreferred)
        } else {
            self
        }
    }
}

enum NewListButtonStyle: String {
    case pinnedAddList
    case roundPlus
    case roundCompose
    case inlinePlus
    case inlineStackBadgePlus

    static let current: NewListButtonStyle = TryOverride.value("SNIP_SNAP_NEW_LIST_BUTTON") ?? .pinnedAddList

    var systemImage: String {
        switch self {
        case .pinnedAddList: "text.badge.plus"
        case .roundPlus, .inlinePlus: "plus"
        case .roundCompose: "square.and.pencil"
        case .inlineStackBadgePlus: "rectangle.stack.badge.plus"
        }
    }

    /// Pinned styles keep a glass button at the bottom of the rail; the others follow the last list.
    var isPinned: Bool { self == .pinnedAddList || self == .roundPlus || self == .roundCompose }
}

extension Array where Element == LibraryPage {
    /// The page `offset` steps from `page`, or nil past either end, so arrow keys stop at the ends.
    func page(_ offset: Int, from page: LibraryPage) -> LibraryPage? {
        guard let index = firstIndex(of: page), indices.contains(index + offset) else { return nil }
        return self[index + offset]
    }
}

extension EnvironmentValues {
    /// Sizing for a library sidebar, set by the container that holds it and its detail.
    @Entry var librarySidebarSizing = LibrarySidebarSizing.unmeasured()
}

extension View {
    /// Measures this view as the container of a library sidebar and its detail, so the sidebar
    /// can size itself to the container's width and to a vertical hinge that divides it.
    func librarySidebarContainer(_ defaults: LibrarySidebarDefaults) -> some View {
        modifier(LibrarySidebarContainer(defaults: defaults))
    }
}

private struct LibrarySidebarContainer: ViewModifier {
    let defaults: LibrarySidebarDefaults
    @Environment(\.prefersSideButtons) private var hasVerticalBar
    @State private var measuredSizing: LibrarySidebarSizing

    private var sizing: LibrarySidebarSizing {
        var sizing = measuredSizing
        sizing.hasVerticalBar = hasVerticalBar
        return sizing
    }

    init(defaults: LibrarySidebarDefaults) {
        self.defaults = defaults
        _measuredSizing = State(initialValue: .unmeasured(defaults))
    }

    func body(content: Content) -> some View {
        content
            .environment(\.librarySidebarSizing, sizing)
            .onGeometryChange(for: LibrarySidebarSizing.self) { proxy in
                let divisions: [CGRect] = if #available(iOS 27.1, *) {
                    proxy.reservedRegions(kind: .division).map(\.frame)
                } else {
                    []
                }
                return LibrarySidebarSizing(
                    containerWidth: proxy.size.width,
                    divisions: divisions,
                    flatMaximumWidth: defaults.flatMaximumWidth
                )
            } action: { measuredSizing = $0 }
    }
}

private struct RailListDrag: Codable, Transferable {
    let rail: UUID
    let list: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "world.sree.snipsnap.rail-list", conformingTo: .data))
            .visibility(.ownProcess)
    }
}

struct RailListMove {
    let before: UUID?

    init?(from source: UUID, onto target: UUID, in ids: [UUID]) {
        guard source != target, source != SnipList.inboxID, target != SnipList.inboxID,
              let start = ids.firstIndex(of: source), let end = ids.firstIndex(of: target) else { return nil }
        // Moving down passes the target. Moving up inserts just before it.
        let next = start < end ? end + 1 : end
        before = ids.indices.contains(next) ? ids[next] : nil
    }
}

/// The library's list column beside the page card. It is a thin rail of marks, or a wider sidebar
/// that also shows names. Dragging horizontally anywhere on the column (or across its trailing
/// seam) grows and shrinks it directly; dragging small past the threshold collapses it to the rail.
/// With a hardware keyboard, the arrow keys move between its pages while no text is being edited,
/// and Control-Command-S toggles between the rail and named widths.
struct LibraryRailView: View {
    /// Rows keep this inset on both sides, so a mark stays put as the column widens.
    private static let inset: CGFloat = 12
    let model: IOSAppModel
    @Binding var sheet: AppSheet?
    let deleteList: (UUID) async -> Void
    @Environment(\.librarySidebarSizing) private var sizing
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.glassMenuPresentation) private var glassMenuPresentation
    @AppStorage private var prefersExpanded: Bool
    @AppStorage private var expandedWidth: LibrarySidebarExpandedWidth
    @State private var railWindow = RailWindowReference()
    @State private var dragTravel: CGFloat?
    @State private var lastDragDetent: LibrarySidebarSizing.DragDetent?
    @State private var scrollPosition = ScrollPosition()
    @State private var railID = UUID()
    @State private var savingOrder = false
    @State private var dropTarget: UUID?
    @ScaledMetric(relativeTo: .body) private var scaledNewListControlLength: CGFloat = 44
    private let newListStyle = NewListButtonStyle.current

    private var newListControlLength: CGFloat {
        max(44, scaledNewListControlLength)
    }

    private var newListIconSlotWidth: CGFloat {
        min(newListControlLength, RailButton<EmptyView>.length)
    }

    private var pinnedNewListHorizontalPadding: CGFloat {
        max(Self.inset, (LibrarySidebarSizing.railWidth - newListIconSlotWidth) / 2)
    }

    private var pinnedNewListLabelLeadingPadding: CGFloat {
        let titleOrigin = Self.inset + RailButton<EmptyView>.length + RailButton<EmptyView>.titleLeadingGap
        return max(RailButton<EmptyView>.titleLeadingGap, titleOrigin - (pinnedNewListHorizontalPadding + newListIconSlotWidth))
    }

    init(
        model: IOSAppModel, sheet: Binding<AppSheet?>, defaults: LibrarySidebarDefaults,
        deleteList: @escaping (UUID) async -> Void
    ) {
        self.model = model
        _sheet = sheet
        self.deleteList = deleteList
        _prefersExpanded = AppStorage(wrappedValue: defaults.showsNames, Self.storageKey("library-sidebar-expanded"))
        _expandedWidth = AppStorage(
            wrappedValue: defaults.expandedWidth, Self.storageKey("library-sidebar-expanded-width")
        )
    }

    /// UI-test runs each keep their own store, so one run's width choice can't leak into another.
    private static func storageKey(_ key: String) -> String {
#if DEBUG
        if let store = ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_STORE"] {
            return "\(key)-\(store)"
        }
#endif
        return key
    }

    private var settledWidth: CGFloat {
        sizing.width(isExpanded: prefersExpanded, expandedWidth: expandedWidth)
    }

    /// Resolved from the current sizing on every render, so a fold during a drag applies its new maximum.
    private var width: CGFloat {
        guard sizing.allowsExpansion, let dragTravel else { return settledWidth }
        return sizing.dragWidth(settledWidth + dragTravel)
    }

    private var nameOpacity: Double { LibrarySidebarSizing.nameOpacity(at: width) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                RailButton(
                    title: String(localized: "Clipboard"),
                    isSelected: model.selectedPage == .clipboard,
                    nameOpacity: nameOpacity,
                    action: { model.selectPage(.clipboard) }
                ) {
                    RailIcon(systemImage: "clipboard", color: .primary)
                }
                .id(LibraryPage.clipboard)
                .accessibilityIdentifier("clipboard-sidebar")

                if model.recoverySnapshot.needsAttentionCount > 0 {
                    needsAttention
                }

                Divider()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)

                ForEach(model.lists.enumerated(), id: \.element.id) { index, list in
                    listButton(list, at: index)
                        .id(LibraryPage.list(list.id))
                }

                if !newListStyle.isPinned {
                    newListButton
                }
            }
            // Leave room inside the scroll view for the selection's glass edge and shadow.
            .padding(.horizontal, Self.inset)
            .padding(.top, 18)
            .padding(.bottom, 12)
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .scrollPosition($scrollPosition)
        .scrollBounceBehavior(.basedOnSize)
        .containerCornerOffset(.top)
        .background {
            // Text editing keeps the arrow keys; elsewhere they move between pages like a sidebar list.
            Group {
                Group {
                    Button("Previous Page") { selectAdjacentPage(by: -1) }
                        .keyboardShortcut(.upArrow, modifiers: [])
                    Button("Next Page") { selectAdjacentPage(by: 1) }
                        .keyboardShortcut(.downArrow, modifiers: [])
                }
                .disabled(isPageChangeBlocked)
                if sizing.allowsExpansion {
                    Button(widthToggleTitle) { toggleWidth() }
                        .keyboardShortcut("s", modifiers: [.command, .control])
                }
            }
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            if newListStyle.isPinned {
                newListButton
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, newListStyle == .pinnedAddList ? pinnedNewListHorizontalPadding : Self.inset + 2)
                    .padding(.top, SnipSnapSpacing.relatedContent)
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .frame(width: width)
        .background {
            LibrarySidebarPanObserver(
                layoutDirection: layoutDirection,
                canBegin: { !isResizeBlocked },
                onPan: handlePan
            )
        }
        .background { RailWindowReader(reference: railWindow) }
        .onChange(of: sizing.allowsExpansion) { _, allowsExpansion in
            if !allowsExpansion {
                dragTravel = nil
                lastDragDetent = nil
            }
        }
        .accessibilityActions {
            if sizing.allowsExpansion {
                Button(widthToggleTitle) { toggleWidth() }
            }
        }
    }

    @ViewBuilder
    private func listButton(_ list: SnipList, at index: Int) -> some View {
        let row = RailButton(
            title: list.displayName,
            isSelected: model.selectedPage == .list(list.id),
            nameOpacity: nameOpacity,
            tint: list.accent.color,
            action: { model.selectPage(.list(list.id)) }
        ) {
            SnipListMarkView(list: list, diameter: 36, scalesWithText: false)
        }
        .accessibilityIdentifier("list-\(list.name)")
        .listContextActions(
            list: list,
            beforeDelete: model.haptics.invalidatePendingFeedback,
            edit: { model.editListInline(id: list.id) },
            delete: { Task { await deleteList(list.id) } }
        )
        if list.id == SnipList.inboxID || isReorderBlocked || savingOrder {
            row
        } else {
            let lists = model.lists
            row
                .draggable(RailListDrag(rail: railID, list: list.id))
                .dropDestination(for: RailListDrag.self) { items, _ in
                    guard items.count == 1, let item = items.first, item.rail == railID else { return }
                    moveList(item.list, onto: list.id)
                }
                .modifier(RailDropFeedback(id: list.id, target: $dropTarget))
                .accessibilityActions {
                    if index > 0, lists[index - 1].id != SnipList.inboxID {
                        Button("Move up") { moveList(list.id, onto: lists[index - 1].id) }
                    }
                    if index + 1 < lists.count {
                        Button("Move down") { moveList(list.id, onto: lists[index + 1].id) }
                    }
                }
        }
    }

    private func moveList(_ source: UUID, onto target: UUID) {
        guard !savingOrder, !isReorderBlocked,
              let move = RailListMove(from: source, onto: target, in: model.lists.map(\.id)) else { return }
        dropTarget = nil
        savingOrder = true
        Task {
            defer { savingOrder = false }
            _ = await model.moveList(id: source, before: move.before)
        }
    }

    /// A sheet, menu, search, or list edit owns the moment; switching pages under it would abandon that work.
    private var isPageChangeBlocked: Bool {
        isLibraryCovered || model.editingListID != nil
    }

    /// Order is separate from a list's draft, so an edit left on another page doesn't hold it up.
    private var isReorderBlocked: Bool {
        isLibraryCovered || (model.editingListID != nil && model.editingListID == model.selectedPage.listID)
    }

    private var isLibraryCovered: Bool {
        sheet != nil || glassMenuPresentation?.isPresented == true || model.newListMoveRequest != nil
            || model.isSearchPresented
    }

    private var isResizeBlocked: Bool {
        !sizing.allowsExpansion || sheet != nil || glassMenuPresentation?.isPresented == true
            || model.newListMoveRequest != nil
    }

    /// Arrow keys reach the rail even under a presented view, such as an attachment preview.
    private func selectAdjacentPage(by offset: Int) {
        guard railWindow.window?.rootViewController?.presentedViewController == nil,
              let page = model.pages.page(offset, from: model.selectedPage) else { return }
        model.selectPage(page)
        scrollPosition.scrollTo(id: page)
    }

    private var widthToggleTitle: LocalizedStringKey {
        prefersExpanded ? "Hide List Names" : "Show List Names"
    }

    private func toggleWidth() {
        withAnimation(settleAnimation) { prefersExpanded.toggle() }
    }

    private func handlePan(
        translation: CGSize,
        predictedTranslation: CGSize,
        state: UIGestureRecognizer.State
    ) {
        guard sizing.allowsExpansion else { return }
        let travel = widening(translation)
        switch state {
        case .began:
            let initialDetent = sizing.dragDetent(at: settledWidth)
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                dragTravel = travel
            }
            let currentDetent = sizing.dragDetent(at: sizing.dragWidth(settledWidth + travel))
            if currentDetent != initialDetent {
                model.haptics.emit(.selection, for: model.haptics.beginInteraction())
            }
            lastDragDetent = currentDetent
        case .changed where dragTravel != nil:
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                dragTravel = travel
            }
            let currentDetent = sizing.dragDetent(at: sizing.dragWidth(settledWidth + travel))
            if let lastDragDetent, currentDetent != lastDragDetent {
                model.haptics.emit(.selection, for: model.haptics.beginInteraction())
            }
            lastDragDetent = currentDetent
        case .ended where dragTravel != nil:
            lastDragDetent = nil
            settle(travel: travel, predictedTravel: widening(predictedTranslation))
        case .cancelled, .failed:
            lastDragDetent = nil
            if let activeTravel = dragTravel {
                settle(travel: activeTravel, predictedTravel: activeTravel)
            }
        default:
            break
        }
    }

    /// Window coordinates don't mirror, so a right-to-left column widens as the finger moves left.
    private func widening(_ translation: CGSize) -> CGFloat {
        layoutDirection == .rightToLeft ? -translation.width : translation.width
    }

    private func settle(travel: CGFloat, predictedTravel: CGFloat) {
        let current: LibrarySidebarSizing.Outcome = prefersExpanded ? .expanded(expandedWidth) : .rail
        let outcome = sizing.outcome(
            predictedWidth: settledWidth + predictedTravel, travel: travel, current: current
        )
        withAnimation(settleAnimation) {
            if outcome != current {
                switch outcome {
                case .rail:
                    prefersExpanded = false
                case .expanded(let settled):
                    expandedWidth = settled
                    prefersExpanded = true
                }
            }
            dragTravel = nil
        }
    }

    private var settleAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.35, bounce: 0.15)
    }

    private var needsAttention: some View {
        RailButton(
            title: String(localized: "Needs attention"),
            isSelected: false,
            nameOpacity: nameOpacity,
            count: model.recoverySnapshot.needsAttentionCount,
            action: { sheet = .recoveryCenter }
        ) {
            RailIcon(systemImage: "exclamationmark.bubble", color: .primary)
        }
        .accessibilityValue(Text(model.recoverySnapshot.needsAttentionCount, format: .number))
        .accessibilityIdentifier("needs-attention")
    }

    private var newListButton: some View {
        Group {
            if newListStyle == .pinnedAddList {
                Button {
                    Task { await model.openNewList() }
                } label: {
                    HStack(spacing: 0) {
                        Image(systemName: newListStyle.systemImage)
                            .font(.system(size: 18, weight: .medium))
                            .frame(width: newListIconSlotWidth, height: newListControlLength)
                        Text("New List")
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.leading, pinnedNewListLabelLeadingPadding)
                            .padding(.trailing, 16)
                            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: newListControlLength, alignment: .leading)
                            .clipped()
                            .opacity(nameOpacity)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Capsule())
                .help("New List")
                .accessibilityLabel("New List")
                .accessibilityShowsLargeContentViewer {
                    Label("New List", systemImage: newListStyle.systemImage)
                }
            } else if newListStyle.isPinned {
                Button {
                    Task { await model.openNewList() }
                } label: {
                    Image(systemName: newListStyle.systemImage)
                        .font(.system(size: 22, weight: .medium))
                        .frame(width: 52, height: 52)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Circle())
                .help("New List")
                .accessibilityLabel("New List")
                .accessibilityShowsLargeContentViewer {
                    Label("New List", systemImage: newListStyle.systemImage)
                }
            } else {
                RailButton(
                    title: String(localized: "New List"),
                    isSelected: false,
                    nameOpacity: nameOpacity,
                    action: { Task { await model.openNewList() } }
                ) {
                    RailIcon(systemImage: newListStyle.systemImage, color: .secondary)
                }
            }
        }
        .accessibilityIdentifier("new-list")
#if DEBUG
        .anchorPreference(key: DevelopmentMenuBoundsKey.self, value: .bounds) { $0 }
#endif
    }
}

private struct RailDropFeedback: ViewModifier {
    let id: UUID
    @Binding var target: UUID?

    func body(content: Content) -> some View {
        if #available(iOS 27, *) {
            content
                .dragConfiguration(.init(allowMove: true))
                .dropConfiguration { _ in .init(operation: .move) }
                .onDropSessionUpdated { session in
                    switch session.phase {
                    case .entering, .active: target = id
                    default: if target == id { target = nil }
                    }
                }
                .overlay {
                    if target == id { Capsule().strokeBorder(.tint, lineWidth: 2) }
                }
        } else {
            content
        }
    }
}

/// A row of the list column: the mark, then the name once the column is wide enough to show it.
private struct RailButton<Mark: View>: View {
    static var length: CGFloat { 56 }
    static var titleLeadingGap: CGFloat { 4 }
    let title: String
    let isSelected: Bool
    let nameOpacity: Double
    var tint: Color = SnipSnapTheme.listSelectionGlassTint
    var count: Int?
    let action: () -> Void
    @ViewBuilder let mark: () -> Mark

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                mark()
                    .frame(width: Self.length, height: Self.length)
                    .overlay(alignment: .topTrailing) {
                        if let count {
                            CountBadge(count: count)
                                .offset(x: -7, y: 7)
                                .opacity(1 - nameOpacity)
                        }
                    }
                // A zero-width minimum, a height cap until the name is fully shown, and the clip let
                // the rail hide the name without growing the row or spilling onto the card.
                HStack(spacing: 8) {
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if let count { CountBadge(count: count) }
                }
                .padding(.leading, Self.titleLeadingGap)
                .padding(.trailing, 12)
                .frame(
                    minWidth: 0, maxWidth: .infinity,
                    maxHeight: nameOpacity < 1 ? Self.length : nil,
                    alignment: .leading
                )
                .clipped()
                .opacity(nameOpacity)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isSelected { SnipListRailLens(color: tint) }
            }
            .contentShape([.interaction, .contextMenuPreview, .hoverEffect, .dragPreview], Capsule())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityShowsLargeContentViewer {
            Label { Text(title) } icon: { mark() }
        }
    }
}

private struct CountBadge: View {
    let count: Int

    var body: some View {
        Text(count, format: .number)
            .lineLimit(1)
            .fixedSize()
            .appFont(.caption2, weight: .semibold)
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(.red, in: Capsule())
    }
}

private struct RailIcon: View {
    let systemImage: String
    let color: Color

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(color)
    }
}

private final class RailWindowReference {
    weak var window: UIWindow?
}

private struct RailWindowReader: UIViewRepresentable {
    let reference: RailWindowReference

    func makeUIView(context: Context) -> LibrarySidebarPanObserver.AttachmentView {
        let view = LibrarySidebarPanObserver.AttachmentView()
        view.onWindowChange = { [reference] in reference.window = $0 }
        return view
    }

    func updateUIView(_ view: LibrarySidebarPanObserver.AttachmentView, context: Context) {}
}

/// Recognizes horizontal resize drags starting anywhere on the library sidebar (or just across
/// its trailing seam) while letting vertical drags scroll the sidebar and taps/long-presses
/// reach its rows.
struct LibrarySidebarPanObserver: UIViewRepresentable {
    /// How far past the sidebar's trailing edge a resize drag may also begin, over the card seam.
    static let seamOverhang: CGFloat = 16
    static let velocityProjection: CGFloat = 0.2

    let layoutDirection: LayoutDirection
    let canBegin: () -> Bool
    let onPan: (_ translation: CGSize, _ predictedTranslation: CGSize, _ state: UIGestureRecognizer.State) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(layoutDirection: layoutDirection, canBegin: canBegin, onPan: onPan)
    }

    func makeUIView(context: Context) -> AttachmentView {
        let view = AttachmentView()
        context.coordinator.attachmentView = view
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateUIView(_ view: AttachmentView, context: Context) {
        context.coordinator.layoutDirection = layoutDirection
        context.coordinator.canBegin = canBegin
        context.coordinator.onPan = onPan
    }

    static func dismantleUIView(_ view: AttachmentView, coordinator: Coordinator) {
        coordinator.attach(to: nil)
    }

    final class AttachmentView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var layoutDirection: LayoutDirection
        var canBegin: () -> Bool
        var onPan: (CGSize, CGSize, UIGestureRecognizer.State) -> Void
        weak var attachmentView: UIView?
        private weak var attachedWindow: UIWindow?
        private var recognizer: UIPanGestureRecognizer?
        private var touchStart: CGPoint?
        private var isTracking = false
        private var wasInterrupted = false

        init(
            layoutDirection: LayoutDirection,
            canBegin: @escaping () -> Bool,
            onPan: @escaping (CGSize, CGSize, UIGestureRecognizer.State) -> Void
        ) {
            self.layoutDirection = layoutDirection
            self.canBegin = canBegin
            self.onPan = onPan
        }

        static func hitRect(
            for railFrame: CGRect,
            layoutDirection: LayoutDirection,
            seamOverhang: CGFloat = LibrarySidebarPanObserver.seamOverhang
        ) -> CGRect {
            guard !railFrame.isEmpty else { return .null }
            return switch layoutDirection {
            case .leftToRight:
                CGRect(
                    x: railFrame.minX,
                    y: railFrame.minY,
                    width: railFrame.width + seamOverhang,
                    height: railFrame.height
                )
            case .rightToLeft:
                CGRect(
                    x: railFrame.minX - seamOverhang,
                    y: railFrame.minY,
                    width: railFrame.width + seamOverhang,
                    height: railFrame.height
                )
            @unknown default:
                CGRect(
                    x: railFrame.minX,
                    y: railFrame.minY,
                    width: railFrame.width + seamOverhang,
                    height: railFrame.height
                )
            }
        }

        static func isHorizontalMovement(_ movement: CGPoint) -> Bool {
            abs(movement.x) > abs(movement.y)
        }

        /// Native context menus and toolbar menus present in window-level overlay containers
        /// outside the root view controller's hierarchy; ignore touches landing on them.
        static func isTouchInRootHierarchy(_ touchView: UIView?, rootView: UIView?) -> Bool {
            guard let touchView, let rootView else { return false }
            return touchView.isDescendant(of: rootView)
        }

        func attach(to window: UIWindow?) {
            guard attachedWindow !== window else { return }
            if let recognizer { attachedWindow?.removeGestureRecognizer(recognizer) }
            recognizer = nil
            attachedWindow = window
            touchStart = nil
            isTracking = false
            wasInterrupted = false
            guard let window else { return }
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handle(_:)))
            recognizer.cancelsTouchesInView = true
            recognizer.maximumNumberOfTouches = 1
            recognizer.delegate = self
            window.addGestureRecognizer(recognizer)
            self.recognizer = recognizer
        }

        @objc private func handle(_ recognizer: UIPanGestureRecognizer) {
            guard let window = recognizer.view as? UIWindow, isTracking else { return }
            let translation = recognizer.translation(in: window)
            let velocity = recognizer.velocity(in: window)
            let isInterrupted = window.rootViewController?.presentedViewController != nil
                || (recognizer.state != .began && wasInterrupted)
            wasInterrupted = isInterrupted
            let projected = CGSize(
                width: translation.x + velocity.x * LibrarySidebarPanObserver.velocityProjection,
                height: translation.y + velocity.y * LibrarySidebarPanObserver.velocityProjection
            )
            onPan(
                CGSize(width: translation.x, height: translation.y),
                projected,
                isInterrupted ? .cancelled : recognizer.state
            )
            if recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed {
                touchStart = nil
                isTracking = false
                wasInterrupted = false
            }
        }

        private func currentHitRect(in window: UIWindow) -> CGRect? {
            guard let attachmentView,
                  attachmentView.window === window,
                  window.rootViewController?.presentedViewController == nil,
                  canBegin() else { return nil }
            let railFrame = attachmentView.convert(attachmentView.bounds, to: window)
            let rect = Self.hitRect(for: railFrame, layoutDirection: layoutDirection)
            return rect.isNull ? nil : rect
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            touchStart = nil
            guard let window = attachedWindow,
                  Self.isTouchInRootHierarchy(touch.view, rootView: window.rootViewController?.view),
                  let hitRect = currentHitRect(in: window) else { return false }
            let location = touch.location(in: window)
            guard hitRect.contains(location) else { return false }
            touchStart = location
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            isTracking = false
            wasInterrupted = false
            defer { if !isTracking { touchStart = nil } }
            guard let recognizer = gestureRecognizer as? UIPanGestureRecognizer,
                  let window = attachedWindow,
                  let hitRect = currentHitRect(in: window) else { return false }
            let translation = recognizer.translation(in: window)
            let velocity = recognizer.velocity(in: window)
            let location = recognizer.location(in: window)
            let start = touchStart ?? CGPoint(x: location.x - translation.x, y: location.y - translation.y)
            guard hitRect.contains(start) else { return false }
            // A physical device can report zero translation at shouldBegin.
            let initialMovement = velocity == .zero ? translation : velocity
            guard Self.isHorizontalMovement(initialMovement) else { return false }
            isTracking = true
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool { false }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // The detail's downward keyboard gesture must yield to a horizontal pan from the seam.
            otherGestureRecognizer.name == SnipCollectionView.composerKeyboardDismissGestureName
                || isScrollPan(otherGestureRecognizer)
        }

        private func isScrollPan(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let scrollView = recognizer.view as? UIScrollView else { return false }
            return recognizer === scrollView.panGestureRecognizer
        }
    }
}
