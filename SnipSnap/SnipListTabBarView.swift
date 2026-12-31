import CoreTransferable
import SnipSnapCore
import SwiftUI

struct SnipListTabBarView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private typealias TabSelection = PanelTabPage

    var style: PanelListSwitcherStyle = .bar
    @ObservedObject var model: AppModel
    let coordinator: AppCoordinator
    let dragSessionController: PanelDragSessionController
    let createList: () -> Void
    @State private var hoveredTab: TabSelection?
    @State private var dropTargetTab: TabSelection?
    @State private var hoverOpenTask: Task<Void, Never>?
    @State private var restingDrop: RestingDrop?
    @State private var editingList: SnipList?
    @State private var listPendingDeletion: SnipList?

    var body: some View {
        Group {
            switch style {
            case .bar: bar
            case .rail: rail
            case .deck: deck
            }
        }
        .onDisappear { hoverOpenTask?.cancel() }
        .onChange(of: editingList?.id) { previousListID, listID in
            guard let listID,
                  let list = model.lists.first(where: { $0.id == listID }) else {
                if let previousListID {
                    coordinator.dismissPanelDialog(id: .editList(previousListID))
                }
                return
            }
            coordinator.presentPanelDialog(id: .editList(listID), title: String(localized: "Edit list")) {
                editingList = nil
            } content: {
                SnipListEditSheet(model: model, list: list) {
                    editingList = nil
                }
            }
        }
        .onChange(of: listPendingDeletion?.id) { previousListID, listID in
            presentDeleteListDialog(listID: listID, previousListID: previousListID)
        }
    }

    private var bar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                tabButtons
                newListButton
            }
            .fixedSize(horizontal: true, vertical: false)

            ZStack(alignment: .trailing) {
                scrollingTabStrip
                newListButton
            }
        }
        .frame(minHeight: PanelControlMetrics.tabBarHeight)
        .clipShape(Capsule())
        .panelGlassSurface(in: Capsule())
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            PanelDragRegion()
        }
        .background {
            PanelDragBlockingRegion(
                controller: dragSessionController
            )
        }
    }

    // MARK: Prototype: side rail

    private var rail: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                railItems
                railNewListButton
            }
            .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) { railItems }
                        .scrollIndicators(.hidden)
                        .onAppear { scrollSelectedTab(using: proxy) }
                        .onChange(of: currentTab) { _, _ in scrollSelectedTab(using: proxy) }
                        .onChange(of: tabs) { _, _ in scrollSelectedTab(using: proxy) }
                }
                railNewListButton
            }
        }
        .frame(width: PanelRailMetrics.width)
        .clipShape(Capsule())
        .panelGlassSurface(in: Capsule())
        .panelSwitcherPressArea(in: Capsule())
        .background { PanelDragBlockingRegion(controller: dragSessionController) }
        // A drag moves the panel; a click still switches lists.
        .modifier(PanelSwitcherWindowDrag())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("prototype-list-rail")
    }

    private var railItems: some View {
        VStack(spacing: 0) {
            ForEach(tabs, id: \.self) { tab in
                tabButton(tab) {
                    tabIcon(tab)
                        .frame(width: PanelRailMetrics.width, height: PanelRailMetrics.itemHeight)
                        .panelDropTargetState(in: Circle(), isTargeted: dropTargetTab == tab)
                }
                .anchorPreference(key: PanelRailHoverKey.self, value: .trailing) {
                    hoveredTab == tab ? PanelRailHover(name: tabName(tab), edge: $0) : nil
                }
                .onHover { isHovering in
                    if isHovering { hoveredTab = tab } else if hoveredTab == tab { hoveredTab = nil }
                }
            }
        }
        .background(alignment: .top) {
            if let index = tabs.firstIndex(of: currentTab) {
                PanelListLens(color: tabColor(currentTab))
                    .frame(width: PanelRailMetrics.lensLength, height: PanelRailMetrics.lensLength)
                    .frame(height: PanelRailMetrics.itemHeight)
                    .offset(y: CGFloat(index) * PanelRailMetrics.itemHeight)
                    .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.12), value: index)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private var railNewListButton: some View {
        Button(action: createList) {
            Image(systemName: "plus")
                .appFont(.body, weight: .semibold)
                .foregroundStyle(SnipSnapColors.textSecondary)
                .frame(width: PanelRailMetrics.width, height: PanelRailMetrics.itemHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New List")
        .help("New List")
        .disabled(model.editingID != nil)
    }

    // MARK: Prototype: deck

    /// Other pages in tab order, nearest the current one when they don't all fit.
    private var deckTabs: [TabSelection] {
        let others = tabs.filter { $0 != currentTab }
        let limit = PanelDeckMetrics.maximumStripCount - 1
        guard others.count > limit, let current = tabs.firstIndex(of: currentTab) else { return others }
        let start = min(max(0, current - limit / 2), others.count - limit)
        return Array(others[start..<(start + limit)])
    }

    private var deck: some View {
        let others = deckTabs
        let count = others.count + 1
        let height = PanelDeckMetrics.stripHeight(count: count)
        return GlassEffectContainer(spacing: 0) {
            VStack(spacing: 0) {
                Button(action: createList) {
                    deckStrip(height: height, tint: nil) {
                        Image(systemName: "plus").font(.system(size: 8, weight: .bold))
                        Text("New List")
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New List")
                .help("New List")
                .disabled(model.editingID != nil)
                .padding(.horizontal, CGFloat(count) * PanelDeckMetrics.sideInset)

                ForEach(Array(others.enumerated()), id: \.element) { index, tab in
                    tabButton(tab) {
                        deckStrip(height: height, tint: tabColor(tab)) { Text(tabName(tab)) }
                            .overlay {
                                if dropTargetTab == tab {
                                    PanelDeckStripShape()
                                        .fill(SnipSnapColors.dropTargetFill)
                                        .stroke(SnipSnapColors.dropTargetEdge, lineWidth: PanelEdgeThickness.prominent)
                                        .allowsHitTesting(false)
                                }
                            }
                    }
                    .padding(.horizontal, CGFloat(count - 1 - index) * PanelDeckMetrics.sideInset)
                }
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.12), value: currentTab)
        .background { PanelDragBlockingRegion(controller: dragSessionController) }
        .modifier(PanelSwitcherWindowDrag())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("prototype-list-deck")
    }

    private func deckStrip<Label: View>(
        height: CGFloat, tint: Color?, @ViewBuilder label: () -> Label
    ) -> some View {
        HStack(spacing: 4) {
            if height >= PanelDeckMetrics.minimumNamedStripHeight { label() }
            Spacer(minLength: 0)
        }
        .appFont(.caption, weight: .semibold)
        .foregroundStyle(SnipSnapColors.textPrimary)
        .lineLimit(1)
        .padding(.horizontal, SnipSnapSpacing.paneContentInset)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .glassEffect(.regular.tint(tint?.opacity(0.35)).interactive(), in: PanelDeckStripShape())
        .panelSwitcherPressArea(in: UnevenRoundedRectangle(
            topLeadingRadius: PanelDeckMetrics.cornerRadius, topTrailingRadius: PanelDeckMetrics.cornerRadius
        ))
        .contentShape(Rectangle())
    }

    private func tabColor(_ tab: TabSelection) -> Color {
        model.displayedLists.first(where: { $0.id == tab.listID })?.accent.color ?? .secondary
    }

    // MARK: Bar

    private var scrollingTabStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                tabButtons
                    .padding(
                        .trailing,
                        PanelControlMetrics.tabBarHeight + PanelControlMetrics.tabSelectionInset
                    )
            }
            .scrollIndicators(.hidden)
            .onAppear { scrollSelectedTab(using: proxy) }
            .onChange(of: currentTab) { _, _ in
                scrollSelectedTab(using: proxy)
            }
            .onChange(of: tabs) { _, _ in
                scrollSelectedTab(using: proxy)
            }
        }
    }

    private var newListButton: some View {
        Button(action: createList) {
            GlassEffectContainer {
                Image(systemName: "plus")
                    .appFont(.body, weight: .semibold)
                    .frame(
                        width: PanelControlMetrics.floatingIconLength,
                        height: PanelControlMetrics.floatingIconLength
                    )
                    .panelStandaloneActionControl(length: PanelControlMetrics.compactControlLength)
            }
            .frame(
                width: PanelControlMetrics.tabBarHeight,
                height: PanelControlMetrics.tabBarHeight
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New List")
        .help("New List")
        .disabled(model.editingID != nil)
    }

    private var tabButtons: some View {
        HStack(spacing: 0) {
            ForEach(tabs, id: \.self) { tab in
                tabButton(tab)
                    .overlay(alignment: .trailing) {
                        if tab == .clipboard, !model.displayedLists.isEmpty {
                            // Keep the vertical divider inside the existing gap between buttons.
                            HStack { Divider() }
                                .frame(height: PanelControlMetrics.tabBarHeight / 2)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
            }
        }
    }

    private func tabButton(_ tab: TabSelection) -> some View {
        tabButton(tab) { barTabLabel(tab) }
    }

    private func barTabLabel(_ tab: TabSelection) -> some View {
        let selected = selectedTab.wrappedValue == tab
        let remembered = model.isShowingClipboard
            && tab == .list(model.activeListID)
        let targeted = dropTargetTab == tab
        return ZStack {
            Color.clear
                .frame(
                    width: PanelControlMetrics.compactSelectionWidth,
                    height: PanelControlMetrics.compactSelectionHeight
                )
                .panelCompactStateSurface(
                    isEmphasized: selected,
                    isSubdued: remembered,
                    tint: model.displayedLists.first(where: { $0.id == tab.listID })?.accent.color
                )
                .panelDropTargetState(in: Circle(), isTargeted: targeted)

            tabIcon(tab)
        }
        .frame(
            width: PanelControlMetrics.tabItemWidth,
            height: PanelControlMetrics.tabBarHeight
        )
    }

    /// Every layout shares one button, so clicks, drops and the context menu match.
    private func tabButton<Label: View>(
        _ tab: TabSelection, @ViewBuilder label: () -> Label
    ) -> some View {
        let selected = selectedTab.wrappedValue == tab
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
        .help(tooltip(name))
        .disabled(model.editingID != nil)
        .contextMenu {
            if case .list(let listID) = tab,
               listID != SnipList.inboxID,
               let list = model.lists.first(where: { $0.id == listID }) {
                Button("Edit List…") { editingList = list }
                    .disabled(model.editingID != nil)
                Divider()
                Button("Delete List", role: .destructive) {
                    listPendingDeletion = list
                }
                .disabled(model.editingID != nil)
            }
        }
        .dropDestination(
            for: PanelDropPayload.self,
            isEnabled: tab.listID != nil && model.editingID == nil
        ) { payloads, session in
            guard let listID = tab.listID else { return }
            performDrop(payloads, in: restingDrop.flatMap { $0.holds(session) ? $0.listID : nil } ?? listID)
            restingDrop = nil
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

    /// Opening a list reorders the deck under a pointer that hasn't moved. Until it moves, the drag
    /// still belongs to the list it opened, not to the sheet that slid beneath it.
    private struct RestingDrop {
        let session: DropSession.ID
        let listID: UUID
        let location: CGPoint

        func holds(_ session: DropSession) -> Bool {
            let pointer = NSEvent.mouseLocation
            return session.id == self.session && hypot(pointer.x - location.x, pointer.y - location.y) < 8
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
            if let restingDrop, restingDrop.holds(session) {
                dropTargetTab = nil
                cancelHoverOpen()
            } else if session.phase == .entering || dropTargetTab != tab {
                restingDrop = nil
                dropTargetTab = tab
                scheduleHoverOpen(for: tab, in: session.id)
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

    private func scheduleHoverOpen(for tab: TabSelection, in session: DropSession.ID) {
        cancelHoverOpen()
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
            if style == .deck {
                restingDrop = RestingDrop(session: session, listID: listID, location: NSEvent.mouseLocation)
            }
            model.selectList(list, preservingSelection: true)
            hoverOpenTask = nil
        }
    }

    private func cancelHoverOpen() {
        hoverOpenTask?.cancel()
        hoverOpenTask = nil
    }

    private func presentDeleteListDialog(listID: UUID?, previousListID: UUID?) {
        guard let listID,
              let list = listPendingDeletion,
              list.id == listID else {
            if let previousListID {
                coordinator.dismissPanelDialog(id: .deleteList(previousListID))
            }
            return
        }
        coordinator.presentPanelDialog(
            id: .deleteList(listID),
            title: String(localized: "Delete list")
        ) {
            listPendingDeletion = nil
        } content: {
            PanelConfirmationDialog(
                title: String(localized: "Delete \(list.name)?"),
                message: String(localized: "The snips in this list will move to Inbox."),
                confirmTitle: String(localized: "Delete List"),
                isDestructive: true,
                onConfirm: {
                    listPendingDeletion = nil
                    Task { await model.deleteList(list) }
                },
                onCancel: { listPendingDeletion = nil }
            )
        }
    }

    private var tabs: [TabSelection] {
        PanelTabPage.ordered(lists: model.displayedLists)
    }

    private var currentTab: TabSelection {
        model.isShowingClipboard
            ? .clipboard
            : .list(model.activeListID)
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
            model.displayedLists.first(where: { $0.id == listID })?.displayName
                ?? String(localized: "List")
        }
    }

    private var selectedTab: Binding<TabSelection> {
        Binding(
            get: {
                currentTab
            },
            set: { tab in
                tab.select(in: model)
            }
        )
    }

    /// The rail shows the name itself, so a system tooltip would repeat it.
    private func tooltip(_ name: String) -> String {
        style == .rail ? "" : name
    }

    @ViewBuilder
    private func tabIcon(_ tab: TabSelection) -> some View {
        switch tab {
        case .clipboard:
            Image(systemName: "clipboard.fill")
                .accessibilityLabel("Clipboard")
                .help(tooltip(String(localized: "Clipboard")))
        case .list(let listID):
            if let list = model.displayedLists.first(where: { $0.id == listID }) {
                SnipListMarkView(list: list, diameter: 22)
                    .help(tooltip(list.displayName))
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
