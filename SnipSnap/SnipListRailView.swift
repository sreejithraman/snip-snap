import CoreTransferable
import SnipSnapCore
import SwiftUI

struct SnipListRailView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    private typealias TabSelection = PanelTabPage

    @ObservedObject var model: AppModel
    let coordinator: AppCoordinator
    let dragSessionController: PanelDragSessionController
    var leaveSearch: () -> Void = {}
    var railSession: RailListSession?
    let createList: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var hoveredTab: TabSelection?
    @State private var dropTargetTab: TabSelection?
    @State private var hoverOpenTask: Task<Void, Never>?
    @State private var namedTab: TabSelection?
    @State private var reorder: PanelRailReorder?
    @State private var reorderWasCancelled = false
    @State private var pendingOrder: [UUID]?
    @State private var railScroll = PanelRailScroll()
    @State private var railScrollPosition = ScrollPosition()
    @GestureState private var isReordering = false

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                railItems
                railNewListButton
            }
            .fixedSize(horizontal: false, vertical: true)

            ScrollViewReader { proxy in
                ScrollView(.vertical) { railItems }
                    .scrollIndicators(.hidden)
                    .scrollPosition($railScrollPosition)
                    .safeAreaBar(edge: .bottom, spacing: 0) {
                        railNewListButton
                            // Without its own destination, a drop here would reach the list behind it.
                            .dropDestination(for: PanelDropPayload.self) { _, _ in }
                            .dropConfiguration { _ in DropConfiguration(operation: .forbidden) }
                    }
                    .scrollEdgeEffectStyle(.soft, for: .bottom)
                    .onScrollGeometryChange(for: PanelRailScroll.self) { geometry in
                        PanelRailScroll(
                            offset: geometry.contentOffset.y,
                            // The container leaves out the button's row.
                            maximumOffset: max(0, geometry.contentSize.height - geometry.containerSize.height),
                            viewportHeight: geometry.containerSize.height
                        )
                    } action: { _, scroll in
                        railScroll = scroll
                        reorder?.scrollOffset = scroll.offset
                    }
                    .onAppear { scrollSelectedTab(using: proxy) }
                    .onDisappear { railScroll = PanelRailScroll() }
                    .onChange(of: currentTab) { _, _ in scrollSelectedTab(using: proxy) }
                    // A reorder keeps the count, so the rail stays where the list was dropped.
                    .onChange(of: tabs.count) { _, _ in scrollSelectedTab(using: proxy) }
                    // Editing the selected list doesn't change the selection, and it may rest behind New List.
                    .onChange(of: railSession?.id) { _, _ in
                        if railSession?.preview != nil { scrollSelectedTab(using: proxy) }
                    }
                    // The rail can resize as the editor opens, which would cut off the list it shows.
                    .onChange(of: railScroll.viewportHeight) { _, _ in
                        if railSession?.preview != nil { scrollSelectedTab(using: proxy) }
                    }
            }
        }
        .frame(width: PanelRailMetrics.width)
        .clipShape(Capsule())
        .panelGlassSurface(in: Capsule())
        .panelPressArea(in: Capsule())
        .background { PanelDragBlockingRegion(controller: dragSessionController) }
        .coordinateSpace(.named(Self.railSpace))
        .task(id: hoveredTab) { await updateNamedTab() }
        .task(id: reorder.map(scrollDirection) ?? 0) { await scrollWhileReordering() }
        .task(id: reorder?.id) { await cancelReorderOnEscape() }
        .onChange(of: isReordering) { _, isReordering in
            // The system can take a drag away without ending it.
            guard !isReordering else { return }
            Task { @MainActor in
                if !self.isReordering { endReorder() }
            }
        }
        .onChange(of: movableIDs) { _, _ in
            if reorder != nil { cancelReorder() }
        }
        // Only as wide as its edge: a surface over the whole rail stops hover from reaching the lists.
        .overlay(alignment: .leading) {
            PanelResizeSurface(allowedEdges: layoutDirection == .rightToLeft ? .right : .left)
                .frame(width: PanelResizeHitTesting.edgeWidth)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("list-rail")
        .onDisappear {
            hoverOpenTask?.cancel()
            endReorder()
        }
    }

    private var railItems: some View {
        VStack(spacing: 0) {
            ForEach(tabs, id: \.self) { tab in
                tabButton(tab) {
                    tabIcon(tab)
                        .frame(width: PanelRailMetrics.width, height: PanelRailMetrics.itemHeight)
                        .panelDropTargetState(in: Circle(), isTargeted: dropTargetTab == tab)
                }
                // The list being deleted stays bright while the rest of the panel is disabled.
                .environment(\.isEnabled, isEnabled || isBeingDeleted(tab))
                .overlay {
                    if isBeingDeleted(tab) {
                        Circle().strokeBorder(Color(nsColor: .systemRed), lineWidth: 2)
                            .anchorPreference(key: RailDeleteAnchor.self, value: .trailing) { $0 }
                    }
                }
                .scaleEffect(isDragged(tab) ? 1.15 : 1)
                .shadow(color: .black.opacity(isDragged(tab) ? 0.25 : 0), radius: 4, y: 2)
                .offset(y: railShift(for: tab))
                .animation(isDragged(tab) || reduceMotion ? nil : Self.railSpring, value: railShift(for: tab))
                .modifier(PanelRailItemDrag(reorder: canReorder(tab) ? reorderGesture(for: tab) : nil))
                .zIndex(isDragged(tab) ? 1 : 0)
                .anchorPreference(key: PanelRailHoverKey.self, value: .trailing) {
                    namedTab == tab && showsNames && !isSelected(tab) ? PanelRailHover(name: tabName(tab), edge: $0) : nil
                }
            }
        }
        .background {
            PanelRailPointerReader { y in
                let index = y.flatMap { railScroll.isCovered(at: $0) ? nil : Int($0 / PanelRailMetrics.itemHeight) }
                let tab = index.flatMap { tabs.indices.contains($0) ? tabs[$0] : nil }
                if hoveredTab != tab { hoveredTab = tab }
            }
            .accessibilityHidden(true)
        }
        .background(alignment: .top) {
            if isSelected(currentTab), let index = tabs.firstIndex(of: currentTab) {
                SnipListRailLens(color: tabColor(currentTab))
                    .frame(width: PanelRailMetrics.lensLength, height: PanelRailMetrics.lensLength)
                    .frame(height: PanelRailMetrics.itemHeight)
                    .offset(y: CGFloat(index) * PanelRailMetrics.itemHeight + railShift(for: currentTab))
                    .animation(
                        isDragged(currentTab) || reduceMotion ? nil : Self.railSpring,
                        value: CGFloat(index) * PanelRailMetrics.itemHeight + railShift(for: currentTab)
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private var railNewListButton: some View {
        Button(action: createList) {
            // Its own container keeps this glass distinct from the rail's.
            GlassEffectContainer {
                // The same symbol as the iPad rail, sized like the list icons above it.
                Image(systemName: "text.badge.plus")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(SnipSnapColors.textPrimary)
                    .panelStandaloneActionControl(length: PanelControlMetrics.compactControlLength)
            }
            .frame(width: PanelRailMetrics.width, height: PanelRailMetrics.itemHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New List")
        .help("New List")
        .disabled(model.isEditingRow)
        .modifier(PanelRailWindowDrag())
    }

    // MARK: Reordering on the rail

    private static let railSpace = "list-rail"
    private static let railSpring = Animation.spring(duration: 0.3, bounce: 0.12)

    /// Every list except Inbox, which the library keeps in place.
    private var movableIDs: [UUID] {
        model.displayedLists.map(\.id).filter { $0 != SnipList.inboxID }
    }

    private func canReorder(_ tab: TabSelection) -> Bool {
        guard let id = tab.listID, !model.isEditingRow else { return false }
        let ids = movableIDs
        return ids.count > 1 && ids.contains(id)
    }

    private var showsNames: Bool { railSession == nil && reorder == nil && !reorderWasCancelled }

    private func isBeingDeleted(_ tab: TabSelection) -> Bool {
        railSession?.deleting != nil && railSession?.deleting?.id == tab.listID
    }

    private func isDragged(_ tab: TabSelection) -> Bool {
        reorder != nil && reorder?.id == tab.listID
    }

    private func railShift(for tab: TabSelection) -> CGFloat {
        guard let id = tab.listID else { return 0 }
        return reorder?.shift(for: id) ?? 0
    }

    private func reorderGesture(for tab: TabSelection) -> AnyGesture<Void> {
        AnyGesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .named(Self.railSpace))
                .updating($isReordering) { _, isReordering, _ in isReordering = true }
                .onChanged { value in
                    guard !reorderWasCancelled, pendingOrder == nil, let id = tab.listID else { return }
                    if reorder == nil { beginReorder(id) }
                    reorder?.movePointer(
                        to: value.location.y, translation: value.translation.height,
                        edge: railScroll.direction(at: value.location.y)
                    )
                    if let reorder, let index = tabs.firstIndex(of: tab) {
                        let top = CGFloat(index) * PanelRailMetrics.itemHeight - reorder.startScrollOffset
                        self.reorder?.pointerTravel = railScroll.visibleTravel(value.translation.height, from: top)
                    }
                }
                .onEnded { _ in
                    let finished = reorder
                    let order = finished?.finalOrder
                    withAnimation(reduceMotion ? nil : Self.railSpring) {
                        endReorder()
                        if let finished, let order { saveOrder(order, moving: finished.id) }
                    }
                }
                .map { _ in () }
        )
    }

    private func beginReorder(_ id: UUID) {
        reorder = PanelRailReorder(
            id: id, order: movableIDs, startScrollOffset: railScroll.offset, scrollOffset: railScroll.offset
        )
    }

    /// Puts the list back. The rest of this press does nothing.
    private func cancelReorder() {
        withAnimation(reduceMotion ? nil : Self.railSpring) { endReorder() }
        // The press is still down; its end clears this.
        reorderWasCancelled = true
    }

    private func endReorder() {
        reorder = nil
        reorderWasCancelled = false
    }

    private func moveList(_ id: UUID, by offset: Int) {
        let ids = movableIDs
        guard pendingOrder == nil, let index = ids.firstIndex(of: id) else { return }
        withAnimation(reduceMotion ? nil : Self.railSpring) {
            saveOrder(PanelRailReorder.moving(id, to: index + offset, in: ids), moving: id)
        }
    }

    /// Shows the new order at once, then saves it. A failed save puts the old order back.
    private func saveOrder(_ order: [UUID], moving id: UUID) {
        guard let index = order.firstIndex(of: id) else { return }
        let top = CGFloat(tabs.count - order.count + index) * PanelRailMetrics.itemHeight
        let offset = railScroll.offset(revealing: top)
        if offset != railScroll.offset { railScrollPosition.scrollTo(y: offset) }
        guard order != movableIDs else { return }
        pendingOrder = order
        let next = order.indices.contains(index + 1) ? order[index + 1] : nil
        Task { @MainActor in
            _ = await model.moveList(id: id, before: next)
            withAnimation(reduceMotion ? nil : Self.railSpring) { pendingOrder = nil }
        }
    }

    /// AppKit's mouse tracking drops key presses during a drag, so no key handler or monitor sees Escape.
    private func cancelReorderOnEscape() async {
        while !Task.isCancelled, reorder != nil {
            if CGEventSource.keyState(.combinedSessionState, key: 53) { return cancelReorder() }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    private func scrollDirection(for reorder: PanelRailReorder) -> Int {
        reorder.canScroll ? railScroll.direction(at: reorder.pointerY) : 0
    }

    private func scrollWhileReordering() async {
        while !Task.isCancelled, let reorder {
            let direction = scrollDirection(for: reorder)
            let offset = railScroll.offset(steppedIn: direction)
            guard direction != 0, offset != railScroll.offset else { return }
            railScrollPosition.scrollTo(y: offset)
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    /// Names wait for the pointer to rest, then follow it along the rail without another wait.
    private func updateNamedTab() async {
        if hoveredTab != nil, namedTab == nil {
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
        }
        namedTab = hoveredTab
    }

    private func tabColor(_ tab: TabSelection) -> Color {
        if let session = railSession, let draft = railDraft, draft.id == tab.listID {
            return session.accent.color
        }
        return visibleLists.first(where: { $0.id == tab.listID })?.accent.color ?? .secondary
    }

    private func tabButton<Label: View>(
        _ tab: TabSelection, @ViewBuilder label: () -> Label
    ) -> some View {
        let selected = isSelected(tab)
        let name = tabName(tab)

        return Button {
            selectedTab.wrappedValue = tab
        } label: {
            label()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(tab)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(model.isEditingRow)
        .contextMenu {
            if case .list(let listID) = tab,
               listID != SnipList.inboxID,
               let list = model.lists.first(where: { $0.id == listID }) {
                Button("Edit List…") { coordinator.presentRailList(.edit(list)) }
                    .disabled(model.isEditingRow)
                Button("Move Up") { moveList(listID, by: -1) }
                    .disabled(!canReorder(tab) || movableIDs.first == listID)
                Button("Move Down") { moveList(listID, by: 1) }
                    .disabled(!canReorder(tab) || movableIDs.last == listID)
                Divider()
                Button("Delete List", role: .destructive) { coordinator.presentRailList(.delete(list)) }
                    .disabled(model.isEditingRow)
            }
        }
        .dropDestination(
            for: PanelDropPayload.self,
            isEnabled: railSession == nil && tab.listID != nil && model.editingID == nil
        ) { payloads, _ in
            guard let listID = tab.listID else { return }
            performDrop(payloads, in: listID)
        }
        .onDropSessionUpdated { session in
            updateDropSession(session, over: tab)
        }
        .dropConfiguration { session in
            let operation: DropOperation = session.suggestedOperations.contains(.move)
                ? .move
                : .copy
            var configuration = DropConfiguration(operation: operation)
            configuration.acceptedItemCount = 1
            return configuration
        }
    }

    private func performDrop(_ payloads: [PanelDropPayload], in listID: UUID) {
        cancelHoverOpen()
        dropTargetTab = nil
        guard coordinator.libraries.model === model, model.editingID == nil else { return }
        guard payloads.count == 1, let payload = payloads.first else { return }

        switch payload {
        case .snip(let payload):
            model.runLibraryTask {
                _ = await model.moveToList(
                    ids: payload.ids,
                    listID: listID
                )
            }
        case .clipboard(let payload):
            let entries = payload.ids.compactMap(model.clipboardHistory.entry(id:))
            Task { await model.saveClipboardEntries(entries, to: listID) }
        }
    }

    private func updateDropSession(_ session: DropSession, over tab: TabSelection) {
        guard tab.listID != nil else { return }
        switch session.phase {
        case .entering, .active:
            if session.phase == .entering || dropTargetTab != tab {
                dropTargetTab = tab
                scheduleHoverOpen(for: tab)
            }
        case .exiting, .ended, .dataTransferCompleted:
            if dropTargetTab == tab {
                dropTargetTab = nil
                cancelHoverOpen()
            }
        @unknown default:
            break
        }
    }

    private func scheduleHoverOpen(for tab: TabSelection) {
        cancelHoverOpen()
        // Opening a list closes Search and removes the row being dragged.
        guard !model.isSearchExpanded, !model.isEditingRow else { return }
        hoverOpenTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(650))
            } catch {
                return
            }
            guard dropTargetTab == tab,
                  let listID = tab.listID,
                  let list = model.lists.first(where: { $0.id == listID }) else {
                return
            }
            model.selectList(list, preservingSelection: true)
            hoverOpenTask = nil
        }
    }

    private func cancelHoverOpen() {
        hoverOpenTask?.cancel()
        hoverOpenTask = nil
    }

    /// The list being made or edited, until a new one is saved and the library shows it.
    private var railDraft: SnipList? {
        guard let session = railSession, let draft = session.preview else { return nil }
        let isSaved = session.original == nil && session.isSaving
            && SnipListNameAllocator.matching(draft.name, in: model.lists) != nil
        return isSaved ? nil : draft
    }

    private var visibleLists: [SnipList] {
        var lists = model.displayedLists
        if let draft = railDraft {
            if let index = lists.firstIndex(where: { $0.id == draft.id }) {
                lists[index] = draft
            } else {
                lists.append(draft)
            }
        }
        return lists
    }

    private var tabs: [TabSelection] {
        PanelTabPage.ordered(lists: PanelRailReorder.arrange(visibleLists, by: pendingOrder ?? []))
    }

    private var currentTab: TabSelection {
        if let draft = railDraft { return .list(draft.id) }
        return model.isShowingClipboard
            ? .clipboard
            : .list(model.activeListID)
    }

    /// Search covers every list, so no list is selected while it's open.
    private func isSelected(_ tab: TabSelection) -> Bool {
        (railDraft != nil || !model.isSearchExpanded) && currentTab == tab
    }

    private func scrollSelectedTab(using proxy: ScrollViewProxy) {
        Task { @MainActor in
            await Task.yield()
            if reduceMotion {
                proxy.scrollTo(currentTab, anchor: .center)
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    proxy.scrollTo(currentTab, anchor: .center)
                }
            }
        }
    }

    private func tabName(_ tab: TabSelection) -> String {
        switch tab {
        case .clipboard:
            String(localized: "Clipboard")
        case .list(let listID):
            visibleLists.first(where: { $0.id == listID })?.displayName
                ?? String(localized: "List")
        }
    }

    private var selectedTab: Binding<TabSelection> {
        Binding(
            get: {
                currentTab
            },
            set: { tab in
                if model.isSearchExpanded { leaveSearch() }
                tab.select(in: model)
            }
        )
    }

    /// The lens has the list's own color, so its icon moves toward black or white to stand out.
    private func lensIconColor(for list: SnipList) -> Color? {
        guard isSelected(.list(list.id)) else { return nil }
        return list.accent.color.mix(with: .primary, by: 0.55)
    }

    @ViewBuilder
    private func tabIcon(_ tab: TabSelection) -> some View {
        switch tab {
        case .clipboard:
            Image(systemName: "clipboard.fill")
                .accessibilityLabel("Clipboard")
        case .list(let listID):
            if let session = railSession, let draft = railDraft, draft.id == listID {
                SnipListMarkView(mark: draft.displayMark, appearance: session.accent)
            } else if let list = visibleLists.first(where: { $0.id == listID }) {
                SnipListMarkView(list: list, diameter: 22, iconColor: lensIconColor(for: list))
            }
        }
    }
}

enum PanelDropPayload: Transferable, Sendable {
    case snip(SnipDragPayload)
    case clipboard(ClipboardDragPayload)

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation { (payload: SnipDragPayload) in
            PanelDropPayload.snip(payload)
        }
        ProxyRepresentation { (payload: ClipboardDragPayload) in
            PanelDropPayload.clipboard(payload)
        }
    }
}
