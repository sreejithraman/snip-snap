import SnipSnapCore
import SwiftUI
import UIKit

enum ListEdgeCueLayout {
    enum Kind { case add, cancel }

    static func stretch(progress: CGFloat) -> CGFloat {
        32 * sin(.pi * progress)
    }

    static func centerX(
        for kind: Kind, in width: CGFloat, progress: CGFloat,
        layoutDirection: LayoutDirection
    ) -> CGFloat {
        let atLeadingEdge = kind == .cancel
        let edgeInset = ListAddCueLayout.edgeInset + stretch(progress: progress) / 2
        let inset = -edgeInset
        return (layoutDirection == .rightToLeft) == atLeadingEdge ? width - inset : inset
    }
}

struct CompactLibraryPageStack: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.glassMenuPresentation) private var glassMenuPresentation
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var visitedPages: Set<LibraryPage> = []
    @State private var swipeBlockingPages: Set<LibraryPage> = []
    @State private var interactionState = PageInteractionState()
    @State private var hasVerticalBar = VerticalBarProbe.sceneHasVerticalBar
    @State private var barTitle = SharedBarTitleState()

    private final class PageInteractionState {
        var selectionDock = CGRect.zero
        // Gesture bookkeeping does not affect rendering or invalidate mounted pages.
        var pagePanMayStart = false
    }
    let model: IOSAppModel
    let clipboard: IOSClipboardModel
    let clipboardViewState: ClipboardViewState
    let copyShare: IOSCopyShareCoordinator
    @Binding var sheet: AppSheet?
    @Binding var editMode: EditMode
    let motionState: ListPageMotionState
    let isComposerFocused: Bool
    let dismissComposerKeyboard: () -> Void
    let cancelNewList: (UUID) async -> Bool
    let libraryActions: LibraryActionsMenu
    /// Reports where each page's content starts below its navigation bar, in global coordinates.
    let contentTopChanged: (LibraryPage, CGFloat) -> Void

    // Native scroll and navigation state survives only while the page stays mounted.
    // Motion decides visibility; the current library bounds the retained lifetime.
    private var mountedPages: [LibraryPage] {
        model.pages.filter { visitedPages.contains($0) || $0 == model.selectedPage }
    }

    var body: some View {
        GeometryReader { safeArea in
            let pageSafeArea = EdgeInsets(
                top: 0, leading: safeArea.safeAreaInsets.leading,
                bottom: 0, trailing: safeArea.safeAreaInsets.trailing
            )
            // Pages span the screen edges, keeping rows behind the bottom glass. Each page
            // restores the side insets for its native layout.
            GeometryReader { proxy in
                NavigationStack {
                    ListPageMotionStage(
                        state: motionState, pages: model.pages, selectedPage: model.selectedPage,
                        isSearchPresented: model.isSearchPresented,
                        width: proxy.size.width,
                        safeArea: pageSafeArea,
                        content: mountedPages.map { page in
                            MountedListPage(
                                id: page,
                                content: libraryPage(page, isActivePage: page == model.selectedPage)
                                    .safeAreaPadding(pageSafeArea)
                            )
                        },
                        retainedPagesChanged: { pages in
                            visitedPages.formUnion(pages)
                            visitedPages.formIntersection(model.pages)
                        }
                    )
                    // The stack places its content below the top inset; pages fill the rest.
                    .frame(width: proxy.size.width)
                    .frame(maxHeight: .infinity)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("library-pages")
                    .background {
                        SideSafeAreaRelease(sides: pageSafeArea)
                            .accessibilityHidden(true)
                    }
                    .modifier(StackBottomClearance(bottomSafeArea: safeArea.safeAreaInsets.bottom))
                    .modifier(SharedBarTitle(
                        title: sharedTitle, color: sharedTitleColor, hasVerticalBar: hasVerticalBar,
                        page: model.selectedPage, state: barTitle, motionState: motionState
                    ))
                    .toolbar { sharedBarControls }
                }
                // Search covers the bar.
                .accessibilityHidden(model.isSearchPresented)
                .background {
                    VerticalBarProbe(hasVerticalBar: $hasVerticalBar)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
                .background {
                    ListPagePanObserver(
                        canBegin: { direction in canPanPage(direction: direction) },
                        canBeginAt: { point in
                            !model.isSelectingSnips || !interactionState.selectionDock.contains(point)
                        },
                        onPan: { direction, translation, predictedTranslation, phase in
                            handlePagePan(
                                direction: direction,
                                translation: translation,
                                predictedTranslation: predictedTranslation,
                                phase: phase,
                                pageWidth: proxy.size.width
                            )
                        }
                    )
                }
                .overlay {
                    if model.isSearchPresented {
                        searchPage(bottomSafeArea: safeArea.safeAreaInsets.bottom)
                            .safeAreaPadding(pageSafeArea)
                    }
                }
            }
            .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
        }
        .onChange(of: model.pages) { _, pages in
            visitedPages.formIntersection(pages)
            swipeBlockingPages.formIntersection(pages)
        }
    }

    private func libraryPage(_ page: LibraryPage, isActivePage: Bool) -> some View {
        Group {
            switch page {
            case .clipboard:
                IOSClipboardView(
                    model: clipboard,
                    libraryModel: model,
                    copyShare: copyShare,
                    syncedContentSettings: libraryActions.syncedContentSettings,
                    syncNow: libraryActions.syncNow,
                    sheet: $sheet,
                    settings: { sheet = .settings },
                    isActivePage: isActivePage,
                    viewState: clipboardViewState
                )
            case .list(let listID):
                SnipCollectionView(
                    model: model,
                    clipboard: clipboard,
                    copyShare: copyShare,
                    sheet: $sheet,
                    layout: .compactStack,
                    listID: listID,
                    isActivePage: isActivePage,
                    editMode: $editMode,
                    cancelNewList: cancelNewList,
                    blocksPageSwipe: swipeBlockedBinding(for: page),
                    selectionDockFrameChanged: { interactionState.selectionDock = $0 },
                    dismissComposerKeyboard: dismissComposerKeyboard,
                    libraryActions: libraryActions
                )
            }
        }
        #if DEBUG
        .background {
            if ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_PAGE_LAYOUT"] == "1",
               case .list(let id) = page,
               let list = model.lists.first(where: { $0.id == id }) {
                PageLayoutUITestProbe(name: list.name)
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                    .allowsHitTesting(false)
            }
        }
        #endif
        .background {
            if isActivePage && !model.isSearchPresented {
                NavigationBarScrollTarget { [barTitle] scrolledAway in
                    let scrolledPage = scrolledAway ? page : nil
                    if barTitle.scrolledAwayPage != scrolledPage { barTitle.scrolledAwayPage = scrolledPage }
                }
                .accessibilityHidden(true)
            }
        }
        // The page runs under the shared navigation bar, so its content starts below the bar's inset.
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY + $0.safeAreaInsets.top } action: {
            contentTopChanged(page, $0)
        }
    }

    /// The selected page's controls. The stack owns them, so the bar keeps its buttons while
    /// pages slide, and lists, whose controls match, keep the same ones. The Clipboard's differ.
    @ToolbarContentBuilder
    private var sharedBarControls: some ToolbarContent {
        if !model.isSearchPresented {
            PageControlsGroup(
                recedes: isEditingSelectedList,
                viewOptions: selectedViewOptions,
                libraryActions: selectedLibraryActions
            )
        }
    }

    private var isEditingSelectedList: Bool {
        if case .list(let id) = model.selectedPage { model.editingListID == id } else { false }
    }

    @ViewBuilder
    private var selectedViewOptions: some View {
        switch model.selectedPage {
        case .clipboard: ClipboardViewOptionsMenu(viewState: clipboardViewState)
        case .list: ListViewOptionsMenu(model: model)
        }
    }

    @ViewBuilder
    private var selectedLibraryActions: some View {
        switch model.selectedPage {
        case .clipboard:
            ClipboardActionsMenu(
                model: clipboard, libraryModel: model,
                syncedContentSettings: libraryActions.syncedContentSettings,
                syncNow: libraryActions.syncNow, settings: { sheet = .settings },
                anchorsDevelopmentBadge: libraryActions.anchorsDevelopmentBadge
            )
        case .list:
            // Selecting snips puts their actions in the dock instead.
            if !editMode.isEditing {
                libraryActions.disabled(model.isPerformingGatheredAction)
            }
        }
    }

    private var sharedTitle: String {
        switch model.selectedPage {
        case .clipboard: String(localized: "Clipboard")
        case .list: isEditingSelectedList ? "" : model.selectedList.name
        }
    }

    private var sharedTitleColor: Color {
        model.selectedPage == .clipboard ? .primary : model.selectedList.accent.color
    }

    // Search has its own navigation bar so UIKit can present it without relayout of the source title.
    private func searchPage(bottomSafeArea: CGFloat) -> some View {
        NavigationStack {
            GeometryReader { geometry in
                LibrarySearchView(model: model, clipboard: clipboard, copyShare: copyShare, keepsResultsListMounted: true)
                    .disabled(model.selectedPage != .clipboard && model.isPerformingGatheredAction)
                    .safeAreaPadding(.bottom, max(0, bottomSafeArea - geometry.safeAreaInsets.bottom))
                    .libraryToast(
                        model: model,
                        isHidden: sheet != nil || model.newListMoveRequest != nil || model.errorDetails != nil
                    )
                    .background { CompactLibrarySearchHost(model: model) }
                    .toolbar { DefaultToolbarItem(kind: .search, placement: .bottomBar) }
            }
        }
    }

    private func swipeBlockedBinding(for page: LibraryPage) -> Binding<Bool> {
        Binding(
            get: { swipeBlockingPages.contains(page) },
            set: { blocked in
                if blocked {
                    swipeBlockingPages.insert(page)
                } else {
                    swipeBlockingPages.remove(page)
                }
            }
        )
    }

    private var motion: ListPageMotion {
        get { motionState.value }
        nonmutating set { motionState.value = newValue }
    }

    private func handlePagePan(
        direction: ListPagePanDirection,
        translation: CGSize,
        predictedTranslation: CGSize?,
        phase: UIGestureRecognizer.State,
        pageWidth: CGFloat
    ) {
        guard canPanPage(direction: direction) else {
            if phase != .began {
                interactionState.pagePanMayStart = false
                motion.cancelPageDrag(reduceMotion: reduceMotion, at: Date())
            }
            return
        }
        let inwardTranslation = direction.clamped(translation)
        let cancelTarget = newListSwipeBackTarget(for: direction)
        switch phase {
        case .began, .changed:
            if phase == .began {
                interactionState.pagePanMayStart = true
                if cancelTarget != nil {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                    to: nil, from: nil, for: nil)
                }
            }
            let previousCreationProgress = motion.pageCreationProgress
            let previousCancelProgress = motion.newListCancelProgress
            motion.updatePageDrag(
                translation: inwardTranslation,
                selectedPage: model.selectedPage,
                pages: model.pages,
                pageWidth: pageWidth,
                layoutDirection: layoutDirection,
                // The .began event may have no translation; start on its first horizontal update.
                isStart: interactionState.pagePanMayStart,
                cancelTo: cancelTarget,
                at: Date()
            )
            if motion.isDragging { interactionState.pagePanMayStart = false }
            if previousCreationProgress < 1, motion.pageCreationProgress >= 1 {
                model.haptics.emit(.snap, for: model.haptics.beginInteraction())
            }
            if previousCancelProgress < 1, motion.newListCancelProgress >= 1 {
                model.haptics.emit(.snap, for: model.haptics.beginInteraction())
            }
        case .ended:
            interactionState.pagePanMayStart = false
            guard let dragPages = motion.transition?.pages, dragPages == model.pages else {
                motion.interrupt()
                return
            }
            guard let release = motion.releasePageDrag(
                translation: inwardTranslation,
                predictedEndTranslation: direction.clamped(predictedTranslation ?? translation),
                reduceMotion: reduceMotion,
                at: Date()
            ) else { return }
            switch release {
            case .createList:
                break // The completed settlement starts creation in the root view.
            case .cancelNewList:
                break // Cancel after the reverse page settlement finishes.
            case .select(let destination):
                guard dragPages.indices.contains(destination), dragPages[destination] != model.selectedPage else { return }
                model.selectPage(dragPages[destination])
                model.haptics.emit(.selection, for: model.haptics.beginInteraction())
            }
        default:
            interactionState.pagePanMayStart = false
            motion.cancelPageDrag(reduceMotion: reduceMotion, at: Date())
        }
    }

    private func newListSwipeBackTarget(for direction: ListPagePanDirection) -> LibraryPage? {
        let backDirection: ListPagePanDirection = layoutDirection == .rightToLeft ? .left : .right
        let destination = model.newListCancellationPage
        guard direction == backDirection,
              let id = model.newListID,
              model.editingListID == id,
              !model.isListDraftSaving(id: id),
              model.selectedPage == .list(id),
              destination != .list(id), model.pages.contains(destination) else { return nil }
        return destination
    }

    private func canPanPage(direction: ListPagePanDirection) -> Bool {
        let isEditingVisiblePage = model.editingListID.map { $0 == model.selectedPage.listID } ?? false
        guard !(glassMenuPresentation?.isPresented ?? false), !model.isManagingLists, !model.isSearchPresented, sheet == nil,
              (!editMode.isEditing || model.isSelectingSnips),
              !isComposerFocused,
              motion.transition?.settlement == nil,
              !motion.isCreatingFromEdge,
              !motion.isSelectorDragging,
              !swipeBlockingPages.contains(model.selectedPage) else { return false }
        if isEditingVisiblePage { return newListSwipeBackTarget(for: direction) != nil }
        return model.pages.count > 1 && model.pages.contains(model.selectedPage)
    }

}

/// NavigationStack resets ancestor bottom insets; this keeps its own bar clearance.
private struct StackBottomClearance: ViewModifier {
    let bottomSafeArea: CGFloat

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            content.safeAreaPadding(.bottom, max(0, bottomSafeArea - geometry.safeAreaInsets.bottom))
        }
    }
}

/// Each page shows its title in its own content, so it slides and scrolls with the page. The bar
/// keeps the name for accessibility and shows it inline once the title scrolls under the bar. A
/// vertical bar has no inline title, and an empty title would still take a row there.
private struct SharedBarTitle: ViewModifier {
    let title: String
    let color: Color
    let hasVerticalBar: Bool
    let page: LibraryPage
    let state: SharedBarTitleState
    let motionState: ListPageMotionState

    func body(content: Content) -> some View {
        content
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(removing: hasVerticalBar ? .title : nil)
            .toolbar {
                if !hasVerticalBar {
                    ToolbarItem(placement: .principal) {
                        InlinePageTitle(title: title, color: color, page: page, state: state, motionState: motionState)
                    }
                }
            }
    }
}

/// Which page's title has scrolled under the bar. Only the inline title reads it, so scrolling
/// past the title updates the bar alone.
@MainActor @Observable
private final class SharedBarTitleState {
    var scrolledAwayPage: LibraryPage?
}

/// The selected page's name in the bar. Pages carry their own titles while they move, so this one
/// stays out of the way until they settle.
private struct InlinePageTitle: View {
    let title: String
    let color: Color
    let page: LibraryPage
    let state: SharedBarTitleState
    let motionState: ListPageMotionState

    var body: some View {
        let isShown = state.scrolledAwayPage == page && !motionState.isMoving
        Text(title)
            .appFont(.headline)
            .foregroundStyle(color)
            .lineLimit(1)
            .opacity(isShown ? 1 : 0)
            .animation(.easeOut(duration: 0.15), value: isShown)
            .accessibilityIdentifier("inline-page-title")
            .accessibilityHidden(!isShown)
    }
}

/// The shared navigation bar follows one scroll view for its scroll-edge appearance and edge
/// effect, so the selected page hands it its list. It also reports when the page's title, the
/// list's first row, has scrolled under the bar.
private struct NavigationBarScrollTarget: UIViewRepresentable {
    let titleScrolledAwayChanged: (Bool) -> Void

    func makeUIView(context: Context) -> TargetView {
        TargetView()
    }

    func updateUIView(_ view: TargetView, context: Context) {
        view.titleScrolledAwayChanged = titleScrolledAwayChanged
        view.bind()
    }

    final class TargetView: UIView {
        var titleScrolledAwayChanged: ((Bool) -> Void)?
        private weak var list: UICollectionView?
        private weak var controller: UIViewController?
        private var offsetObservation: NSKeyValueObservation?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            window == nil ? unbind() : bind()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            bind()
        }

        func bind() {
            guard let window, let controller = barController(),
                  let list = self.list.flatMap({ $0.window === window ? $0 : nil }) ?? enclosingPageList()
            else { return }
            self.controller = controller
            if controller.contentScrollView(for: .top) !== list {
                controller.setContentScrollView(list, for: .top)
            }
            guard list !== self.list else { return }
            self.list = list
            offsetObservation = list.observe(\.contentOffset, options: [.initial]) { [weak self] list, _ in
                MainActor.assumeIsolated { self?.report(list) }
            }
        }

        /// Hands the bar back once this page no longer leads it, as when Search covers it.
        func unbind() {
            if let controller, let list, controller.contentScrollView(for: .top) === list {
                controller.setContentScrollView(nil, for: .top)
            }
            offsetObservation = nil
            list = nil
        }

        private func report(_ list: UICollectionView) {
            guard list.numberOfSections > 0, list.numberOfItems(inSection: 0) > 0,
                  let title = list.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)) else { return }
            titleScrolledAwayChanged?(list.contentOffset.y + list.adjustedContentInset.top >= title.frame.maxY)
        }
    }
}

/// Pages slide by moving their frames, and a scroll view reaches into whatever side safe area
/// its frame touches: a sliding list would stretch, and lay out, every frame. So the stack's
/// pages bring their own side insets, and the bar's root controller drops the screen's.
private struct SideSafeAreaRelease: UIViewRepresentable {
    let sides: EdgeInsets

    func makeUIView(context: Context) -> ReleaseView {
        ReleaseView()
    }

    func updateUIView(_ view: ReleaseView, context: Context) {
        let (left, right) = context.environment.layoutDirection == .rightToLeft
            ? (sides.trailing, sides.leading) : (sides.leading, sides.trailing)
        view.release = (left: -left, right: -right)
    }

    final class ReleaseView: UIView {
        var release: (left: CGFloat, right: CGFloat) = (0, 0) {
            didSet { apply() }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            apply()
        }

        // SwiftUI rewrites the controller's insets for the bottom controls. This view spans the
        // stage, so its own insets change with them; restore the sides.
        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            apply()
        }

        /// Only the sides: SwiftUI passes the bottom controls' clearance through the other edges.
        private func apply() {
            guard let controller = barController() else { return }
            var insets = controller.additionalSafeAreaInsets
            guard insets.left != release.left || insets.right != release.right else { return }
            insets.left = release.left
            insets.right = release.right
            controller.additionalSafeAreaInsets = insets
        }
    }
}

extension UIView {
    /// The navigation stack's root controller, which owns the bar's content scroll view.
    fileprivate func barController() -> UIViewController? {
        var responder: UIResponder? = next
        while let current = responder {
            if let controller = current as? UIViewController, let navigation = controller.navigationController {
                return navigation.topViewController
            }
            responder = current.next
        }
        return nil
    }

    /// The list of the page this view sits in, for a view in the page's background: the nearest
    /// collection view that spans this view's center.
    func enclosingPageList() -> UICollectionView? {
        guard let window else { return nil }
        let center = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: window)
        func find(in view: UIView) -> UICollectionView? {
            if let list = view as? UICollectionView,
               list.convert(list.bounds, to: window).minX <= center.x,
               list.convert(list.bounds, to: window).maxX >= center.x {
                return list
            }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        var ancestor = superview
        while let current = ancestor {
            if let list = find(in: current) { return list }
            ancestor = current.superview
        }
        return nil
    }
}

// Construct content above the motion reader so drag samples move each page's offset
// without rebuilding the collection and action closures inside it.
private struct MountedListPage<Content: View>: Identifiable {
    let id: LibraryPage
    let content: Content
}

private struct ListPageMotionStage<PageContent: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    let state: ListPageMotionState
    let pages: [LibraryPage]
    let selectedPage: LibraryPage
    let isSearchPresented: Bool
    let width: CGFloat
    let safeArea: EdgeInsets
    let content: [MountedListPage<PageContent>]
    let retainedPagesChanged: ([LibraryPage]) -> Void

    var body: some View {
        ListPageFrameReader(state: state, pages: pages, selectedPage: selectedPage) { frame in
            let motion = state.value
            let creationCueProgress = frame.creationProgress(
                dragProgress: motion.pageCreationProgress,
                holdsAtAdd: motion.isCreatingFromEdge || motion.transition?.settlement?.createsList == true
            )
            let cancelSource = frame.directEntrance?.source ?? frame.pages.last
            // Layers: destination, cancel source, then cues. Cues draw over their page's
            // safe-area margin, which a full-width page covers.
            ZStack {
                if !reduceMotion, creationCueProgress > 0, frame.directEntrance == nil {
                    edgeCue(kind: .add, progress: creationCueProgress, offset: frame.pages.last.map {
                        frame.offset(for: $0, width: width, layoutDirection: layoutDirection, reduceMotion: reduceMotion)
                    } ?? 0)
                    .zIndex(2)
                }
                if !reduceMotion, frame.edgeCancelProgress > 0 {
                    edgeCue(kind: .cancel, progress: frame.edgeCancelProgress, offset: cancelSource.map {
                        frame.offset(for: $0, width: width, layoutDirection: layoutDirection, reduceMotion: reduceMotion)
                    } ?? 0)
                    .zIndex(2)
                }
                ForEach(content) { page in
                    let isRetained = frame.retainedPages.contains(page.id)
                    let isInteractive = !frame.isMoving && page.id == selectedPage && !isSearchPresented
                    let pageOffset = isRetained ? frame.offset(
                        for: page.id, width: width,
                        layoutDirection: layoutDirection, reduceMotion: reduceMotion
                    ) : width * 2
                    page.content
                        .offset(x: pageOffset)
                        .opacity(isRetained ? frame.opacity(for: page.id, reduceMotion: reduceMotion) : 0)
                        .accessibilityHidden(!isInteractive)
                        // The pages share one bar, which the stack fills for the selected page.
                        .environment(\.pageNavigationBar, .shared)
                        .disabled(!isRetained)
                        .allowsHitTesting(isInteractive)
                        .zIndex(!reduceMotion && frame.edgeCancelProgress > 0 && page.id == cancelSource ? 1 : 0)
                }
            }
            .onChange(of: frame.retainedPages, initial: true) { _, pages in
                retainedPagesChanged(pages)
            }
        }
    }

    private func edgeCue(kind: ListEdgeCueLayout.Kind, progress: CGFloat, offset: CGFloat) -> some View {
        let stretch = ListEdgeCueLayout.stretch(progress: progress)
        let armed = progress >= 1
        return GeometryReader { proxy in
            Image(systemName: kind == .add ? "plus" : "xmark")
                .font(.system(size: 30, weight: .semibold))
                .frame(width: ListAddCueLayout.diameter + stretch, height: ListAddCueLayout.diameter)
                .background(Color.primary.opacity(0.10), in: Capsule())
                .overlay { Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5) }
                .scaleEffect(armed ? ListAddCueLayout.armedScale : 1)
                .animation(.spring(duration: 0.24, bounce: 0.22), value: armed)
                .opacity(Double(min(1, progress * 1.5)))
                .position(
                    x: ListEdgeCueLayout.centerX(
                        for: kind, in: proxy.size.width, progress: progress,
                        layoutDirection: layoutDirection
                    ),
                    y: proxy.size.height / 2
                )
        }
        // Anchor and clip to the fixed safe rectangle, so a cue slides in from the safe edge
        // as it does from a zero-inset screen edge. `position` ignores the safe area.
        .offset(x: offset)
        .clipped()
        .padding(safeArea)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

}
