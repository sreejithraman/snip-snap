import CoreTransferable
import SnipSnapCore
import SwiftUI

struct SnipListTabBarView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private typealias TabSelection = PanelTabPage

    @ObservedObject var model: AppModel
    let coordinator: AppCoordinator
    let dragSessionController: PanelDragSessionController
    let createList: () -> Void
    @State private var dropTargetTab: TabSelection?
    @State private var hoverOpenTask: Task<Void, Never>?
    @State private var editingList: SnipList?
    @State private var listPendingDeletion: SnipList?

    var body: some View {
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
        let selected = selectedTab.wrappedValue == tab
        let remembered = model.isShowingClipboard
            && tab == .list(model.activeListID)
        let targeted = dropTargetTab == tab
        let name = tabName(tab)

        return Button {
            selectedTab.wrappedValue = tab
        } label: {
            ZStack {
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
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(tab)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(name)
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
        case .entering:
            dropTargetTab = tab
            scheduleHoverOpen(for: tab)
        case .active:
            if dropTargetTab != tab {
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

    @ViewBuilder
    private func tabIcon(_ tab: TabSelection) -> some View {
        switch tab {
        case .clipboard:
            Image(systemName: "clipboard.fill")
                .accessibilityLabel("Clipboard")
                .help("Clipboard")
        case .list(let listID):
            if let list = model.displayedLists.first(where: { $0.id == listID }) {
                SnipListMarkView(list: list, diameter: 22)
                    .help(list.displayName)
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
