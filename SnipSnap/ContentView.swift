import QuickLook
import SnipSnapCloud
import SnipSnapCore
import SwiftUI
import UniformTypeIdentifiers

private enum FileImportTarget {
    case composer(UUID, scope: String)
    case edit(UUID)
}

@MainActor
enum StandaloneFileImporter {
    static func makePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.data]
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        return panel
    }
}

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.libraryAccounts) private var accounts
    @EnvironmentObject private var shortcutSettings: ShortcutSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.openSettings) private var openSettings
    let coordinator: AppCoordinator
    @ObservedObject private var accessibilityPermissions: AccessibilityPermissionController
    @ObservedObject private var clipboardHistory: ClipboardHistory
    @ObservedObject private var panelDialogs: PanelDialogPresentationState
    @ObservedObject private var fileDropController: PanelFileDropController
    private let syncedContentSettings: SyncedContentSettingsModel?
    private let dragSessionController: PanelDragSessionController

    @State private var entryDrafts: [UUID: ComposerDraft] = [:]
    @State private var showingNewList = false
    @State private var showingViewOptions = false
    @State private var newListMovingIDs: Set<UUID> = []
    @State private var showingFileImporter = false
    @State private var fileImportTarget: FileImportTarget?
    @State private var showingClearClipboard = false
    @State private var clipboardSelection = SnipSelection.Update.empty
    @State private var showingRecoveryReview = false
    @State private var inlineEntryHeights: [UUID: CGFloat] = [:]
    @State private var isSavingInlineEntry = false
    private struct SendDestinationRequest {
        let sourceID: UUID
        let libraryRevision: UUID
    }
    @State private var sendDestination: SendDestinationRequest?
    @State private var previewURLs: [URL] = []
    @State private var selectedPreviewURL: URL?
    @StateObject private var commandNumberPicker = CommandNumberPicker()
    @FocusState private var focusedTarget: PanelFocusTarget?
#if DEBUG
    @AppStorage(PanelListSwitcherStyle.storageKey) private var listSwitcher = PanelListSwitcherStyle.initial
    @State private var switcherMinimumWidth: CGFloat = 0
#else
    private let listSwitcher = PanelListSwitcherStyle.bar
    private let switcherMinimumWidth: CGFloat = 0
#endif

    init(
        coordinator: AppCoordinator,
        fileDropController: PanelFileDropController,
        dragSessionController: PanelDragSessionController,
        syncedContentSettings: SyncedContentSettingsModel? = nil
    ) {
        self.coordinator = coordinator
        self.syncedContentSettings = syncedContentSettings
        _accessibilityPermissions = ObservedObject(
            wrappedValue: coordinator.accessibilityPermissions
        )
        _clipboardHistory = ObservedObject(wrappedValue: coordinator.clipboardHistory)
        _panelDialogs = ObservedObject(wrappedValue: coordinator.panelDialogs)
        self.dragSessionController = dragSessionController
        _fileDropController = ObservedObject(wrappedValue: fileDropController)
    }

    var body: some View {
        GlassEffectContainer(spacing: 0) {
            panelShell
                .disabled(panelDialogs.isPresented && listEditor == nil)
                .accessibilityHidden(panelDialogs.isPresented && listEditor == nil)
        }
        .overlayPreferenceValue(PanelRailHoverKey.self) { PanelRailHoverName(hover: $0) }
        .overlayPreferenceValue(RailDeleteAnchor.self) { anchor in
            if let session = panelDialogs.railList, let list = session.deleting {
                RailDeletePrompt(list: list, anchor: anchor, cancel: {
                    coordinator.dismissRailList(session)
                }, confirm: {
                    guard panelDialogs.railList === session else { return }
                    coordinator.dismissRailList(session)
                    Task { await model.deleteList(list) }
                })
            }
        }
        .padding(AppWindowDefaults.effectGutter)
#if DEBUG
        .overlay(alignment: .bottom) {
            if DevelopmentBuildIdentity.current != nil {
                PanelListSwitcherPicker(style: $listSwitcher).padding(.bottom, 2)
                    .disabled(panelDialogs.isPresented)
            }
        }
        .onChange(of: listSwitcher, initial: true) { _, style in
            guard DevelopmentBuildIdentity.current != nil else { return }
            // The panel exists only after its first content view loads.
            Task { @MainActor in
                // This minimum also becomes the panel's. Raising it before the panel grows would stretch
                // a narrow panel first, and lowering it afterwards would stop the panel from shrinking.
                if style.extraPanelWidth < switcherMinimumWidth {
                    switcherMinimumWidth = style.extraPanelWidth
                    await Task.yield()
                }
                PanelListSwitcherWindow.apply(style, isRightToLeft: layoutDirection == .rightToLeft)
                switcherMinimumWidth = style.extraPanelWidth
            }
        }
#endif
        .overlay(alignment: .topTrailing) {
            if let developmentBuild = DevelopmentBuildIdentity.current {
                DevelopmentBuildBadge(identity: developmentBuild)
                    .offset(
                        x: DevelopmentBuildBadge.panelXOffset,
                        y: DevelopmentBuildBadge.panelYOffset
                    )
            }
        }
        .appToast(
            showing: model.toast,
            close: model.closeSnackbar,
            isHidden: panelDialogs.isPresented,
            bottomInset: AppWindowDefaults.effectGutter
                + (model.isShowingClipboard && !model.isSearchExpanded ? PanelControlMetrics.inlineEntryBaseHeight : 0)
                + (model.isSearchExpanded || listSwitcher != .bar
                    ? 0 : PanelControlMetrics.tabBarHeight + SnipSnapSpacing.relatedContent)
                + (model.isSearchExpanded || model.isShowingClipboard
                    ? 0 : inlineEntryHeight(for: model.activeListID) + PanelControlMetrics.inlineEntryInset * 2),
            leadingInset: listSwitcher.extraPanelWidth,
            onAction: model.performToastAction,
            onDismiss: model.dismissToast
        )
        .background {
            if !panelDialogs.isPresented {
                PanelDragRegion()
            }
        }
        .glassMenuHost(isBlocked: panelDialogs.isPresented || selectedPreviewURL != nil)
        .tint(SnipSnapTheme.controlTint)
        .preferredColorScheme(model.appearance.colorScheme)
        .quickLookPreview($selectedPreviewURL, in: previewURLs)
        .onChange(of: showingFileImporter) { _, isPresented in
            if isPresented { presentStandaloneFileImporter() }
        }
        .onReceive(fileDropController.fileDrops) { urls in
            guard coordinator.libraries.model === model, !panelDialogs.isPresented else { return }
            if let session = model.inlineEditSessionID {
                model.addInlineEditAttachments(urls, to: session)
            } else {
                _ = attachDroppedFiles(urls)
            }
        }
    }

    private var listEditor: RailListSession? {
        guard let session = panelDialogs.railList, session.deleting == nil else { return nil }
        return session
    }

    private var panelLayout: some View {
        let target = coordinator.libraries.panelSyncTarget(
            for: model, selected: accounts?.selected, deviceSettings: syncedContentSettings
        )
        return VStack(spacing: SnipSnapSpacing.relatedContent) {
            PanelHeaderView(
                model: model,
                accessibilityPermissions: accessibilityPermissions,
                focusedTarget: $focusedTarget,
                showingViewOptions: $showingViewOptions,
                closePanel: { coordinator.hidePanel() },
                expandSearch: { expandSearch() },
                collapseSearch: { collapseSearch() },
                reviewRecovery: { showingRecoveryReview = true },
                moveSelectionToNewList: {
                    newListMovingIDs = model.selection
                    showingNewList = true
                },
                selectAllVisible: selectAllVisible,
                clipboardActions: ClipboardHistoryActions(
                    history: clipboardHistory,
                    canSelectAll: !clipboardHistory.entries.isEmpty,
                    selectAll: {
                        let query = model.clipboardFilter.trimmingCharacters(in: .whitespacesAndNewlines)
                        let rows = clipboardHistory.search(query, options: model.clipboardViewOptions).entries
                        clipboardSelection = SnipSelection.all(rows.map(\.id))
                        focusedTarget = .clipboard
                    },
                    clear: { showingClearClipboard = true }
                ),
                syncedContentSettings: target.settings,
                syncNow: { await target.model.librarySync?.retry() }
            )
            // Lets the gaps between the top buttons move the panel, now that lists on the rail reorder.
            .panelSwitcherPressArea(in: Capsule(), opacity: listSwitcher == .rail ? 0.005 : 0)
            .padding(.leading, listSwitcher.extraPanelWidth)
            .disabled(listEditor != nil)
            .accessibilityHidden(listEditor != nil)

            if accessibilityPermissions.isSetupCardVisible {
                AccessibilitySetupCard(controller: accessibilityPermissions)
                    .disabled(listEditor != nil)
                    .accessibilityHidden(listEditor != nil)
                    .padding(.leading, listSwitcher.extraPanelWidth)
            }

            if !panelDialogs.isPresented {
                PanelFailureNotices(model: model)
                    .padding(.leading, listSwitcher.extraPanelWidth)
            }

            switch listSwitcher {
            case .bar:
                VStack(spacing: SnipSnapSpacing.relatedContent) {
                    mainPanel.background { fileDropRegion }
                    if !model.isSearchExpanded { listSwitcherView }
                }
            case .rail:
                HStack(alignment: .top, spacing: SnipSnapSpacing.relatedContent) {
                    listSwitcherView
                        .padding(.bottom, composerRowHeight)
                        .allowsHitTesting(!panelDialogs.isPresented)
                        .accessibilityHidden(panelDialogs.isPresented)
                    if let session = listEditor {
                        RailListEditor(session: session, model: model, coordinator: coordinator)
                            .id(session.id)
                            .transition(.opacity)
                    } else {
                        VStack(spacing: SnipSnapSpacing.relatedContent) {
                            mainPanel
                            separateComposer
                        }
                        .background { fileDropRegion }
                        .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: reduceMotion ? 0.1 : 0.16), value: listEditor?.id)
                .onChange(of: panelDialogs.railList?.id) { _, id in
                    if id != nil {
                        focusedTarget = nil
                    } else if !panelDialogs.isPresented {
                        focusedTarget = model.restingFocusTarget
                    }
                }
            }
        }
        .controlSize(.regular)
        .background {
            PanelDragRegion()
        }
        .frame(
            minWidth: AppWindowDefaults.minimumContentSize.width + switcherMinimumWidth,
            minHeight: AppWindowDefaults.minimumContentSize.height
        )
    }

    private var panelShell: some View {
        panelLayout
        .onAppear {
            coordinator.openSettingsAction = { openSettings() }
            cacheComposerDraft(for: model.activeListID)
            focusedTarget = model.restingFocusTarget
            commandNumberPicker.startMonitoring(onPick: pickCommandNumber)
            commandNumberPicker.setEnabled(hasCommandNumberFocus)
        }
        .onDisappear {
            if coordinator.libraries.model === model { coordinator.openSettingsAction = nil }
            commandNumberPicker.stopMonitoring()
        }
        .onChange(of: commandNumberScope, initial: true) { _, scope in
            commandNumberPicker.setScope(scope)
        }
        .onChange(of: hasCommandNumberFocus, initial: true) { _, isEnabled in
            commandNumberPicker.setEnabled(isEnabled)
        }
        .onChange(of: model.activeListID) { _, listID in
            sendDestination = nil
            cacheComposerDraft(for: listID)
        }
        .onChange(of: model.composerDraftScope) { _, _ in
            sendDestination = nil
        }
        .onChange(of: model.libraryRevision) { _, _ in
            sendDestination = nil
        }
        .onChange(of: panelDialogs.isPresented) { _, isPresented in
            if isPresented { sendDestination = nil }
        }
        .onChange(of: panelDialogs.isPresented && !panelDialogs.isClipboardPreview) { _, presented in
            // Preview restores the original field and its selection itself.
            if !presented && coordinator.acceptsClipboardActions { handlePanelFocusRequest(.clipboard) }
        }
        .onChange(of: model.isShowingClipboard) { _, showing in
            if showing {
                // As with the shortcut, let the header install its text field before requesting focus.
                handlePanelFocusRequest(.clipboard)
            } else {
                model.clipboardFilter = ""
            }
            sendDestination = nil
            updatePanelComposerExpansion(for: inlineEntryHeight(for: model.activeListID))
        }
        .onChange(of: model.isSearchExpanded) { _, _ in
            sendDestination = nil
            updatePanelComposerExpansion(for: inlineEntryHeight(for: model.activeListID))
        }
        .onChange(of: hasNoSearchMatches) { _, hasNoMatches in
            if hasNoMatches,
               model.isSearchExpanded,
               model.editingID == nil,
               (focusedTarget == .list(.search) || focusedTarget == nil) {
                focusedTarget = .search
            }
        }
        .onReceive(coordinator.panelFocusRequests, perform: handlePanelFocusRequest)
        .onChange(of: hasSnipCommandFocus, initial: true) { _, isActive in
            guard coordinator.libraries.model === model else { return }
            coordinator.setSnipCommandFocusActive(isActive)
        }
        .onExitCommand(perform: handleCancel)
        .onChange(of: showingNewList) { _, isPresented in
            if listSwitcher == .rail {
                guard isPresented else { return }
                coordinator.presentRailList(.create(newListMovingIDs))
                newListMovingIDs = []
                showingNewList = false
            } else {
                presentNewListDialog(isPresented: isPresented)
            }
        }
        .onChange(of: showingRecoveryReview) { _, isPresented in
            presentRecoveryDialog(isPresented: isPresented)
        }
        .onChange(of: model.pendingImportPreview, initial: true) { _, preview in
            presentBackupImportDialog(isPresented: preview != nil)
        }
        .onChange(of: showingClearClipboard) { _, isPresented in
            presentClearClipboardDialog(isPresented: isPresented)
        }
        .onChange(of: model.clipboardHistory.persistenceError, initial: true) { _, error in
            guard let error else { return }
            model.clipboardHistory.dismissPersistenceError()
            model.presentError(
                error,
                title: String(localized: "Couldn’t Save Clipboard History")
            )
        }
        .onChange(of: accessibilityPermissions.isRepairPresented) { _, isPresented in
            presentAccessibilityDialog(isPresented: isPresented)
        }
        .onChange(of: model.dialogFailure?.id, initial: true) { _, _ in
            coordinator.updatePresentedError()
        }
    }

    private func handlePanelFocusRequest(_ request: PanelFocusRequest) {
        switch request {
        case .search:
            expandSearch()
        case .clipboard:
            focusedTarget = nil
            Task { @MainActor in
                await Task.yield()
                if coordinator.acceptsClipboardActions { focusedTarget = .clipboard }
            }
        case .inlineEntry:
            collapseSearch(focus: .inlineEntry)
        }
    }

    private func presentNewListDialog(isPresented: Bool) {
        guard isPresented else {
            coordinator.dismissPanelDialog(id: .newList)
            if model.inlineFailure?.operation == "list.create" { model.dismissPresentedError() }
            newListMovingIDs = []
            focusedTarget = .list(model.listScope)
            return
        }
        coordinator.presentPanelDialog(id: .newList, title: String(localized: "New list")) {
            showingNewList = false
        } content: {
            NewSnipListSheet(
                model: model,
                isPresented: $showingNewList,
                movingIDs: newListMovingIDs
            )
        }
    }

    private func presentBackupImportDialog(isPresented: Bool) {
        guard isPresented else {
            coordinator.dismissPanelDialog(id: .backupImport)
            return
        }
        coordinator.presentPanelDialog(id: .backupImport, title: String(localized: "Import backup")) {
            model.cancelBackupImport()
        } content: {
            PanelConfirmationDialog(
                title: String(localized: "Import this backup?"),
                message: String(localized: "Merge this backup with your library.\n\n\(model.importPreviewSummary)"),
                confirmTitle: String(localized: "Import backup"),
                onConfirm: { Task { await model.confirmBackupImport() } },
                onCancel: model.cancelBackupImport
            )
        }
    }

    private func presentClearClipboardDialog(isPresented: Bool) {
        guard isPresented else {
            coordinator.dismissPanelDialog(id: .clearClipboardHistory)
            return
        }
        let history = model.clipboardHistory
        coordinator.presentPanelDialog(
            id: .clearClipboardHistory,
            title: String(localized: "Clear clipboard history")
        ) {
            showingClearClipboard = false
        } content: {
            PanelConfirmationDialog(
                title: String(localized: "Clear unpinned history?"),
                message: history.syncIsActive
                    ? String(localized: "All unpinned items across synced devices will be cleared, including hidden items. Pinned items stay.")
                    : String(localized: "All unpinned items on this Mac will be cleared, including hidden items. Pinned items stay."),
                confirmTitle: String(localized: "Clear unpinned history"),
                isDestructive: true,
                onConfirm: {
                    showingClearClipboard = false
                    history.clear()
                },
                onCancel: { showingClearClipboard = false }
            )
        }
    }

    private func presentRecoveryDialog(isPresented: Bool) {
        guard isPresented else {
            coordinator.dismissPanelDialog(id: .recovery)
            return
        }
        coordinator.presentPanelDialog(id: .recovery, title: String(localized: "Needs attention")) {
            showingRecoveryReview = false
        } content: {
            MacRecoveryReviewSheet(model: model) {
                showingRecoveryReview = false
            }
        }
    }

    private func presentAccessibilityDialog(isPresented: Bool) {
        guard isPresented else {
            coordinator.dismissPanelDialog(id: .accessibility)
            return
        }
        coordinator.presentPanelDialog(
            id: .accessibility,
            title: String(localized: "Accessibility Access Needed")
        ) {
            accessibilityPermissions.isRepairPresented = false
        } content: {
            AccessibilityRepairView(
                controller: accessibilityPermissions,
                dismiss: { accessibilityPermissions.isRepairPresented = false },
                performPrimaryAction: { coordinator.performAccessibilityRepairPrimaryAction() }
            )
        }
    }

    private var listSwitcherView: some View {
        SnipListTabBarView(
            style: listSwitcher,
            model: model,
            coordinator: coordinator,
            dragSessionController: dragSessionController,
            leaveSearch: { collapseSearch() },
            railSession: panelDialogs.railList
        ) {
            newListMovingIDs = []
            showingNewList = true
        }
    }

    private var composerIsSeparate: Bool { listSwitcher == .rail }

    /// The separate composer and the gap above it. The rail ends above it so New List never sits beside
    /// Add Attachment. Pages without a composer keep the space, so a long rail doesn't move between them.
    private var composerRowHeight: CGFloat {
        let hasComposer = listEditor == nil && !model.isSearchExpanded && !model.isShowingClipboard
        let height = hasComposer ? inlineEntryHeight(for: model.activeListID) : PanelControlMetrics.inlineEntryBaseHeight
        return height - PanelControlMetrics.inlineEntryInset * 2 + SnipSnapSpacing.relatedContent
    }

    @ViewBuilder
    private var separateComposer: some View {
        if !model.isSearchExpanded, case .list(let listID) = selectedPage {
            inlineEntry(for: listID, isInteractive: true)
                .panelSwitcherPressArea(in: RoundedRectangle(
                    cornerRadius: PanelControlMetrics.compactComposerHeight / 2, style: .continuous
                ))
                .onGeometryChange(for: CGFloat.self) { proxy in
                    // The panel sizes itself for a composer with its inset, as inside the page.
                    proxy.size.height + PanelControlMetrics.inlineEntryInset * 2
                } action: { height in
                    cacheInlineEntryHeight(height, for: listID, updatePanel: true)
                }
                .onAppear { updatePanelComposerExpansion(for: inlineEntryHeight(for: listID)) }
                .id(listID)
        }
    }

    private var fileDropRegion: some View {
        PanelFileDropRegion(controller: fileDropController, isEnabled: acceptsFileDrops)
    }

    private func presentStandaloneFileImporter() {
        showingFileImporter = false
        guard let target = fileImportTarget else { return }
        let panel = StandaloneFileImporter.makePanel()
        guard coordinator.presentOpenPanel(panel, completion: { urls in
            guard let urls else { return }
            handleFileImport(urls, target: target)
        }) else {
            fileImportTarget = nil
            return
        }
        fileImportTarget = nil
    }

    private func handleFileImport(_ urls: [URL], target: FileImportTarget) {
        switch target {
        case .edit(let session):
            model.addInlineEditAttachments(urls, to: session)
        case .composer(let listID, let scope) where scope == model.composerDraftScope:
            model.addDraftAttachments(urls, to: listID)
            cacheComposerDraft(for: listID)
        case .composer:
            break
        }
    }

    private var mainPanel: some View {
        let shape = RoundedRectangle(
            cornerRadius: PanelShapeMetrics.paneCornerRadius,
            style: .continuous
        )
        return PanelTabPager(
            selectedPage: selectedPage,
            pages: PanelTabPage.ordered(lists: model.displayedLists),
            // As on iPad, the page changes at once beside the rail; only the lens moves.
            animatesChanges: !model.isSearchExpanded && listSwitcher == .bar,
            onSelectionChange: { commandNumberPicker.setOrderedTargets([]) }
        ) { page, isInteractive in
            tabPage(page, isInteractive: isInteractive)
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                PanelTrackpadSwipeObserver(
                    excludedBottomHeight: model.isShowingClipboard || model.isSearchExpanded || composerIsSeparate
                        ? 0
                        : inlineEntryHeight(for: model.activeListID),
                    canNavigate: {
                        !panelDialogs.isPresented
                            && model.editingID == nil
                            && !model.isSearchExpanded
                            && selectedPreviewURL == nil
                            && !model.lists.isEmpty
                    },
                    navigate: selectAdjacentPage
                )
            }
            .clipShape(shape)
            .panelGlassSurface(in: shape)
            .panelDropTargetState(
                in: shape,
                isTargeted: acceptsFileDrops && fileDropController.isTargeted
            )
            .overlay {
                PanelResizeSurface(minimumSize: listSwitcher.minimumPanelSize)
                    .accessibilityHidden(true)
            }
            .onChange(of: controlActiveState) { _, state in
                if state != .key { sendDestination = nil }
            }
    }

    private var hasSnipCommandFocus: Bool {
        !panelDialogs.isPresented
            && focusedTarget == .list(model.listScope)
            && model.editingID == nil
            && controlActiveState == .key
    }

    private var selectedPage: PanelTabPage {
        model.isShowingClipboard ? .clipboard : .list(model.activeListID)
    }

    private func selectAdjacentPage(_ direction: PanelSwipeDirection) {
        let pages = PanelTabPage.ordered(lists: model.displayedLists)
        guard let destination = selectedPage.adjacent(
            direction,
            in: pages,
            layoutDirection: layoutDirection
        ) else { return }
        destination.select(in: model)
    }

    private var acceptsFileDrops: Bool {
        !panelDialogs.isPresented
            && (model.editingID != nil || (!model.isSearchExpanded && !model.isShowingClipboard))
    }

    private var hasNoSearchMatches: Bool {
        model.filteredSnips.isEmpty && model.clipboardSearchMatches.isEmpty
    }

    private var commandNumberScope: PanelListScope? {
        guard model.isSearchExpanded else { return .page }
        return model.hasActiveQuery && !hasNoSearchMatches ? .search : nil
    }

    private var hasCommandNumberFocus: Bool {
        !panelDialogs.isPresented && sendDestination?.sourceID == nil
            && controlActiveState == .key && model.editingID == nil
    }

    private func pickCommandNumber(_ target: CommandNumberTarget) {
        guard coordinator.libraries.model === model else { return }
        // Command-number keys run the main action, as Return does.
        let action = ClipboardAction.main(coordinator.panelUse.setting)
        switch target {
        case .snip(let id):
            guard let snip = model.snips.first(where: { $0.id == id }) else { return }
            coordinator.deliver(action, snips: [snip], destination: coordinator.pasteDestination)
        case .clipboardEntry(let id):
            coordinator.deliver(action, entryID: id, destination: coordinator.pasteDestination)
        }
    }

    private func expandSearch() {
        guard model.editingID == nil else { return }
        if !model.isSearchExpanded {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                model.enterSearch()
            }
        }
        Task { @MainActor in
            await Task.yield()
            if model.isSearchExpanded { focusedTarget = .search }
        }
    }

    private func collapseSearch(focus: PanelFocusTarget? = nil) {
        guard model.editingID == nil else { return }
        focusedTarget = nil
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.14)) {
            model.exitSearch()
        }
        Task { @MainActor in
            await Task.yield()
            guard !model.isSearchExpanded, model.editingID == nil else { return }
            guard focus != .inlineEntry || !model.isShowingClipboard else { return }
            focusedTarget = focus ?? model.restingFocusTarget
        }
    }

    /// Header controls stay disabled until the closed editor's update renders,
    /// so focus waits one turn, as in `collapseSearch`.
    private func restoreFocusAfterInlineEdit() {
        guard model.editingID == nil else { return }
        focusedTarget = nil
        Task { @MainActor in
            await Task.yield()
            guard model.editingID == nil else { return }
            focusedTarget = model.focusTargetAfterInlineEdit
        }
    }

    @ViewBuilder
    private func tabPage(_ page: PanelTabPage, isInteractive: Bool) -> some View {
        ZStack(alignment: .bottom) {
            pageContent(for: page, isInteractive: isInteractive)

            if !composerIsSeparate, !model.isSearchExpanded, case .list(let listID) = page {
                inlineEntry(for: listID, isInteractive: isInteractive)
                    .padding(PanelControlMetrics.inlineEntryInset)
                    .background {
                        ZStack {
                            PanelDragRegion()
                            PanelDragBlockingRegion(
                                controller: dragSessionController
                            )
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        cacheInlineEntryHeight(
                            height,
                            for: listID,
                            updatePanel: isInteractive
                        )
                    }
                    .onChange(of: isInteractive, initial: true) { _, isInteractive in
                        guard isInteractive, page == selectedPage else { return }
                        updatePanelComposerExpansion(for: inlineEntryHeight(for: listID))
                    }
                    .zIndex(1)
            }
        }
    }

    @ViewBuilder
    private func pageContent(
        for page: PanelTabPage,
        isInteractive: Bool
    ) -> some View {
        if model.isSearchExpanded {
            if model.hasActiveQuery {
                globalSearchResults(for: page, isInteractive: isInteractive)
            } else {
                emptyState
            }
        } else if case .clipboard = page {
            ClipboardListView(
                model: model,
                coordinator: coordinator,
                dragSessionController: dragSessionController,
                commandNumberPicker: commandNumberPicker,
                focusedTarget: $focusedTarget,
                isInteractive: isInteractive,
                selection: $clipboardSelection,
                onPreviewClipboardEntry: openClipboardPreview,
                onPreviewAttachments: openAttachmentPreview
            )
        } else if case .list(let listID) = page {
            if model.filteredSnips(in: listID).isEmpty && model.doneSection(in: listID) == nil {
                ZStack {
                    savedSnipList(for: listID, isInteractive: isInteractive)
                    emptyState
                        .allowsHitTesting(false)
                }
            } else {
                savedSnipList(for: listID, isInteractive: isInteractive)
            }
        }
    }

    @ViewBuilder
    private func globalSearchResults(
        for page: PanelTabPage,
        isInteractive: Bool
    ) -> some View {
        if hasNoSearchMatches {
            emptyState
        } else {
            switch page {
            case .list(let listID):
                savedSnipList(for: listID, isInteractive: isInteractive)
            case .clipboard:
                savedSnipList(for: model.activeListID, isInteractive: isInteractive)
            }
        }
    }

    private func savedSnipList(
        for listID: UUID,
        isInteractive: Bool
    ) -> some View {
        SnipListView(
            model: model,
            displayedListID: listID,
            scope: model.listScope,
            isInteractive: isInteractive,
            dragSessionController: dragSessionController,
            commandNumberPicker: commandNumberPicker,
            focusedTarget: $focusedTarget,
            moveSelectionToNewList: { ids in
                newListMovingIDs = ids
                showingNewList = true
            },
            requestFileImport: { sessionID in
                fileImportTarget = .edit(sessionID)
                showingFileImporter = true
            },
            captureScreenAreaForEdit: captureScreenAreaForEdit,
            bottomContentInset: model.isSearchExpanded || composerIsSeparate ? 0 : inlineEntryHeight(for: listID),
            clipboardEntries: model.clipboardSearchMatches,
            clipboardFilePreviewRevision: clipboardHistory.filePreviewRevision,
            clipboardDestination: coordinator.clipboardDestination,
            canPasteClipboard: accessibilityPermissions.isGranted,
            panelUse: coordinator.panelUse,
            chord: { coordinator.shortcutSettings.chord(for: $0) },
            clipboardEntryMenu: { chosen, colorScheme in
                ClipboardEntryMenu(
                    chosen: chosen, lists: model.lists, coordinator: coordinator,
                    showsShortcuts: false, colorScheme: colorScheme, canEdit: false
                )
            },
            onClipboardCommand: performSearchClipboardCommand,
            onClipboardUse: { action, entry in
                ClipboardEntryMenu.deliver(action, [entry], coordinator: coordinator)
            },
            onDeliverSnips: { action, snips in
                coordinator.deliver(action, snips: snips, destination: coordinator.pasteDestination)
            },
            onDeliverInOrder: { snips in
                _ = coordinator.startSnipSequence(snips, destination: coordinator.pasteDestination)
            },
            onPreviewClipboardEntry: openClipboardPreview,
            onPreviewAttachments: openAttachmentPreview,
            onRemovePreviewURL: removePreviewURL,
            onInlineEditEnd: restoreFocusAfterInlineEdit
        )
    }

    /// Clipboard rows in Search take the same commands as in Clipboard, on one row.
    private func performSearchClipboardCommand(_ command: PanelRowCommand, _ entry: ClipboardEntry) {
        let history = model.clipboardHistory
        switch command {
        case .copy, .paste, .plainText:
            let action: ClipboardAction = switch command {
            case .paste: .paste
            case .plainText(let pastes): pastes ? .pastePlainText : .copyPlainText
            default: .copy
            }
            ClipboardEntryMenu.deliver(action, [entry], coordinator: coordinator)
        case .preview:
            guard model.isSearchExpanded else { return }
            openClipboardPreview(entry.id)
        case .togglePin:
            Task { await history.togglePinned(id: entry.id) }
        case .addTo(let listID, _):
            Task { _ = await model.saveClipboardEntry(entry, to: listID) }
        case .delete:
            model.deleteClipboardEntries([entry.id])
        case .edit, .merge, .inOrder, .setDone, .moveToList, .addToList:
            break
        }
    }

    private var emptyState: some View {
        PanelEmptyStateView(
            model: model,
            captureShortcutName: shortcutSettings.configuration.captureSelection.displayName
        )
    }

    private func inlineEntry(for listID: UUID, isInteractive: Bool) -> some View {
        let draft = composerDraft(for: listID)
        let list = model.displayedLists.first(where: { $0.id == listID }) ?? .inbox
        return HStack(alignment: .bottom, spacing: SnipSnapSpacing.relatedContent) {
            inlineAttachmentMenu(for: listID)

            VStack(alignment: .leading, spacing: SnipSnapSpacing.relatedContent) {
                if !draft.attachments.isEmpty {
                    AttachmentPreviewStrip(
                        items: draft.attachments.map(AttachmentPreviewItem.init(url:)),
                        onPreview: { item in
                            guard let url = item.url else { return }
                            openAttachmentPreview(draft.attachments, selectedURL: url)
                        },
                        onRemove: { item in
                            guard let url = item.url else { return }
                            removePreviewURL(url)
                            model.removeDraftAttachment(url, from: listID)
                            cacheComposerDraft(for: listID)
                        }
                    )
                    .padding(.horizontal, SnipSnapSpacing.controlContentInset)
                    .padding(.top, PanelControlMetrics.inputVerticalPadding)
                }

                HStack(alignment: .bottom, spacing: SnipSnapSpacing.relatedContent) {
                    inlineEntryField(for: listID, list: list, isInteractive: isInteractive)
                        .padding(.leading, SnipSnapSpacing.controlContentInset)
                        .padding(
                            .top,
                            draft.attachments.isEmpty
                                ? PanelControlMetrics.inputVerticalPadding
                                : 0
                        )
                        .padding(.bottom, PanelControlMetrics.inputVerticalPadding)
                        .frame(minHeight: PanelControlMetrics.compactComposerHeight)

                    GlassEffectContainer {
                        inlineSendButton(for: listID, list: list, isInteractive: isInteractive)
                            .padding([.trailing, .bottom], PanelControlMetrics.sendInset)
                    }
                }
            }
            .panelEmbeddedInputSurface(
                minHeight: PanelControlMetrics.compactComposerHeight,
                isSeparateComposer: composerIsSeparate
            )
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        .contentShape(.rect)
    }

    private func inlineAttachmentMenu(for listID: UUID) -> some View {
        Menu {
            Button("Choose Files…") {
                fileImportTarget = .composer(listID, scope: model.composerDraftScope)
                showingFileImporter = true
            }
            Button("Capture Screen Area…") { captureScreenArea(for: listID) }
        } label: {
            Image(systemName: "plus")
                .appFont(.body, weight: .semibold)
                .frame(
                    width: PanelControlMetrics.floatingIconLength,
                    height: PanelControlMetrics.floatingIconLength
                )
                .panelStandaloneActionControl(isSeparateComposer: composerIsSeparate)
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .help("Add Attachment")
        .accessibilityLabel("Add Attachment")
    }

    private func inlineEntryField(
        for listID: UUID,
        list: SnipList,
        isInteractive: Bool
    ) -> some View {
        PanelMultilineTextInput(
            "Add to \(list.displayName)…",
            text: entryText(for: listID),
            lineRange: PanelComposerMetrics.textLineRange,
            lineSpacing: PanelComposerMetrics.textLineSpacing,
            isFocused: isInteractive && focusedTarget == .inlineEntry,
            isAcceptingKeyboardInput: isInteractive && sendDestination?.sourceID == nil,
            // The panel gives files to an open snip edit, so the composer can't claim them then.
            attachesDroppedFiles: model.editingID == nil,
            onFocusChange: { isFocused in
                guard isInteractive, selectedPage == .list(listID) else { return }
                if isFocused {
                    focusedTarget = .inlineEntry
                } else if focusedTarget == .inlineEntry {
                    focusedTarget = nil
                }
            },
            onPasteImages: { pasteImagesIntoComposer($0, for: listID) },
            onPasteLargeText: { pasteLargeTextIntoComposer($0, for: listID) },
            onChooseDestination: { openSendDestinations(for: listID) },
            onSubmit: { saveInlineEntry(for: listID) }
        )
    }

    private func entryText(for listID: UUID) -> Binding<String> {
        let scope = model.composerDraftScope
        return Binding(
            get: { composerDraft(for: listID).text },
            set: { value in
                guard model.composerDraftScope == scope else { return }
                let draft = composerDraft(for: listID)
                if let pasted = LargePastedText.largeInsertion(
                    from: draft.text,
                    to: value
                ) {
                    pasteLargeTextIntoComposer(pasted, for: listID)
                    return
                }
                entryDrafts[listID] = ComposerDraft(
                    text: value,
                    attachments: draft.attachments
                )
                model.saveComposerText(value, for: listID)
                if !model.lists.contains(where: { $0.id == listID }) {
                    cacheComposerDraft(for: listID)
                }
            }
        )
    }

    private func inlineSendButton(
        for listID: UUID,
        list: SnipList,
        isInteractive: Bool
    ) -> some View {
        let colors = list.accent.sendColors(
            in: model.appearance.colorScheme ?? colorScheme,
            chrome: .glass
        )
        return AppMorphingSendControl(
            sourceID: listID,
            isEnabled: isInteractive && canSaveInlineEntry(for: listID),
            tint: colors.tint,
            labelColor: colors.label,
            size: CGSize(
                width: PanelControlMetrics.actionWidth,
                height: PanelControlMetrics.actionHeight
            ),
            iconLength: PanelControlMetrics.actionIconLength,
            destinations: model.lists,
            isPresented: Binding(
                get: { isInteractive && sendDestination?.sourceID == listID },
                set: { isPresented in
                    if isPresented {
                        openSendDestinations(for: listID)
                    } else if sendDestination?.sourceID == listID {
                        sendDestination = nil
                        Task { @MainActor in
                            await Task.yield()
                            if model.activeListID == listID, sendDestination?.sourceID == nil {
                                focusedTarget = .inlineEntry
                            }
                        }
                    }
                }
            ),
            send: { saveInlineEntry(for: listID) },
            choose: { destinationID in
                guard let request = sendDestination, request.sourceID == listID else { return }
                sendDestination = nil
                saveInlineEntry(
                    for: listID, to: destinationID,
                    expectedLibraryRevision: request.libraryRevision
                )
            }
        )
    }

    private func openSendDestinations(for listID: UUID) {
        guard selectedPage == .list(listID), !panelDialogs.isPresented,
              !model.lists.isEmpty, canSaveInlineEntry(for: listID) else { return }
        sendDestination = SendDestinationRequest(sourceID: listID, libraryRevision: model.libraryRevision)
    }

    private func inlineEntryHeight(for listID: UUID) -> CGFloat {
        PanelComposerHeightCache.height(for: listID, in: inlineEntryHeights)
    }

    private func cacheInlineEntryHeight(
        _ height: CGFloat,
        for listID: UUID,
        updatePanel: Bool
    ) {
        guard PanelComposerHeightCache.update(
            height,
            for: listID,
            in: &inlineEntryHeights
        ) else { return }
        let height = inlineEntryHeight(for: listID)
        guard updatePanel, selectedPage == .list(listID) else { return }
        updatePanelComposerExpansion(for: height)
    }

    private func canSaveInlineEntry(for listID: UUID) -> Bool {
        let draft = composerDraft(for: listID)
        return !isSavingInlineEntry
            && selectedPreviewURL == nil
            && (!draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !draft.attachments.isEmpty)
    }

    private func composerDraft(for listID: UUID) -> ComposerDraft {
        let current = model.composerDraft(for: listID)
        if let cached = entryDrafts[listID], cached == current { return cached }
        return current
    }

    private func cacheComposerDraft(for listID: UUID) {
        entryDrafts[listID] = model.composerDraft(for: listID)
        if !model.lists.contains(where: { $0.id == listID }) {
            entryDrafts[SnipList.inboxID] = model.composerDraft(for: SnipList.inboxID)
        }
    }

    private func openClipboardPreview(_ entryID: UUID) {
        guard coordinator.libraries.model === model, !panelDialogs.isPresented,
              clipboardHistory.entry(id: entryID) != nil else { return }
        let restoreSelection = coordinator.captureFilterSelection()
        coordinator.presentPanelDialog(id: .clipboardPreview, title: String(localized: "Clipboard Preview")) {
            // Parent hiding also dismisses the preview, with dialog admission still blocked.
            guard !panelDialogs.isPresented else { return }
            focusedTarget = nil
            Task { @MainActor in
                // Wait for SwiftUI to re-enable the parent field.
                await Task.yield()
                guard coordinator.libraries.model === model, !panelDialogs.isPresented,
                      model.editingID == nil, model.isSearchExpanded || coordinator.acceptsClipboardActions,
                      restoreSelection?() != true else { return }
                focusedTarget = model.isSearchExpanded ? .search : .clipboard
            }
        } content: {
            ClipboardPreviewDialog(history: clipboardHistory, entryID: entryID) {
                coordinator.dismissPanelDialog(id: .clipboardPreview)
            }
        }
    }

    private func openAttachmentPreview(_ urls: [URL], selectedURL: URL) {
        guard coordinator.libraries.model === model else { return }
        sendDestination = nil
        previewURLs = urls
        selectedPreviewURL = selectedURL
    }

    private func removePreviewURL(_ url: URL) {
        if selectedPreviewURL == url {
            selectedPreviewURL = nil
        }
        previewURLs.removeAll { $0 == url }
    }

    private func attachDroppedFiles(_ urls: [URL]) -> Bool {
        guard !model.isShowingClipboard else { return false }
        let files = PanelFileDropValidation.existingFiles(in: urls)
        guard !files.isEmpty else { return false }

        let listID = model.activeListID
        model.addDraftAttachments(files, to: listID)
        cacheComposerDraft(for: listID)
        focusedTarget = .inlineEntry
        return true
    }

    @MainActor
    private func pasteLargeTextIntoComposer(_ text: String, for listID: UUID) {
        let scope = model.composerDraftScope
        model.runLibraryTask {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try LargePastedText.write(text) }
            }.value
            switch result {
            case .success(let url):
                guard model.composerDraftScope == scope else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                model.addTemporaryDraftAttachment(url, to: listID)
                cacheComposerDraft(for: listID)
            case .failure(let error):
                model.presentError(String(
                    localized: "Couldn’t prepare pasted text. Try again."
                ), operation: "composer.paste_stage", diagnosticCode: diagnosticErrorCode(error))
            }
        }
    }

    @MainActor
    private func pasteImagesIntoComposer(_ images: [PanelPastedImage], for listID: UUID) {
        let scope = model.composerDraftScope
        model.runLibraryTask {
            let result = await Task.detached(priority: .userInitiated) {
                PanelPastedImageStaging.write(images)
            }.value
            switch result {
            case .success(let urls):
                guard model.composerDraftScope == scope else {
                    for url in urls { try? FileManager.default.removeItem(at: url) }
                    return
                }
                for url in urls {
                    model.addTemporaryDraftAttachment(url, to: listID)
                }
                cacheComposerDraft(for: listID)
            case .failure(let error):
                model.presentError(error)
            }
        }
    }

    private func updatePanelComposerExpansion(for height: CGFloat) {
        guard coordinator.libraries.model === model else { return }
        let expansion = model.isShowingClipboard || model.isSearchExpanded
            ? 0
            : max(height - PanelControlMetrics.inlineEntryBaseHeight, 0)
        coordinator.updatePanelComposerExpansion(expansion)
    }

    private func saveInlineEntry(
        for listID: UUID, to destinationID: UUID? = nil, expectedLibraryRevision: UUID? = nil
    ) {
        let revision = expectedLibraryRevision ?? model.libraryRevision
        let text = composerDraft(for: listID).text
        let scope = model.composerDraftScope
        guard selectedPage == .list(listID), canSaveInlineEntry(for: listID) else { return }
        isSavingInlineEntry = true
        model.runLibraryTask {
            defer { isSavingInlineEntry = false }
            let saved = await model.saveComposerDraft(
                content: text, listID: listID, destinationListID: destinationID,
                expectedScope: scope, expectedLibraryRevision: revision
            )
            guard saved else {
                if !model.lists.contains(where: { $0.id == listID }) {
                    cacheComposerDraft(for: listID)
                }
                if model.activeListID == listID { focusedTarget = .inlineEntry }
                return
            }
            cacheComposerDraft(for: listID)
            if model.activeListID == listID {
                focusedTarget = .inlineEntry
            }
        }
    }

    private func captureScreenArea(for listID: UUID) {
        let scope = model.composerDraftScope
        let url = model.stageScreenCapture()
        runScreenCapture(to: url) { succeeded in
            guard model.composerDraftScope == scope else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            model.finishScreenCapture(url, in: listID, succeeded: succeeded)
            if succeeded { cacheComposerDraft(for: listID) }
        }
    }

    private func captureScreenAreaForEdit(
        completion: @escaping @MainActor (URL?) -> Void
    ) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Snip Snap Capture \(UUID().uuidString).png")
        runScreenCapture(to: url) { succeeded in
            guard succeeded else {
                try? FileManager.default.removeItem(at: url)
                completion(nil)
                return
            }
            completion(url)
        }
    }

    private func runScreenCapture(
        to url: URL,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        model.runLibraryTask {
            do {
                completion(try await InteractiveScreenCapture.capture(to: url))
            } catch {
                completion(false)
                model.presentError(
                    String(localized: "Couldn’t start screen capture. Try again."),
                    operation: "capture.screen", diagnosticCode: diagnosticErrorCode(error)
                )
            }
        }
    }

    private func selectAllVisible() {
        guard model.editingID == nil, model.canSelectVisibleSnips else { return }
        model.selectAllVisible()
        focusedTarget = .list(model.listScope)
    }

    private func handleCancel() {
        if let session = panelDialogs.railList {
            coordinator.dismissRailList(session)
            return
        }
        if showingViewOptions {
            showingViewOptions = false
            return
        }
        if sendDestination?.sourceID != nil {
            sendDestination = nil
            focusedTarget = .inlineEntry
            return
        }
        guard !panelDialogs.isPresented else { return }
        guard model.editingID == nil else { return }
        if model.isSearchExpanded {
            collapseSearch()
        } else if model.isShowingClipboard && !model.clipboardFilter.isEmpty {
            model.clipboardFilter = ""
            focusedTarget = .clipboard
        } else if focusedTarget == .inlineEntry {
            let listID = model.activeListID
            let draft = composerDraft(for: listID)
            if draft.text.isEmpty && draft.attachments.isEmpty {
                coordinator.hidePanel()
            } else {
                entryDrafts[listID] = ComposerDraft()
                model.clearDraft(for: listID)
            }
        } else if !model.selection.isEmpty {
            model.selection = []
        } else {
            coordinator.hidePanel()
        }
    }

}
