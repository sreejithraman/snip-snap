import AppKit
import SnipSnapCore
import SwiftUI

/// Inactive glass can otherwise wash out light labels over a bright window.
private struct ClipboardControlBacking: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        guard environment.isEnabled, environment.controlActiveState == .inactive else { return .clear }
        return SnipSnapColors.clipboardGlassBacking
    }
}

/// Match the composer controls, including when the floating Next panel can't become key.
struct ClipboardControlStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlActiveState) private var controlActiveState
    var primary = false

    func makeBody(configuration: Configuration) -> some View {
        // AppKit mutes tinted glass in inactive windows, including the nonactivating Next panel.
        let prominent = primary && controlActiveState == .key
        let label = prominent ? AnyShapeStyle(SnipSnapTheme.actionLabel) : SnipSnapColors.textPrimary
        let tint = prominent ? SnipSnapTheme.actionAccent : SnipSnapColors.nestedGlassTint
        configuration.label
            .appFont(.body, weight: primary ? .semibold : .medium)
            .foregroundStyle(isEnabled ? label : AnyShapeStyle(SnipSnapTheme.disabledActionGlassLabel))
            .padding(.horizontal, SnipSnapSpacing.controlContentInset)
            .frame(minWidth: PanelControlMetrics.compactControlLength, minHeight: PanelControlMetrics.compactControlLength)
            .panelGlassSurface(
                in: Capsule(), interactive: isEnabled,
                tint: isEnabled ? tint : SnipSnapColors.idleActionGlassTint
            )
            .background(ClipboardControlBacking(), in: Capsule())
            .contentShape(Capsule())
    }
}

struct ClipboardPasteLabel: View {
    let title: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(verbatim: title).fixedSize()
            Text("Paste")
        }
    }
}

/// Clipboard as a list you can't type into or check off: rows select, open, copy,
/// paste and take a context menu exactly as list rows do.
struct ClipboardListView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: AppModel
    let coordinator: AppCoordinator
    let dragSessionController: PanelDragSessionController
    @ObservedObject var commandNumberPicker: CommandNumberPicker
    @FocusState.Binding var focusedTarget: PanelFocusTarget?
    let isInteractive: Bool
    @Binding var selection: SnipSelection.Update
    let onPreviewClipboardEntry: (UUID) -> Void
    let onPreviewAttachments: ([URL], URL) -> Void
    @ObservedObject private var history: ClipboardHistory
    private var query: String { model.clipboardFilter.trimmingCharacters(in: .whitespacesAndNewlines) }
    @State private var commandNumberOwner = CommandNumberOwner()
    @State private var hasScrolledFromTop = false
    @State private var contextMenuSelection: Set<UUID>?
    @State private var keyboardMoves = 0
    /// A new filter or opening Clipboard started a search that is still pending.
    @State private var selectsWhenSearchFinishes = false
    /// Puts back the filter's caret or selection when an edit ends.
    @State private var restoreFilterSelection: (() -> Bool)?
    @StateObject private var cardInteractionController = PanelCardInteractionController()

    init(
        model: AppModel,
        coordinator: AppCoordinator,
        dragSessionController: PanelDragSessionController,
        commandNumberPicker: CommandNumberPicker,
        focusedTarget: FocusState<PanelFocusTarget?>.Binding,
        isInteractive: Bool,
        selection: Binding<SnipSelection.Update>,
        onPreviewClipboardEntry: @escaping (UUID) -> Void,
        onPreviewAttachments: @escaping ([URL], URL) -> Void
    ) {
        self.model = model
        self.coordinator = coordinator
        self.dragSessionController = dragSessionController
        self.commandNumberPicker = commandNumberPicker
        _focusedTarget = focusedTarget
        self.isInteractive = isInteractive
        _selection = selection
        self.onPreviewClipboardEntry = onPreviewClipboardEntry
        self.onPreviewAttachments = onPreviewAttachments
        history = model.clipboardHistory
    }

    private var useSource: PanelUseSource {
        PanelUseSource(
            use: coordinator.panelUse,
            destination: coordinator.clipboardDestination,
            canPaste: coordinator.accessibilityPermissions.isGranted
        )
    }

    var body: some View {
        let filter = query
        let results = history.search(filter, options: model.clipboardViewOptions)
        let entries = results.entries
        ScrollViewReader { proxy in
            entryList(results)
                .onChange(of: results.isPending ? nil : entries.map(\.id)) { _, rows in
                    guard isInteractive, let rows else { return }
                    updateNumberedRows(rows)
                    // Sync, trimming or Clear can remove the entry being edited.
                    if let editing = model.editingClipboardEntryID, !rows.contains(editing) { endEdit() }
                    // A pending search clears the selection; select from its results when they arrive.
                    // Other history changes only drop rows, as in a list.
                    if selectsWhenSearchFinishes {
                        selectsWhenSearchFinishes = false
                        selectNewest(in: entries, searching: !query.isEmpty)
                        scrollToSelection(proxy)
                    } else {
                        selection = selection.keeping(rows)
                    }
                }
                .onChange(of: query) { _, _ in
                    selectsWhenSearchFinishes = results.isPending
                    selectNewest(in: entries, searching: !query.isEmpty)
                    scrollToSelection(proxy)
                }
                // Like lists, only keyboard moves scroll; a click leaves the list where it is.
                .onChange(of: keyboardMoves) { _, _ in scrollToSelection(proxy) }
                .onChange(of: isInteractive, initial: true) { _, active in
                    guard active else { return }
                    updateNumberedRows(entries.map(\.id))
                    selectsWhenSearchFinishes = results.isPending
                    selectNewest(in: entries, searching: !query.isEmpty)
                }
                .onReceive(coordinator.panelFocusRequests) { request in
                    guard case .clipboard = request, isInteractive else { return }
                    selectsWhenSearchFinishes = results.isPending
                    selectNewest(in: entries, searching: false)
                    scrollToSelection(proxy)
                }
        }
        .background {
            if isInteractive {
                PanelListKeyTarget(slot: \.clipboardKeyTarget) { event in
                    // The field editor can change before the next SwiftUI update.
                    guard filter == query else { return false }
                    return handleKey(event, results: results)
                }
            }
        }
        .background {
            PanelCardInteractionHost(controller: cardInteractionController) {
                guard isInteractive else { return }
                selection = .empty
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            if coordinator.clipboardDestination.application?.isTerminated == true {
                coordinator.clipboardDestination.application = nil
            }
        }
        .onChange(of: isInteractive) { _, active in
            if !active { model.editingClipboardEntryID = nil }
        }
        .onDisappear {
            commandNumberPicker.releaseOwner(commandNumberOwner)
            model.editingClipboardEntryID = nil
        }
    }

    private func entryList(_ results: ClipboardSearchResults) -> some View {
        let entries = results.entries
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    LazyVStack(alignment: .leading, spacing: PanelListMetrics.rowSpacing) {
                        ForEach(entries) { entry in
                            entryRow(entry, results: results)
                                .id(entry.id)
                        }
                    }
                    .padding(.horizontal, PanelListMetrics.horizontalContentInset)
                    .padding(.top, PanelListMetrics.verticalContentInset)
                    .padding(.bottom, PanelOverlayLayout.listBottomPadding(composerHeight: 0))
                } header: {
                    PanelListHeader(
                        "Clipboard", style: .page(.primary), hasScrolledFromTop: hasScrolledFromTop,
                        dragSessionController: dragSessionController
                    ) {
                        if model.clipboardViewOptions.contentType != .all {
                            ClearClipboardTypeButton(selection: $model.clipboardViewOptions.contentType)
                        }
                        if history.isSyncing { ProgressView().controlSize(.small) }
                        if history.syncError != nil {
                            Button("Retry clipboard sync", systemImage: "arrow.clockwise") {
                                Task { await history.syncNow() }
                            }
                            .labelStyle(.iconOnly)
                        }
                        if history.skipsNextCopy {
                            Button("Cancel Skip") { history.setSkipsNextCopy(false) }
                                .help("The next copy will be skipped. Click to cancel.")
                        } else if history.isPaused {
                            Button("Resume", systemImage: "play.fill") { history.setPaused(false) }
                        }
                    }
                }
            }
        }
        .scrollEdgeEffectStyle(.hard, for: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y > PanelGeometryChange.minimumMeaningfulChange
        } action: { _, hasScrolled in
            hasScrolledFromTop = hasScrolled
        }
        .panelBlankDragOverlay()
        .frame(maxHeight: .infinity)
        .background {
            SnipListWindowFrameReader { frame, _ in
                commandNumberPicker.setViewport(frame, owner: commandNumberOwner)
            }
        }
        .overlay {
            if results.isPending { ProgressView() }
            else if entries.isEmpty { emptyState.allowsHitTesting(false) }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !query.isEmpty {
            ContentUnavailableView.search(text: query)
        } else if model.clipboardViewOptions.contentType != .all {
            ContentUnavailableView("No matching entries", systemImage: "line.3.horizontal.decrease",
                                   description: Text("Try another content type in View options."))
        } else if model.clipboardViewOptions.onlyPinned {
            ContentUnavailableView("No pinned entries", systemImage: "pin",
                                   description: Text("Pin a clipboard entry to keep it here."))
        } else {
            ContentUnavailableView(
                history.isPaused ? "Clipboard paused" : "Nothing copied yet",
                systemImage: "clipboard",
                description: Text(history.isPaused ? "Resume to keep new copies here." : "Copy text, images or files to see them here.")
            )
        }
    }

    private func entryRow(_ entry: ClipboardEntry, results: ClipboardSearchResults) -> some View {
        let key = CommandNumberTarget.clipboardEntry(entry.id)
        let entries = results.entries
        let isEditing = model.editingClipboardEntryID == entry.id
        return ClipboardEntryRow(
            entry: history.resolvedEntry(entry),
            dragSessionController: dragSessionController,
            commandNumber: commandNumberPicker.displayedNumber(for: key),
            onPickCommandNumber: { commandNumberPicker.pick(key) },
            copiedPulse: model.clipboardCopyPulse,
            onPreviewAttachments: onPreviewAttachments,
            match: results.matches[entry.id],
            isSelected: (contextMenuSelection ?? selection.selection).contains(entry.id),
            filePreviewRevision: history.filePreviewRevision,
            syncStatus: history.status(for: entry),
            retrySync: { Task { await history.syncNow() } },
            useSource: useSource,
            interaction: cardInteractionController,
            contextMenu: isEditing ? nil : PanelCardContextMenu(
                makeMenu: { makeMenu(for: contextSelection(for: entry.id, in: entries)) },
                onOpen: { contextMenuSelection = Set(contextSelection(for: entry.id, in: entries).map(\.id)) },
                onClose: { contextMenuSelection = nil }
            ),
            onSelect: { select(entry.id, in: entries) },
            onOpen: { open(entry) },
            onUse: { action in
                selection = SnipSelection.Update(only: entry.id)
                deliver(action, [entry])
            },
            dragEntries: { selection.selection.contains(entry.id) ? selectedEntries(in: entries) : [entry] },
            onDraggedOut: { _ = model.placeOnClipboard(.clipboardEntry(entry), feedback: .silent) },
            perform: { command in perform(command, on: [entry]) },
            editor: isEditing ? ClipboardInlineTextEditor(history: history, entry: entry, close: endEdit) : nil
        )
        .background {
            SnipListWindowFrameReader { frame, _ in
                commandNumberPicker.setRowFrame(key, frame: frame, owner: commandNumberOwner)
            }
        }
        .onDisappear { commandNumberPicker.setRowFrame(key, frame: nil, owner: commandNumberOwner) }
    }

    // MARK: Selection

    /// Like a list, clicking another row while editing selects it and leaves the edit open.
    private func select(_ id: UUID, in entries: [ClipboardEntry]) -> Bool {
        if model.editingClipboardEntryID == id { return false }
        let flags = cardInteractionController.clickModifiers(for: id)
        if flags.contains(.command) { commandNumberPicker.noteNonDigitCommandKey() }
        let modifiers = SnipSelection.Modifiers(flags)
        selection = SnipSelection.click(id, orderedIDs: entries.map(\.id), current: selection, modifiers: modifiers)
        // The filter is disabled during an edit, so the keyboard stays with the editor.
        if model.editingClipboardEntryID == nil { focusedTarget = .clipboard }
        return modifiers.isEmpty
    }

    /// Opening Clipboard focuses the newest entry that isn't pinned.
    private func selectNewest(in entries: [ClipboardEntry], searching: Bool) {
        let recent = searching ? nil : entries.first { !$0.isPinned }
        selection = (recent ?? entries.first).map { SnipSelection.Update(only: $0.id) } ?? .empty
    }

    /// Selected entries in click order, or list order for a range.
    private func selectedEntries(in entries: [ClipboardEntry]) -> [ClipboardEntry] {
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        return selection.order.compactMap { byID[$0] }
    }

    private func contextSelection(for id: UUID, in entries: [ClipboardEntry]) -> [ClipboardEntry] {
        if selection.selection.contains(id) { return selectedEntries(in: entries) }
        return entries.filter { $0.id == id }
    }

    // MARK: Commands

    private func makeMenu(for chosen: [ClipboardEntry]) -> NSMenu {
        ClipboardEntryMenu(
            chosen: chosen, lists: model.lists, coordinator: coordinator, showsShortcuts: true, colorScheme: colorScheme
        )
            .makeMenu { command in perform(command, on: chosen) }
    }

    private func perform(_ command: PanelRowCommand, on chosen: [ClipboardEntry]) {
        guard isInteractive, !chosen.isEmpty, !coordinator.panelDialogs.isPresented else { return }
        switch command {
        case .copy: deliver(.copy, chosen)
        case .paste: deliver(.paste, chosen)
        case .plainText(let pastes): deliver(pastes ? .pastePlainText : .copyPlainText, chosen)
        case .togglePin: togglePins(chosen)
        case .edit: if let entry = chosen.first { edit(entry) }
        case .merge: merge(chosen)
        case .preview: if let entry = chosen.first { preview(entry) }
        case .inOrder: startSequence(chosen)
        case .addTo(let listID, _): addToList(chosen, listID: listID)
        case .delete: model.deleteClipboardEntries(chosen.map(\.id))
        case .setDone, .moveToList, .addToList: break
        }
    }

    private func deliver(_ action: ClipboardAction, _ chosen: [ClipboardEntry]) {
        guard isInteractive, !coordinator.panelDialogs.isPresented else { return }
        ClipboardEntryMenu.deliver(action, chosen, coordinator: coordinator)
        if !action.pastes { focusedTarget = .clipboard }
    }

    private func addToList(_ chosen: [ClipboardEntry], listID: UUID) {
        Task { await model.saveClipboardEntries(chosen, to: listID) }
    }

    private func startSequence(_ chosen: [ClipboardEntry]) {
        if coordinator.startClipboardSequence(chosen, destination: coordinator.pasteDestination) {
            selection = .empty
        }
    }

    private func merge(_ chosen: [ClipboardEntry]) {
        guard let merged = model.mergeClipboardEntries(chosen) else { return }
        selection = SnipSelection.Update(only: merged.id)
        focusedTarget = .clipboard
    }

    /// Double-click edits text and previews images and files.
    private func open(_ entry: ClipboardEntry) {
        if entry.canEditClipboardText { edit(entry) } else { preview(entry) }
    }

    /// Like a list, an open edit isn't replaced by editing another row.
    private func edit(_ entry: ClipboardEntry) {
        guard isInteractive, entry.canEditClipboardText, model.editingClipboardEntryID == nil else { return }
        selection = SnipSelection.Update(only: entry.id)
        restoreFilterSelection = coordinator.captureFilterSelection()
        model.editingClipboardEntryID = entry.id
    }

    /// Ending an edit puts the caret back in the filter where it was. Focusing
    /// the field alone would select its text, and Command-C would copy that.
    private func endEdit() {
        let restore = restoreFilterSelection
        restoreFilterSelection = nil
        model.editingClipboardEntryID = nil
        focusedTarget = nil
        Task { @MainActor in
            // Wait for SwiftUI to enable the filter again.
            await Task.yield()
            guard coordinator.acceptsClipboardActions, restore?() != true else { return }
            focusedTarget = .clipboard
        }
    }

    private func preview(_ entry: ClipboardEntry) {
        guard isInteractive else { return }
        onPreviewClipboardEntry(entry.id)
    }

    private func togglePins(_ chosen: [ClipboardEntry]) {
        // The menu's Pin or Unpin title covers every chosen entry; as in a list, the entry being edited keeps its pin.
        let pinning = !chosen.allSatisfy(\.isPinned)
        let changing = chosen.filter { $0.isPinned != pinning && $0.id != model.editingClipboardEntryID }
        guard !changing.isEmpty else { return }
        guard !pinning, changing.contains(where: { history.wouldRemoveOnUnpin($0.id) }) else {
            Task { for entry in changing { await history.togglePinned(id: entry.id) } }
            return
        }
        confirmUnpin(changing)
    }

    /// Unpinning an entry past the history limit removes it, so that still asks first.
    private func confirmUnpin(_ entries: [ClipboardEntry]) {
        guard let first = entries.first else { return }
        let dialog = PanelDialogID.deleteClipboardEntry(first.id)
        let scope = history.syncIsActive && entries.contains(where: \.isSyncEligible)
            ? String(localized: "This removes the entry from all synced devices.")
            : String(localized: "This removes the entry from this Mac.")
        coordinator.presentPanelDialog(
            id: dialog, title: String(localized: "Unpin and remove this entry?"), onDismiss: {}
        ) {
            PanelConfirmationDialog(
                title: String(localized: "Unpin and remove this entry?"),
                message: String(localized: "The entry falls outside your history limit. \(scope)"),
                confirmTitle: String(localized: "Unpin"),
                isDestructive: true,
                onConfirm: {
                    let current = entries.filter { history.entry(id: $0.id)?.pinnedAt == $0.pinnedAt }
                    Task { for entry in current { await history.togglePinned(id: entry.id) } }
                    coordinator.dismissPanelDialog(id: dialog)
                },
                onCancel: { coordinator.dismissPanelDialog(id: dialog) }
            )
        }
    }

    // MARK: Keys

    private func handleKey(_ event: NSEvent, results: ClipboardSearchResults) -> Bool {
        guard isInteractive, coordinator.libraries.model === model, model.isShowingClipboard,
              !model.isSearchExpanded, !coordinator.panelDialogs.isPresented, model.editingClipboardEntryID == nil,
              let key = PanelRowKey(
                code: event.keyCode, modifiers: event.modifierFlags,
                characters: event.charactersIgnoringModifiers,
                use: coordinator.panelUse.setting,
                mergeChord: coordinator.shortcutSettings.chord(for: .merge)
              ) else { return false }
        // AppKit may restore the filter editor before SwiftUI updates FocusState.
        let editor = event.window?.firstResponder as? NSTextView
        let field = editor?.delegate as? NSTextField
        let editingFilter = editor?.isFieldEditor == true && field?.placeholderString == PanelHeaderView.clipboardFilterPrompt
        guard focusedTarget == .clipboard || editingFilter else { return false }
        if editingFilter {
            switch key {
            // The filter keeps Copy for its own selected text and Select All while it has text.
            case .copy where (editor?.selectedRange().length ?? 0) > 0: return false
            case .selectAll where !model.clipboardFilter.isEmpty: return false
            default: break
            }
        }
        let entries = results.entries
        if results.isPending { return key == .cancel ? handleCancel(event) : true }
        let chosen = selectedEntries(in: entries)
        switch key {
        case .move(let delta), .extend(let delta):
            let previous = selection
            selection = SnipSelection.move(
                by: delta, orderedIDs: entries.map(\.id), current: selection, extending: key == .extend(delta)
            )
            if selection != previous {
                keyboardMoves += 1
                announceSelection(in: entries)
            }
            return true
        case .selectAll:
            selection = SnipSelection.all(entries.map(\.id))
            return true
        case .cancel:
            return handleCancel(event)
        default:
            break
        }
        guard !event.isARepeat, !chosen.isEmpty else { return true }
        switch key {
        case .use(let action): deliver(action, chosen)
        case .copy: deliver(.copy, chosen)
        case .inOrder: if chosen.count > 1 { startSequence(chosen) }
        case .togglePin: togglePins(chosen)
        case .edit: if chosen.count == 1, let entry = chosen.first, entry.canEditClipboardText { edit(entry) }
        case .preview: if let entry = chosen.last { preview(entry) }
        case .delete: model.deleteClipboardEntries(chosen.map(\.id))
        case .merge: if chosen.count > 1 { merge(chosen) }
        case .move, .extend, .selectAll, .cancel: break
        }
        return true
    }

    private func handleCancel(_ event: NSEvent) -> Bool {
        guard !event.isARepeat else { return true }
        if model.clipboardFilter.isEmpty {
            coordinator.hidePanel()
        } else {
            model.clipboardFilter = ""
        }
        return true
    }

    private func announceSelection(in entries: [ClipboardEntry]) {
        guard NSWorkspace.shared.isVoiceOverEnabled,
              let index = entries.firstIndex(where: { $0.id == selection.focus }) else { return }
        let title = String(entries[index].clipboardTitle.prefix(80))
        var message = String(localized: "\(index + 1) of \(entries.count), \(title)")
        if selection.order.count > 1 {
            message += ". " + String(localized: "\(selection.order.count) selected")
        }
        AccessibilityNotification.Announcement(message).post()
    }

    private func updateNumberedRows(_ ids: [UUID]) {
        commandNumberPicker.setOrderedTargets(ids.map(CommandNumberTarget.clipboardEntry), owner: commandNumberOwner)
    }

    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        if isInteractive, let id = selection.focus { proxy.scrollTo(id, anchor: .center) }
    }
}

/// The context menu and delivery for Clipboard rows, in Clipboard and in Search.
@MainActor
struct ClipboardEntryMenu {
    let chosen: [ClipboardEntry]
    let lists: [SnipList]
    let coordinator: AppCoordinator
    let showsShortcuts: Bool
    let colorScheme: ColorScheme
    var canEdit = true

    var model: PanelRowMenu {
        let allText = chosen.allSatisfy(\.containsOnlyText)
        var menu = PanelRowMenu(
            kind: .clipboard,
            count: chosen.count,
            pasteTitle: ClipboardPasteTargetReader<EmptyView>.pasteTitle(for: coordinator.pasteDestination),
            use: coordinator.panelUse.setting,
            showsShortcuts: showsShortcuts
        )
        menu.canDeliver = chosen.count == 1 || allText
        menu.offersPlainText = chosen.count == 1 && chosen[0].showsPlainTextAction
        menu.allPinned = chosen.allSatisfy(\.isPinned)
        menu.canEdit = canEdit && chosen.first?.canEditClipboardText == true
        menu.canMerge = allText
        menu.canPreview = true
        menu.canDeliverInOrder = true
        menu.lists = lists
        menu.mergeChord = coordinator.shortcutSettings.chord(for: .merge)
        return menu
    }

    func makeMenu(perform: @escaping (PanelRowCommand) -> Void) -> NSMenu {
        model.makeMenu(perform: perform) { command, submenu in
            guard command == .addToList else { return }
            for list in lists {
                submenu.addPanelAction(list.displayName, image: list.menuMarkImage(colorScheme: colorScheme)) {
                    perform(.addTo(listID: list.id, name: list.displayName))
                }
            }
        }
    }

    /// One entry goes as it is. Several text entries go as one, joined by new lines.
    static func deliver(_ action: ClipboardAction, _ chosen: [ClipboardEntry], coordinator: AppCoordinator) {
        let destination = coordinator.pasteDestination
        if chosen.count == 1, let entry = chosen.first {
            coordinator.deliver(action, entry: entry, destination: destination)
        } else if let text = ClipboardEntry.joinedText(chosen) {
            let joined = ClipboardEntry(items: [ClipboardEntry.textPayload(text)])
            let plain = action.usesPlainText ? (action.pastes ? ClipboardAction.paste : .copy) : action
            coordinator.deliver(plain, entry: joined, destination: destination, origin: .merge)
        }
    }
}

struct ClipboardEntryRow: View {
    let entry: ClipboardEntry
    let dragSessionController: PanelDragSessionController
    let commandNumber: Int?
    let onPickCommandNumber: () -> Void
    let copiedPulse: ClipboardCopyPulse?
    let onPreviewAttachments: ([URL], URL) -> Void
    var match: ClipboardMatch?
    var isSelected = false
    var filePreviewRevision = 0
    var syncStatus: String? = nil
    var retrySync: (() -> Void)? = nil
    let useSource: PanelUseSource
    let interaction: PanelCardInteractionController
    let contextMenu: PanelCardContextMenu?
    /// Selects the row and returns whether the click was a plain one, which may expand text.
    let onSelect: () -> Bool
    let onOpen: () -> Void
    /// The leading control's Copy or Paste.
    let onUse: (ClipboardAction) -> Void
    /// The entries a drag from this row carries: the selection when the row is in it.
    var dragEntries: (() -> [ClipboardEntry])? = nil
    /// Another app took a copy of this entry alone.
    let onDraggedOut: () -> Void
    let perform: (PanelRowCommand) -> Void
    /// The row's inline editor, while the entry's text is being edited.
    var editor: ClipboardInlineTextEditor? = nil
    @Environment(\.displayScale) private var displayScale
    @State private var previewImages: [NSImage] = []
    @State private var isShowingCopyConfirmation = false
    @State private var copyConfirmationTask: Task<Void, Never>?

    private var dragAdapter: PanelDragSessionAdapter {
        .exporting(
            makeExport: {
                ClipboardEntryDragExportPackage(entries: dragEntries?() ?? [entry])
            },
            previewImage: { _, context in
                renderDragPreview(
                    scale: context.scale,
                    colorScheme: context.colorScheme,
                    size: context.sourceFrame.size
                )
            },
            callbacks: PanelDragSessionCallbacks(
                onBegan: { _ in },
                onMoved: { _, _ in },
                onEnded: { _, outcome, _ in
                    if outcome == .copy, (dragEntries?() ?? [entry]).count == 1 { onDraggedOut() }
                }
            )
        )
    }

    var body: some View {
        PanelContentCard(
            state: .init(isSelected: isSelected && editor == nil),
            surface: editor == nil ? .row : .card,
            alignment: .top
        ) {
            PanelUseReader(useSource) { label in
                PanelCopySlot(
                    isCopied: isShowingCopyConfirmation,
                    label: label,
                    commandNumber: commandNumber,
                    copy: { onUse(label.action) },
                    onPickCommandNumber: onPickCommandNumber
                )
            }
            .disabled(editor != nil)
        } main: {
            if let editor {
                editor
            } else {
                rowContent
            }
        }
        .onTapGesture(count: 2) { if editor == nil { onOpen() } }
        .onTapGesture(count: 1) { if editor == nil { _ = onSelect() } }
        .overlay {
            PanelCardInteractionRegion(controller: interaction, id: entry.id, contextMenu: contextMenu)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            PanelDragSourceRegion(
                controller: dragSessionController,
                regionID: .clipboardEntry(entry.id),
                adapter: dragAdapter
            )
        }
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityAction(named: "Select") { _ = onSelect() }
        .accessibilityActions {
            Button(PanelRowCommand.copy.title) { onUse(.copy) }
            Button(PanelRowCommand.preview.title) { perform(.preview) }
            Button(PanelRowCommand.togglePin(isPinned: entry.isPinned).title) {
                perform(.togglePin(isPinned: entry.isPinned))
            }
            Button(PanelRowCommand.delete.title) { perform(.delete) }
        }
        .task(id: entry.id) {
            previewImages = await loadPreviewImages()
        }
        .onChange(of: copiedPulse) { _, pulse in
            guard pulse?.entryID == entry.id else { return }
            showCopyConfirmation()
        }
        .onDisappear {
            copyConfirmationTask?.cancel()
            copyConfirmationTask = nil
        }
    }

    private var rowContent: some View {
        ItemRowContent {
            ItemRowText(
                content: match?.content ?? .literal(entry.clipboardTitle),
                accessibilityIdentifier: "clipboard-text-\(entry.id)",
                onActivate: { _ in onSelect() },
                onDoubleClick: onOpen
            )
            if let excerpt = match?.excerpt {
                Text(excerpt)
                    .appFont(.caption)
                    .lineLimit(2)
                    .foregroundStyle(.secondary)
            }
        } previews: {
            if !liveAttachmentPreviewItems.isEmpty {
                AttachmentPreviewStrip(
                    items: liveAttachmentPreviewItems,
                    onPreviewImage: { perform(.preview) },
                    onPreview: { item in
                        guard let url = item.url else { return }
                        onPreviewAttachments(entry.fileURLs, url)
                    }
                )
                // Keep the row and its expanded text alive while retrying previews.
                .id(filePreviewRevision)
            }
        } metadata: {
            Group {
                ClipboardEntryMetadata(entry: entry)
                if let syncStatus, entry.isSyncEligible {
                    Text(syncStatus).appFont(.caption).foregroundStyle(.secondary)
                    if syncStatus == String(localized: "Upload failed"), let retrySync {
                        Button("Retry", action: retrySync).appFont(.caption)
                    }
                }
            }
        }
    }

    private func showCopyConfirmation() {
        copyConfirmationTask?.cancel()
        isShowingCopyConfirmation = true
        copyConfirmationTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            isShowingCopyConfirmation = false
        }
    }

    private func renderDragPreview(
        scale: CGFloat,
        colorScheme: ColorScheme,
        size: NSSize
    ) -> NSImage {
        let attachmentPreviewItems = dragAttachmentPreviewItems(scale: scale)
        let renderer = ImageRenderer(
            content: PanelContentCard(alignment: .top) {
                ItemRowContent {
                    ItemRowText(
                        content: .literal(entry.clipboardTitle),
                        allowsExpansion: false
                    )
                } previews: {
                    if !attachmentPreviewItems.isEmpty {
                        AttachmentPreviewStrip(items: attachmentPreviewItems)
                    }
                } metadata: {
                    ClipboardEntryMetadata(entry: entry)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .leading)
            .environment(\.colorScheme, colorScheme)
        )
        renderer.scale = scale
        return renderer.nsImage ?? NSWorkspace.shared.icon(for: .data)
    }

    private func loadPreviewImages() async -> [NSImage] {
        var images: [NSImage] = []
        for (index, representation) in entry.standaloneImageRepresentations.enumerated() {
            guard images.count < ClipboardEntryCardMetrics.previewLimit,
                  !Task.isCancelled else { return images }
            if let image = await PreviewImageCache.shared.clipboardImage(
                id: entry.id,
                variant: index,
                data: representation.data,
                size: ClipboardEntryCardMetrics.previewSize,
                scale: displayScale
            ) {
                images.append(image)
            }
        }
        return images
    }

    private var liveAttachmentPreviewItems: [AttachmentPreviewItem] {
        let images = previewImages.enumerated().map { index, image in
            AttachmentPreviewItem(
                id: "\(entry.id.uuidString)-image-\(index)",
                image: image
            )
        }
        return images + zip(entry.fileURLs, entry.fileNames).map { url, name in
            AttachmentPreviewItem(url: url, fileName: name)
        }
    }

    private func dragAttachmentPreviewItems(scale: CGFloat) -> [AttachmentPreviewItem] {
        var items = previewImages.prefix(ClipboardEntryCardMetrics.previewLimit).enumerated().map {
            index, image in
            AttachmentPreviewItem(
                id: "\(entry.id.uuidString)-image-\(index)",
                image: image
            )
        }
        guard items.count < ClipboardEntryCardMetrics.previewLimit else { return items }
        for (url, name) in zip(entry.fileURLs, entry.fileNames) {
            guard items.count < ClipboardEntryCardMetrics.previewLimit else { break }
            let thumbnail = PreviewImageCache.shared.cachedFileThumbnail(url: url, scale: scale)
            items.append(AttachmentPreviewItem(
                url: url,
                fileName: name,
                previewImage: thumbnail ?? NSWorkspace.shared.icon(forFile: url.path),
                fillsTile: thumbnail != nil
            ))
        }
        return items
    }
}

private enum ClipboardEntryCardMetrics {
    static let previewSize = CGSize(
        width: AttachmentPreviewMetrics.side,
        height: AttachmentPreviewMetrics.side
    )
    static let previewLimit = 3
}

private struct ClipboardEntryMetadata: View {
    let entry: ClipboardEntry

    var body: some View {
        SnipRowMetadata(
            date: entry.capturedAt,
            isPinned: entry.isPinned,
            sourceApplication: entry.sourceApplication
        )
        if !entry.fileURLs.isEmpty && !entry.isSyncEligible {
            Text("Only on this Mac").appFont(.caption).foregroundStyle(.secondary)
                .help("Pin to sync this file when clipboard sync is enabled.")
        }
    }
}
