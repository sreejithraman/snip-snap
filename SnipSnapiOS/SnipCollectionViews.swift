import QuickLook
import SnipSnapCore
import SwiftUI
import UIKit

enum SnipCollectionLayout: Equatable {
    case compactStack
    case inlineList
}

/// A list's view options, for whichever bar shows a list's controls. They wait while an edit
/// can't be dismissed or a gathered action runs.
struct ListViewOptionsMenu: View {
    let model: IOSAppModel

    var body: some View {
        WorkflowOptionsMenu(model: model)
            .disabled(model.snipEditorDraft?.canDismiss == false || model.isPerformingGatheredAction)
    }
}

extension IOSAppModel {
    /// A list's edit mode: active while snips are being selected.
    var collectionEditMode: EditMode {
        get { isSelectingSnips ? .active : .inactive }
        set {
            if newValue.isEditing { beginSelectingSnips() }
            else if isSelectingSnips { endSelectingSnips() }
        }
    }
}

struct SnipCollectionView: View {
    static let composerKeyboardDismissGestureName = "dismiss-composer-keyboard"

    let model: IOSAppModel
    let clipboard: IOSClipboardModel
    let copyShare: IOSCopyShareCoordinator
    @Binding var sheet: AppSheet?
    let layout: SnipCollectionLayout
    var listID: UUID? = nil
    var isActivePage = true
    let cancelNewList: (UUID) async -> Bool
    var selectionDockFrameChanged: (CGRect) -> Void = { _ in }
    var dismissComposerKeyboard: () -> Void = {}
    /// For a page with its own bar. A shared bar's controls come from the page stack.
    var libraryActions: LibraryActionsMenu? = nil
    private var inlineEditDraft: SnipEditorDraft? { model.snipEditorDraft }
    @State private var previewURLs: [URL] = []
    @State private var selectedPreviewURL: URL?
    @State private var previewTask: Task<Void, Never>?
    // Geometry is sampled by actions, so scrolling should not invalidate the collection.
    @State private var gatheringFrames = GatheringFrames()
    @State private var transfers = GatheringTransfers()
    @State private var gatheringAvailableHeight: CGFloat = 0
    @Environment(\.pageNavigationBar) private var navigationBar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(CompactComposerStorage.self) private var composerStorage

    /// Selecting snips is the list's edit mode.
    private var editMode: EditMode {
        get { model.collectionEditMode }
        nonmutating set { model.collectionEditMode = newValue }
    }

    private var displayedListID: UUID { listID ?? model.lastSelectedListID }
    private var displayedList: SnipList {
        model.lists.first(where: { $0.id == displayedListID }) ?? .inbox
    }
    // Global search owns its results; its query must not filter the hidden source list.
    private var displayedSnips: [Snip] { model.visibleSnips(in: displayedListID, matching: "") }
    private var isSearching: Bool { isActivePage && model.isSearchPresented }
    private var showsInlineSearch: Bool { layout == .inlineList && isSearching }
    private var isEditingList: Bool {
        isActivePage && model.editingListID == displayedListID
    }
    private var showsListEditor: Bool { isEditingList && !model.isSearchPresented }

    private var collectionScreen: some View {
        ZStack {
            // Keep the list's scroll position without showing its contents through the editor glass.
            collectionList
                .opacity(showsInlineSearch || showsListEditor ? 0 : 1)
                .allowsHitTesting(!isSearching && !showsListEditor)
                .accessibilityHidden(isSearching || showsListEditor)
            if showsInlineSearch {
                LibrarySearchView(model: model, clipboard: clipboard, copyShare: copyShare)
            }
        }
        .disabled(model.isPerformingGatheredAction)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelecting && isActivePage && !model.isSearchPresented && !showsListEditor {
                gatheredSnipsDock
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 12).onChanged { value in
                guard value.translation.height > 8,
                      abs(value.translation.height) > abs(value.translation.width)
                else { return }
                dismissComposerKeyboard()
            },
            name: Self.composerKeyboardDismissGestureName
        )
        .attachmentPreview($selectedPreviewURL, in: previewURLs)
        .modifier(CollectionScreenPresentation(
            title: isEditingList ? "" : displayedList.name,
            titleColor: displayedList.accent.titleColor,
            showsControls: !model.isSearchPresented,
            recedesControls: showsListEditor,
            trailingControls: ListViewOptionsMenu(model: model),
            libraryActions: showsLibraryActions
                ? libraryActions?.disabled(model.isPerformingGatheredAction) : nil
        ))
        .overlay(alignment: .top) {
            if isEditingList {
                InlineListEditor(model: model, list: displayedList, cancelNewList: cancelNewList)
                    .id(displayedListID)
                    .frame(height: model.isSearchPresented ? 0 : nil)
                    .opacity(model.isSearchPresented ? 0 : 1)
                    .allowsHitTesting(!model.isSearchPresented)
                    .accessibilityHidden(model.isSearchPresented)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.96, anchor: .top).combined(with: .opacity))
            }
        }
        .animation(
            reduceMotion ? nil : ListEditorPresentation.animation(reduceMotion: false, isPresented: showsListEditor),
            value: showsListEditor
        )
        .overlay {
            flightsOverlay
        }
        .onGeometryChange(for: CGFloat.self) { geometry in
            // The dock needs usable height, which stays stable as pages move sideways.
            max(0, geometry.size.height - geometry.safeAreaInsets.top)
        } action: {
            gatheringAvailableHeight = $0
        }
        .onChange(of: model.selectedSnipIDs) { _, selectedIDs in
            keepTransfers(only: selectedIDs)
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced {
                cancelTransfers()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                cancelTransfers()
            }
        }
        .onChange(of: model.editingListID) { _, id in
            if isActivePage && id != nil {
                model.isSearchPresented = false
                dismissComposerKeyboard()
            }
        }
        .environment(\.editMode, Bindable(model).collectionEditMode)
    }

    var body: some View {
#if DEBUG
        if let listID {
            ListPageBodyProbe.didEvaluate?(model, listID, isActivePage)
        }
#endif
        return collectionScreen
        .onChange(of: isActivePage) { _, isActive in
            if !isActive {
                cancelAttachmentPreview()
                cancelTransfers()
            }
        }
        .onDisappear {
            previewTask?.cancel()
            previewTask = nil
            cancelTransfers()
        }
        // A page shows its list once it's selected; a page without its own list follows the selection.
        .onChange(of: isActivePage ? displayedListID : nil) {
            guard isActivePage else { return }
            cancelTransfers()
            gatheringFrames.rows = [:]
            // The persistent dock can retain its frame without another geometry callback.
        }
        .onChange(of: model.completionFilter) {
            guard isActivePage else { return }
            model.haptics.invalidatePendingFeedback()
        }
        .onChange(of: editMode) { _, mode in
            guard isActivePage else { return }
            model.haptics.invalidatePendingFeedback()
            if !mode.isEditing {
                if model.isSelectingSnips { model.endSelectingSnips() }
                cancelTransfers()
            }
            if mode.isEditing {
                guard model.yieldUnchangedSnipEdit() else {
                    editMode = .inactive
                    return
                }
                model.selectedSnipID = nil
            }
        }
        .onChange(of: isActivePage ? model.searchText : "") {
            guard isActivePage else { return }
            model.haptics.invalidatePendingFeedback()
        }
        .onChange(of: model.isSearchPresented) { _, isPresented in
            guard isActivePage else { return }
            model.haptics.invalidatePendingFeedback()
            if isPresented {
                cancelAttachmentPreview()
                cancelTransfers()
            }
        }
    }

    private func cancelTransfers() { transfers.cancelAll() }

    private func keepTransfers(only ids: Set<UUID>) { transfers.keep(only: ids) }

    private var gatheredSnipsDock: some View {
        GatheredSnipsDock(
            model: model,
            copyShare: copyShare,
            isPerformingAction: model.isPerformingGatheredAction,
            move: moveGatheredSnips,
            delete: deleteGatheredSnips,
            performAction: { action in performGatheredAction(action) },
            cancel: endSelection,
            previewAttachment: previewAttachment,
            containerHeight: gatheringAvailableHeight,
            arrivingSnipIDs: transfers.arrivingSnipIDs,
            settleArrivals: {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { transfers.landAll() }
            },
            cardFramesChanged: { frames in
                if let aimed = transfers.aimed(at: frames) { transfers = aimed }
            }
        )
        .transaction { transaction in
            if !transfers.flights.isEmpty {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            selectionDockFrameChanged($0)
        }
    }

    private var flightsOverlay: some View {
        GeometryReader { geometry in
            ForEach(transfers.flights) { flight in
                GatheringFlightView(
                    flight: flight, model: model, origin: geometry.frame(in: .global).origin
                ) {
                    // Exchange the flying copy and destination in one render update.
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        transfers.land(flight.id)
                    }
                }
                .transition(.identity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var collectionList: some View {
        ScrollViewReader { proxy in
            snipList
                .task(id: isActivePage ? model.snipEditorFocusRequest : nil) {
                    await revealEditedSnip(using: proxy)
                }
        }
    }

    // Search and empty states must not replace the native scrolling container.
    private var snipList: some View {
        let snips = displayedSnips
        let remainingSnips = isSelecting ? snips.filter {
            !model.selectedSnipIDs.contains($0.id) || transfers.isDeparting($0.id)
        } : snips
        let doneSection = model.doneSection(in: displayedListID)
        let pending = pendingSnips()
        let isEmpty = snips.isEmpty && doneSection == nil && pending.isEmpty
        let recoveries = isEmpty ? [] : model.recoverySnapshot.pendingSnips.filter { recovery in
            recovery.recovered.listID == displayedListID
                && !model.snips.contains { $0.id == recovery.id }
        }
        // Resolved once per list: asking the model per row re-filters the whole library.
        let reorderLocked = !isActivePage || isSearching || isSelecting
            || !model.canReorderVisibleSnips || !pending.isEmpty
        return List {
            if case .shared = navigationBar {
                PageTitleRow(title: displayedList.name, color: displayedList.accent.titleColor, isHidden: isEditingList)
            }
            ForEach(recoveries) { recovery in
                Button {
                    sheet = .recoverSnip(id: recovery.id)
                } label: {
                    RecoveredSnipRow(recovery: recovery)
                }
                .buttonStyle(.plain)
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("recovered-snip-\(recovery.id)")
            }
            let openSnips = doneSection == nil ? remainingSnips : remainingSnips.filter { !$0.isDone }
            // Each group moves within itself; Done snips follow the open ones in `displayedSnips`.
            // Pending snips lock reordering, so moves see only snips.
            ForEach(OpenSnipRow.rows(
                openSnips, pending: pending,
                handedOff: composerStorage.pendingSnips.handedOffRequestIDs, sortMode: model.sortMode
            )) { row in
                switch row {
                case .snip(let snip, _):
                    snipListRow(snip, reorderLocked: reorderLocked)
                case .pending(let pending):
                    pendingRow(pending)
                }
            }
            .onMove { move(from: $0, to: $1, offset: 0) }
            if let doneSection {
                IOSDoneSectionHeader(section: doneSection) {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                        model.setDoneSectionCollapsed(!doneSection.isCollapsed, in: displayedListID)
                    }
                }
                .disabled(model.holdsSnipEdit)
                let doneReorderLocked = reorderLocked || !model.canReorderVisibleDoneSnips
                ForEach(remainingSnips.filter(\.isDone)) { snip in
                    snipListRow(snip, reorderLocked: doneReorderLocked)
                }
                .onMove { move(from: $0, to: $1, offset: openSnips.count) }
                if doneSection.hiddenCount > 0 {
                    IOSDoneSectionFooter(
                        section: doneSection,
                        tint: displayedList.accent.controlTint
                    ) {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                            model.revealHiddenDone(in: displayedListID)
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .accessibilityIdentifier("snip-list-\(displayedListID.uuidString)")
        .environment(\.attachmentPreparationIsActive, isActivePage && !isSearching)
        // Gathering uses custom selection rather than native list editing.
        .environment(\.editMode, .constant(.inactive))
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if isEmpty && !isEditingList {
                collectionEmptyState
            } else if isSelecting && !snips.isEmpty && remainingSnips.isEmpty {
                ContentUnavailableView("All items selected", systemImage: "square.stack", description: Text("Move selected items to a list, or cancel to deselect them."))
                    .accessibilityIdentifier("all-snips-gathered")
            }
        }
    }

    /// Filters show or hide pending snips as they will the saved snip.
    private func pendingSnips() -> [PendingSnip] {
        let pending = composerStorage.pendingSnips.snips(in: displayedListID, model: model)
        guard !pending.isEmpty else { return [] }
        let shown = Set(SnipFilter.apply(
            snips: pending.map { pending in
                Snip(
                    id: pending.requestID, requestID: pending.requestID, createdAt: pending.createdAt,
                    content: pending.content, origin: .quickEntry, listID: pending.listID
                )
            },
            query: "",
            completionFilter: model.completionFilter,
            originFilter: model.originFilter,
            sourceLabel: { $0.displaySourceLabel }
        ).map(\.id))
        return pending.filter { shown.contains($0.requestID) }
    }

    private func rowID(for snip: Snip) -> UUID {
        composerStorage.pendingSnips.handedOffRequestIDs.contains(snip.requestID) ? snip.requestID : snip.id
    }

    private func pendingRow(_ pending: PendingSnip) -> some View {
        PendingSnipRow(
            snip: pending,
            appearance: displayedList.accent,
            retry: {
                Task.immediate { @MainActor in
                    await composerStorage.pendingSnips.retry(pending.requestID, using: model)
                }
            },
            restore: { composerStorage.restore(pending, model: model) },
            canRestore: composerStorage.canRestore(pending, model: model)
        )
        .disabled(isSelecting)
        .transition(.opacity)
        .listRowSeparator(.hidden)
        .moveDisabled(true)
    }

    private func editableRow(_ snip: Snip) -> some View {
        ExpandableRow { expansionRequests in
            SnipRow(
                snip: snip,
                model: model,
                isRecovered: model.isRecoveredSnip(snip.id),
                isBeingEdited: inlineEditDraft?.original.id == snip.id,
                expansionRequests: expansionRequests,
                sourceFrameChanged: { gatheringFrames.rows[snip.id] = $0 },
                onPreviewAttachment: previewAttachment,
                onCopy: { Task { await copyShare.copy(snips: [snip], model: model) } },
                onToggleDone: {
                    guard closeUnchangedEdit(of: snip) else { return false }
                    return await copyShare.toggleDone(snip: snip, model: model)
                }
            )
        }
        .accessibilityAction(named: "Edit") {
            beginEditing(snip)
        }
        .accessibilityAction(named: Text(snip.isPinned ? "Unpin" : "Pin")) {
            guard closeUnchangedEdit(of: snip) else { return }
            Task { await model.togglePinned(id: snip.id) }
        }
        .accessibilityAction(named: "Delete") {
            guard closeUnchangedEdit(of: snip) else { return }
            Task { await model.deleteSnip(id: snip.id) }
        }
        .accessibilityActions {
            if snip.isPinned {
                Button("Copy") {
                    Task { await copyShare.copy(snips: [snip], model: model) }
                }
            } else {
                Button(SnipCompletionLanguage.actionTitle(isDone: snip.isDone)) {
                    guard closeUnchangedEdit(of: snip) else { return }
                    Task { await copyShare.toggleDone(snip: snip, model: model) }
                }
            }
        }
        .accessibilityIdentifier("snip-\(snip.id)")
    }

    /// Changing a snip leaves an open edit of it out of date, so its next save would fail.
    /// False while an edit of this snip has changes to keep.
    private func closeUnchangedEdit(of snip: Snip) -> Bool {
        inlineEditDraft?.original.id != snip.id || model.yieldUnchangedSnipEdit()
    }

    /// The keyboard and the editing composer rise together; reveal the row once they settle.
    private func revealEditedSnip(using proxy: ScrollViewProxy) async {
        guard isActivePage,
              let id = inlineEditDraft?.original.id,
              let snip = displayedSnips.first(where: { $0.id == id }) else { return }
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled, inlineEditDraft?.original.id == id else { return }
        // The Done section's rows keep the snip's own identity.
        let isInDoneSection = snip.isDone && model.doneSection(in: displayedListID) != nil
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
            proxy.scrollTo(isInDoneSection ? snip.id : rowID(for: snip))
        }
    }

    @ViewBuilder
    private var collectionEmptyState: some View {
        if layout == .compactStack {
            compactEmptyState
        } else {
            ContentUnavailableView(
                emptyTitle,
                systemImage: emptySystemImage,
                description: Text(emptyDescription)
            )
            .accessibilityIdentifier("empty-snips")
        }
    }

    private var emptyTitle: String {
        model.originFilter != .all && model.completionFilter == .all
            ? model.originFilter.emptyStateTitle
            : model.completionFilter.emptyStateTitle
    }

    private var showsLibraryActions: Bool { !isSelecting }

    private var emptySystemImage: String { "text.page" }

    private var emptyDescription: String {
        return model.completionFilter == .all && model.originFilter == .all
            ? String(localized: "Type or paste text below.")
            : String(localized: "Change the filter to see other snips.")
    }

    private var compactEmptyState: some View {
        CollectionEmptyState(title: emptyTitle, systemImage: emptySystemImage, detail: emptyDescription)
            .accessibilityIdentifier("empty-snips")
    }

    /// The composer takes over editing and the keyboard; the list keeps the row in view.
    private func beginEditing(_ snip: Snip) {
        guard model.beginInlineSnipEdit(snip) else { return }
        if isSelecting { endSelection() }
    }

    private func previewAttachment(_ attachment: SnipAttachment) {
        model.haptics.invalidatePendingFeedback()
        previewTask?.cancel()
        let owner = LibraryPage.list(displayedListID)
        previewTask = Task { @MainActor in
            guard let url = await model.prepareAttachmentPreview(attachment.id),
                  !Task.isCancelled, model.selectedPage == owner,
                  !model.isSearchPresented else { return }
            previewURLs = [url]
            selectedPreviewURL = url
        }
    }

    private func cancelAttachmentPreview() {
        previewTask?.cancel()
        previewTask = nil
        selectedPreviewURL = nil
        previewURLs = []
    }

    private func editButton(for snip: Snip) -> some View {
        Button("Edit", systemImage: "pencil") { beginEditing(snip) }
            .accessibilityIdentifier("edit-snip")
    }

    @ViewBuilder
    private func itemContextActions(for snip: Snip) -> some View {
        CopyShareActions(
            snips: [snip],
            model: model,
            coordinator: copyShare,
            identifierSuffix: "snip",
            // Copying marks the snip Done, which would leave an open edit out of date.
            beforeAction: { model.yieldUnchangedSnipEdit() }
        )
        Divider()
        editButton(for: snip)
        Button(snip.isPinned ? "Unpin" : "Pin", systemImage: snip.isPinned ? "pin.slash" : "pin") {
            performMenuAction { await model.togglePinned(id: snip.id) }
        }
        if !snip.isPinned {
        Button(
            SnipCompletionLanguage.menuActionTitle(isDone: snip.isDone),
            systemImage: snip.isDone ? "arrow.uturn.backward" : "checkmark"
        ) {
            performMenuAction { await copyShare.toggleDone(snip: snip, model: model) }
        }
        }
        Divider()
        Button("Select", systemImage: "square.stack") {
            guard model.yieldUnchangedSnipEdit() else { return }
            let sourceIsSelecting = isSelecting
            dismissComposerKeyboard()
            editMode = .active
            gather(snip, sourceIsSelecting: sourceIsSelecting)
        }
        .accessibilityIdentifier("select-snip")
        MoveSnipMenu(model: model, snip: snip)
        Divider()
        Button(role: .destructive) {
            performMenuAction { await model.deleteSnip(id: snip.id) }
        } label: {
            Label {
                Text("Delete")
            } icon: {
                Image(systemName: "trash")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.red)
            }
        }
        .tint(.red)
        .accessibilityIdentifier("delete-context-snip")
    }

    /// The menu shows only over an unchanged edit, which closes so it can't go stale.
    private func performMenuAction(_ action: @escaping @MainActor () async -> Bool) {
        guard model.yieldUnchangedSnipEdit() else { return }
        Task { _ = await action() }
    }

    @ViewBuilder
    private func snipListRow(_ snip: Snip, reorderLocked: Bool) -> some View {
        let departure = transfers.departure(of: snip.id)
        Group {
            if isSelecting {
                Button {
                    gather(snip)
                } label: {
                    SnipRow(
                        snip: snip,
                        model: model,
                        isRecovered: model.isRecoveredSnip(snip.id),
                        isGathering: true,
                        sourceFrameChanged: { gatheringFrames.rows[snip.id] = $0 }
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isPerformingGatheredAction || transfers.isDeparting(snip.id))
                .accessibilityHint("Select this item.")
                .accessibilityIdentifier("snip-\(snip.id)")
            } else {
                editableRow(snip)
            }
        }
        .modifier(SelectionSourceVisibility(
            opacity: model.selectedSnipIDs.contains(snip.id) ? 0 : 1,
            completed: {
                guard let departure else { return }
                finishDeparture(of: snip.id, departure: departure)
            }
        ))
        .animation(reduceMotion ? nil : .linear(duration: 0.06), value: model.selectedSnipIDs.contains(snip.id))
        .accessibilityHidden(model.selectedSnipIDs.contains(snip.id))
        .transition(isSelecting ? .identity : .opacity)
        .tag(snip.id)
        .listRowSeparator(.hidden)
        .contextMenu {
            if !model.holdsSnipEdit {
                itemContextActions(for: snip)
            } else if model.canBeginInlineSnipEdit(snip) {
                editButton(for: snip)
            }
        }
        .moveDisabled(reorderLocked || snip.isPinned)
    }

    private func move(from source: IndexSet, to destination: Int, offset: Int) {
        var orderedIDs = displayedSnips.map(\.id)
        orderedIDs.move(fromOffsets: IndexSet(source.map { $0 + offset }), toOffset: destination + offset)
        Task { _ = await model.placeVisibleSnips(orderedIDs) }
    }

    private func endSelection() {
        transfers.cancelAll()
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
            model.endSelectingSnips()
        }
    }

    private func gather(_ snip: Snip, sourceIsSelecting: Bool? = nil) {
        guard !model.isPerformingGatheredAction, !model.selectedSnipIDs.contains(snip.id) else { return }
        if !reduceMotion, let source = gatheringFrames.rows[snip.id], !source.isEmpty {
            let flight = GatheringFlight(
                snip: snip,
                source: source,
                sourceIsSelecting: sourceIsSelecting ?? isSelecting,
                destination: nil
            )
            // Hide the source before List snapshots its removal. The transfer covers
            // this brief fade; the transparent native cell can then close the gap.
            transfers.begin(flight)
            model.selectSnips(model.selectedSnipIDs.union([snip.id]))
        } else {
            model.selectSnips(model.selectedSnipIDs.union([snip.id]))
        }
    }

    private func finishDeparture(of id: UUID, departure: UUID) {
        guard transfers.departure(of: id) == departure else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
            transfers.finishDeparture(of: id, departure: departure)
        }
    }

    private func performGatheredAction(
        _ action: @escaping @MainActor () async -> Bool,
        requiresEmptySelection: Bool = false
    ) {
        guard isActivePage, isSelecting, displayedListID == model.lastSelectedListID else { return }
        // Starting now marks the model busy before this tap returns.
        Task.immediate { @MainActor in
            if await model.performGatheredAction(requiresEmptySelection: requiresEmptySelection, action) {
                endSelection()
            }
        }
    }

    private func deleteGatheredSnips() {
        performGatheredAction({ await model.deleteSelection() }, requiresEmptySelection: true)
    }

    private func moveGatheredSnips(to listID: UUID) {
        guard model.moveDestinations(for: model.selectedSnips).contains(where: { $0.id == listID }) else { return }
        performGatheredAction({ await model.moveSelection(to: listID) }, requiresEmptySelection: true)
    }

    private var isSelecting: Bool {
        editMode.isEditing
    }

}

/// A tap anywhere on the row expands or collapses its long text. Editing is in the row's menu.
private struct ExpandableRow<Content: View>: View {
    @ViewBuilder let content: (_ expansionRequests: Int) -> Content
    @State private var expansionRequests = 0

    var body: some View {
        content(expansionRequests)
            .contentShape(Rectangle())
            .onTapGesture { expansionRequests += 1 }
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Touch and hold for actions.")
            .accessibilityAction { expansionRequests += 1 }
    }
}

struct CollectionEmptyState: View {
    let title: String
    let systemImage: String
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .appFont(.title3, weight: .regular)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(title).appFont(.subheadline, weight: .semibold)
            Text(detail)
                .appFont(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

struct LibrarySearchView: View {
    let model: IOSAppModel
    let clipboard: IOSClipboardModel
    let copyShare: IOSCopyShareCoordinator
    var keepsResultsListMounted = false
    @State private var previewURL: URL?
    private var inlineEditDraft: SnipEditorDraft? { model.snipEditorDraft }

    var body: some View {
        let query = model.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = LibrarySearchResults(
            query: query,
            snips: model.snips,
            lists: model.lists,
            clipboard: clipboard.entries,
            sortMode: model.sortMode,
            originFilter: model.originFilter,
            sourceLabel: { $0.displaySourceLabel }
        )
        let hasResults = !results.isEmpty
        Group {
            if keepsResultsListMounted || hasResults {
                resultsList(results)
                    .accessibilityIdentifier("global-search-results", isEnabled: hasResults)
                    .overlay {
                        if !hasResults { emptyState(hasQuery: !query.isEmpty) }
                    }
            } else {
                emptyState(hasQuery: !query.isEmpty)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .attachmentPreview($previewURL)
        .task { await clipboard.load() }
    }

    private func emptyState(hasQuery: Bool) -> some View {
        CollectionEmptyState(
            title: hasQuery ? String(localized: "No results") : String(localized: "Search"),
            systemImage: "magnifyingglass",
            detail: hasQuery ? String(localized: "Try another search.") : String(localized: "Search every list and Clipboard.")
        )
        .accessibilityIdentifier(hasQuery ? "empty-search" : "search-prompt")
    }

    private func resultsList(_ results: LibrarySearchResults) -> some View {
        List {
            ForEach(results.lists) { group in
                Section {
                    ForEach(group.snips) { snip in
                        snipResult(snip)
                    }
                } header: {
                    Label {
                        Text(group.list.displayName)
                    } icon: {
                        SnipListMarkView(list: group.list, diameter: 20)
                    }
                    .foregroundStyle(group.list.accent.color)
                    .accessibilityIdentifier("search-section-\(group.list.id)")
                }
            }
            if !results.clipboard.isEmpty {
                Section {
                    ForEach(results.clipboard) { entry in
                        clipboardResult(entry)
                    }
                } header: {
                    Label("Clipboard", systemImage: "clipboard")
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("search-section-clipboard")
                }
            }
        }
        .listStyle(.plain)
        .textCase(nil)
        .scrollDismissesKeyboard(.immediately)
    }

    private func snipResult(_ snip: Snip) -> some View {
        SnipMarkdownContent(source: snip.content) { text in
            ExpandableRow { expansionRequests in
                IOSItemRow {
                    SnipCopyControl(appearance: listAppearance(for: snip, in: model.lists), isPinned: snip.isPinned) {
                        model.yieldUnchangedSnipEdit()
                        Task { await copyShare.copy(snips: [snip], model: model) }
                    }
                    .accessibilityLabel(snip.isPinned ? "Copy Pinned Snip" : "Copy Snip")
                    .accessibilityIdentifier("copy-search-snip-\(snip.id)")
                } content: {
                    SnipContentView(
                        snip: snip,
                        text: text,
                        model: model,
                        isRecovered: model.isRecoveredSnip(snip.id),
                        onPreviewAttachment: { attachment in
                            Task { previewURL = await model.prepareAttachmentPreview(attachment.id) }
                        },
                        showsPin: false,
                        showsLinks: true,
                        expansionRequests: expansionRequests
                    )
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(SnipContentView.accessibilityLabel(for: snip, text: text))
                .accessibilityValue(snip.isPinned ? String(localized: "Pinned") : SnipCompletionLanguage.stateTitle(isDone: snip.isDone))
            }
            .accessibilityAction(named: "Edit") { beginEditing(snip) }
            .accessibilityIdentifier("search-snip-\(snip.id)")
        }
        .listRowSeparator(.hidden)
        .contextMenu {
            if model.canBeginInlineSnipEdit(snip) {
                Button("Edit", systemImage: "pencil") { beginEditing(snip) }
                    .accessibilityIdentifier("edit-snip")
            }
            if !model.holdsSnipEdit {
                Button("Copy", systemImage: "doc.on.doc") {
                    model.yieldUnchangedSnipEdit()
                    Task { await copyShare.copy(snips: [snip], model: model) }
                }
                MoveSnipMenu(model: model, snip: snip)
            }
        }
    }

    /// Search closes and the snip's list opens, where the composer edits it.
    private func beginEditing(_ snip: Snip) {
        model.beginInlineSnipEditFromSearch(snip)
    }

    private func clipboardResult(_ entry: ClipboardEntry) -> some View {
        ClipboardItemRow(entry: entry, model: clipboard) {
            copyShare.copyClipboardEntry(entry, clipboard: clipboard, model: model)
        }
        .listRowSeparator(.hidden)
        .accessibilityIdentifier("search-clipboard-\(entry.id)")
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") {
                copyShare.copyClipboardEntry(entry, clipboard: clipboard, model: model)
            }
            Button(entry.isPinned ? "Unpin" : "Pin", systemImage: "pin") {
                Task { await clipboard.togglePin(entry) }
            }
        }
    }

}

private final class GatheringFrames {
    var rows: [UUID: CGRect] = [:]
}

/// Observe only the source fade, so unrelated transfer animations cannot delay
/// the native List closing its now-transparent cell.
nonisolated private struct SelectionSourceVisibility: AnimatableModifier {
    var opacity: Double
    let completed: @MainActor @Sendable () -> Void

    var animatableData: Double {
        get { opacity }
        set {
            opacity = newValue
            if newValue == 0 {
                let completed = completed
                Task { @MainActor in completed() }
            }
        }
    }

    @MainActor func body(content: Content) -> some View {
        content.opacity(opacity)
    }
}

/// Starts a list's Done section and collapses or expands it.
private struct IOSDoneSectionHeader: View {
    let section: SnipDoneSection
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .rotationEffect(.degrees(section.isCollapsed ? 0 : 90))
                    .imageScale(.small)
                Text(section.headerTitle)
                Spacer(minLength: 0)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .moveDisabled(true)
        .accessibilityLabel(section.headerTitle)
        .accessibilityValue(section.isCollapsed ? String(localized: "Collapsed") : String(localized: "Expanded"))
        .accessibilityHint(SnipDoneSection.toggleTitle(isCollapsed: section.isCollapsed))
        .accessibilityIdentifier("done-section-header")
    }
}

/// Says how many Done snips the limits hide and shows them for now.
private struct IOSDoneSectionFooter: View {
    let section: SnipDoneSection
    let tint: Color
    let reveal: () -> Void

    var body: some View {
        HStack {
            Text(section.hiddenTitle)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button(SnipDoneSection.showHiddenTitle, action: reveal)
                .buttonStyle(.borderless)
                .fontWeight(.semibold)
                .foregroundStyle(tint)
                .frame(minHeight: 44)
                .accessibilityIdentifier("done-section-show-hidden")
        }
        .font(.subheadline)
        .listRowSeparator(.hidden)
        .moveDisabled(true)
    }
}
