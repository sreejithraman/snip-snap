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

struct ClipboardListView: View {
    @ObservedObject var model: AppModel
    let coordinator: AppCoordinator
    let dragSessionController: PanelDragSessionController
    @ObservedObject var commandNumberPicker: CommandNumberPicker
    @FocusState.Binding var focusedTarget: PanelFocusTarget?
    let isInteractive: Bool
    @Binding var selection: ClipboardSelection
    let onPreviewClipboardEntry: (UUID) -> Void
    let onPreviewAttachments: ([URL], URL) -> Void
    @ObservedObject private var history: ClipboardHistory
    @ObservedObject private var destination: ClipboardDestination
    @ObservedObject private var permissions: AccessibilityPermissionController
    private var query: String { model.clipboardFilter.trimmingCharacters(in: .whitespacesAndNewlines) }
    @State private var commandNumberOwner = CommandNumberOwner()
    @State private var hasScrolledFromTop = false

    init(
        model: AppModel,
        coordinator: AppCoordinator,
        dragSessionController: PanelDragSessionController,
        commandNumberPicker: CommandNumberPicker,
        focusedTarget: FocusState<PanelFocusTarget?>.Binding,
        isInteractive: Bool,
        selection: Binding<ClipboardSelection>,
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
        destination = coordinator.clipboardDestination
        permissions = coordinator.accessibilityPermissions
    }

    private var target: NSRunningApplication? {
        guard permissions.isGranted, let app = destination.application, !app.isTerminated else { return nil }
        return app
    }

    var body: some View {
        let filter = query
        let results = history.search(filter, options: model.clipboardViewOptions)
        let entries = results.entries
        let app = target
        ZStack(alignment: .bottom) {
            ScrollViewReader { proxy in
                entryList(results, app: app)
                    .onChange(of: results.isPending ? nil : entries.map(ClipboardEntryReference.init)) { _, rows in
                        guard isInteractive else { return }
                        updateNumberedRows(rows?.map(\.id) ?? [])
                        if !entries.isEmpty, selection.containsEditedEntry(in: history.entries) {
                            selection.beginSelecting()
                            model.showSnackbarUnlessActionable(AppToast(
                                systemImage: "exclamationmark.triangle",
                                message: String(localized: "A selected entry changed. Select the entries again.")
                            ))
                        }
                        selection.reconcile(results.isPending ? nil : entries, searching: !query.isEmpty)
                    }
                    .onChange(of: query) { _, _ in
                        selection.reconcile(entries, searching: !query.isEmpty, reset: true)
                        scrollToSelection(proxy)
                    }
                    .onChange(of: selection.id) { _, _ in scrollToSelection(proxy) }
                    .onChange(of: isInteractive, initial: true) { _, active in
                        guard active else { return }
                        updateNumberedRows(entries.map(\.id))
                        selection.reconcile(entries, searching: !query.isEmpty, reset: true)
                    }
                    .onReceive(coordinator.panelFocusRequests) { request in
                        guard case .clipboard = request, isInteractive else { return }
                        selection.reconcile(entries, searching: false, reset: true)
                        scrollToSelection(proxy)
                    }
            }
            Group {
                if selection.isSelecting {
                    multipleActions(entries, app: app)
                } else if let entry = entries.first(where: { $0.id == selection.id }) {
                    actionBar(entry, app: app)
                }
            }
            .lineLimit(1)
            .padding(PanelControlMetrics.inlineEntryInset)
            .background {
                ZStack {
                    PanelDragRegion()
                    PanelDragBlockingRegion(controller: dragSessionController)
                }
            }
            .zIndex(1)
        }
        .background {
            if isInteractive {
                PanelListKeyTarget(slot: \.clipboardKeyTarget) { event in
                    // The field editor can change before the next SwiftUI update.
                    guard filter == query else { return false }
                    return handleKey(event, results: results, app: app)
                }
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            if destination.application?.isTerminated == true { destination.application = nil }
        }
        .onDisappear { commandNumberPicker.releaseOwner(commandNumberOwner) }
    }

    private func entryList(_ results: ClipboardSearchResults, app: NSRunningApplication?) -> some View {
        let entries = results.entries
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    LazyVStack(alignment: .leading, spacing: PanelListMetrics.rowSpacing) {
                        ForEach(entries) { entry in
                            entryRow(entry, app: app, results: results)
                                .id(entry.id)
                        }
                    }
                    .padding(.horizontal, PanelListMetrics.horizontalContentInset)
                    .padding(.top, PanelListMetrics.verticalContentInset)
                    .padding(.bottom, PanelOverlayLayout.listBottomPadding(
                        composerHeight: PanelControlMetrics.inlineEntryBaseHeight
                    ))
                } header: {
                    PanelListHeader("Clipboard", hasScrolledFromTop: hasScrolledFromTop) {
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
                    .background { PanelDragBlockingRegion(controller: dragSessionController) }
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
            // Rows can scroll beneath the glass, but covered entries aren't numbered.
            .padding(.bottom, PanelControlMetrics.inlineEntryBaseHeight)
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

    private func entryRow(_ entry: ClipboardEntry, app: NSRunningApplication?, results: ClipboardSearchResults) -> some View {
        let key = CommandNumberTarget.clipboardEntry(entry.id)
        let position = selection.position(of: entry)
        return ClipboardEntryRow(
            entry: history.resolvedEntry(entry),
            dragSessionController: dragSessionController,
            commandNumber: commandNumberPicker.displayedNumber(for: key),
            onPickCommandNumber: { commandNumberPicker.pick(key) },
            copiedPulse: model.clipboardCopyPulse,
            onPreviewAttachments: onPreviewAttachments,
            pinName: history.pinSettings.names[entry.id],
            match: results.matches[entry.id],
            edit: entry.canEditClipboardText ? { edit(entry) } : nil,
            namePin: entry.isPinned ? { namePin(entry) } : nil,
            history: history,
            preview: { preview(entry) },
            isSelected: selection.isSelecting ? position != nil : selection.id == entry.id,
            isFocusedRow: selection.id == entry.id,
            isSelecting: selection.isSelecting,
            selectionNumber: position,
            onSelect: { flags in
                if flags.contains(.command) { commandNumberPicker.noteNonDigitCommandKey() }
                if flags.contains(.shift) {
                    selection.extend(to: entry.id, in: results.entries)
                } else {
                    selection.select(entry, toggle: flags.contains(.command))
                }
                focusedTarget = .clipboard
            },
            paste: app == nil ? nil : { perform(.paste, entry.id, app) },
            plainTextAction: entry.supportsPlainText ? {
                perform(.plainText(canPaste: app != nil), entry.id, app)
            } : nil,
            filePreviewRevision: history.filePreviewRevision,
            syncStatus: history.status(for: entry),
            retrySync: { Task { await history.syncNow() } }
        ) {
            model.placeOnClipboard(.clipboardEntry(entry), feedback: $0)
        } save: {
            Task { _ = await model.saveClipboardEntry(entry) }
        } pin: {
            togglePin(entry)
        } delete: {
            confirmRemoval(of: entry)
        }
        .background {
            SnipListWindowFrameReader { frame, _ in
                commandNumberPicker.setRowFrame(key, frame: frame, owner: commandNumberOwner)
            }
        }
        .onDisappear { commandNumberPicker.setRowFrame(key, frame: nil, owner: commandNumberOwner) }
    }

    private func multipleActions(_ entries: [ClipboardEntry], app: NSRunningApplication?) -> some View {
        let chosen = selection.selectedEntries(in: entries)
        let textOnly = chosen.allSatisfy(\.containsOnlyText)
        return HStack(spacing: SnipSnapSpacing.relatedContent) {
            Button { selection.endSelecting() } label: {
                Label("\(selection.choices.count) selected", systemImage: "xmark")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(ClipboardControlStyle())
            .accessibilityLabel("Done Selecting")
            .accessibilityValue(Text("\(selection.choices.count) selected"))
            .help("Stop selecting (Esc)")
            Spacer(minLength: 0)
            Button("Merge…") { merge(chosen, app: app) }
                .buttonStyle(ClipboardControlStyle())
                .help(textOnly ? "Merge text (⇧⌘M)" : "Choose text without files, images or embedded attachments.")
                .disabled(!textOnly || chosen.count < 2)
            Button {
                startSequence(chosen, app: app)
            } label: {
                Text(app == nil ? "Copy in Order" : "Paste in Order")
            }
            .buttonStyle(ClipboardControlStyle(primary: true))
            .help("Use the selected order, one entry at a time (⇧⌘↩).")
            .disabled(chosen.count < 2)
        }
    }

    private func startSequence(_ entries: [ClipboardEntry], app: NSRunningApplication?) {
        if coordinator.startClipboardSequence(entries, destination: app) { selection.endSelecting() }
    }

    private func merge(_ entries: [ClipboardEntry], app: NSRunningApplication?) {
        guard entries.count > 1, entries.allSatisfy(\.containsOnlyText) else { return }
        coordinator.presentPanelDialog(
            id: .mergeClipboardText, title: String(localized: "Merge Text"), onDismiss: {}
        ) {
            ClipboardMergeDialog(
                history: history, entries: entries,
                pasteTitle: app?.localizedName.map { String(localized: "Paste in \($0)") },
                close: { coordinator.dismissPanelDialog(id: .mergeClipboardText) }
            ) { entry, action in
                coordinator.dismissPanelDialog(id: .mergeClipboardText, restoringParent: !action.pastes)
                if action.pastes {
                    if coordinator.performClipboardAction(action, entry: entry, destination: app, origin: .merge) {
                        selection.endSelecting()
                    }
                } else if model.writeClipboardEntry(entry, feedback: .silent, asPlainText: false, origin: .merge) != nil {
                    selection.endSelecting()
                    model.showSnackbarUnlessActionable(.copiedText())
                }
            }
        }
    }

    private func actionBar(_ entry: ClipboardEntry, app: NSRunningApplication?) -> some View {
        let primary = ClipboardAction.primary(pasteOnReturn: history.pasteOnReturn, canPaste: app != nil)
        let paste = String(localized: "Paste")
        let copy = String(localized: "Copy")
        let pasteTitle = app?.localizedName.map { String(localized: "Paste in \($0)") } ?? paste
        let title = primary == .paste ? pasteTitle : copy
        return HStack(spacing: SnipSnapSpacing.relatedContent) {
            Button { preview(entry) } label: {
                Image(systemName: "eye").panelStandaloneActionControl()
                    .background(ClipboardControlBacking(), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Preview")
            .help("Preview (⌘Y)")
            .accessibilityIdentifier("clipboard-preview")
            if entry.showsPlainTextAction {
                Button("Plain text") {
                    perform(.plainText(canPaste: app != nil), entry.id, app)
                }
                .buttonStyle(ClipboardControlStyle())
                .help(app == nil ? "Copy as Plain Text (⌥⇧↩)" : "Paste as Plain Text (⌥⇧↩)")
                .accessibilityLabel(app == nil ? "Copy as Plain Text" : "Paste as Plain Text")
            }
            Spacer(minLength: 0)
            if app != nil {
                let alternate = primary == .copy ? pasteTitle : copy
                Button(primary == .copy ? paste : copy) {
                    perform(primary == .copy ? .paste : .copy, entry.id, app)
                }
                .buttonStyle(ClipboardControlStyle())
                .accessibilityLabel(alternate)
                .help(Text(verbatim: "\(alternate) · \(String(localized: "Option-Return"))"))
            }
            Button {
                perform(primary, entry.id, app)
            } label: {
                HStack(spacing: SnipSnapSpacing.relatedContent) {
                    if primary == .paste { ClipboardPasteLabel(title: pasteTitle) }
                    else { Text(copy) }
                    Image(systemName: "return").accessibilityHidden(true)
                }
            }
            .buttonStyle(ClipboardControlStyle(primary: true))
            .accessibilityLabel(title)
            .help(title)
            .accessibilityIdentifier("clipboard-primary-action")
        }
    }

    private func edit(_ entry: ClipboardEntry) {
        let dialog = PanelDialogID.editClipboardEntry(entry.id)
        coordinator.presentPanelDialog(
            id: dialog, title: String(localized: "Edit Clipboard Text"), onDismiss: {}
        ) {
            ClipboardTextEditor(history: history, entry: entry) {
                coordinator.dismissPanelDialog(id: dialog)
            }
        }
    }

    private func namePin(_ entry: ClipboardEntry) {
        let dialog = PanelDialogID.nameClipboardPin(entry.id)
        coordinator.presentPanelDialog(
            id: dialog, title: String(localized: "Name Pin"), onDismiss: {}
        ) {
            ClipboardPinEditor(history: history, entryID: entry.id) {
                coordinator.dismissPanelDialog(id: dialog)
            }
        }
    }

    private func preview(_ entry: ClipboardEntry) {
        guard isInteractive else { return }
        onPreviewClipboardEntry(entry.id)
    }

    private func togglePin(_ entry: ClipboardEntry) {
        if history.wouldRemoveOnUnpin(entry.id) {
            confirmRemoval(of: entry, unpinning: true)
        } else {
            Task { await history.togglePinned(id: entry.id) }
        }
    }

    private func confirmRemoval(of entry: ClipboardEntry, unpinning: Bool = false) {
        let dialog = PanelDialogID.deleteClipboardEntry(entry.id)
        let title = unpinning
            ? String(localized: "Unpin and remove this entry?")
            : (entry.isPinned ? String(localized: "Delete pinned entry?") : String(localized: "Delete clipboard entry?"))
        let scope = history.syncIsActive && entry.isSyncEligible
            ? String(localized: "This removes the entry from all synced devices.")
            : String(localized: "This removes the entry from this Mac.")
        coordinator.presentPanelDialog(
            id: dialog, title: title, onDismiss: {}
        ) {
            PanelConfirmationDialog(
                title: title,
                message: unpinning ? String(localized: "The entry falls outside your history limit. \(scope)") : scope,
                confirmTitle: unpinning ? String(localized: "Unpin") : String(localized: "Delete"),
                isDestructive: true,
                onConfirm: {
                    if unpinning {
                        if history.entry(id: entry.id)?.pinnedAt == entry.pinnedAt {
                            Task { await history.togglePinned(id: entry.id) }
                        }
                    } else {
                        history.delete(id: entry.id)
                    }
                    coordinator.dismissPanelDialog(id: dialog)
                },
                onCancel: { coordinator.dismissPanelDialog(id: dialog) }
            )
        }
    }

    private func perform(_ action: ClipboardAction, _ id: UUID, _ app: NSRunningApplication?) {
        guard isInteractive, !coordinator.panelDialogs.isPresented else { return }
        if action.pastes {
            coordinator.performClipboardAction(action, entryID: id, destination: app)
        } else if let entry = history.entry(id: id) {
            _ = model.writeClipboardEntry(entry, feedback: .notify, asPlainText: action.usesPlainText)
            focusedTarget = .clipboard
        }
    }

    private func handleKey(_ event: NSEvent, results: ClipboardSearchResults, app: NSRunningApplication?) -> Bool {
        guard isInteractive, coordinator.libraries.model === model, model.isShowingClipboard,
              !model.isSearchExpanded, !coordinator.panelDialogs.isPresented,
              let command = ClipboardKey(
                code: event.keyCode, modifiers: event.modifierFlags,
                characters: event.modifierFlags.contains(.option) ? event.charactersIgnoringModifiers : event.characters,
                pasteOnReturn: history.pasteOnReturn, canPaste: app != nil
              ) else { return false }
        if focusedTarget != .clipboard {
            // AppKit may restore the filter editor before SwiftUI updates FocusState.
            let editor = event.window?.firstResponder as? NSTextView
            let field = editor?.delegate as? NSTextField
            let editingFilter = editor?.isFieldEditor == true && field?.placeholderString == PanelHeaderView.clipboardFilterPrompt
            guard editingFilter || (command == .cancel && selection.isSelecting) else { return false }
        }
        let entries = results.entries
        if results.isPending {
            switch command {
            case .cancel, .copyPin: break
            default: return true
            }
        }
        switch command {
        case .move(let delta), .extend(let delta):
            let previous = selection.id
            selection.move(delta, in: entries, extending: command == .extend(delta))
            if selection.id != previous { announceSelection(in: entries) }
        case .toggleSelection:
            if !event.isARepeat, let entry = entries.first(where: { $0.id == selection.id }) {
                selection.select(entry, toggle: true)
                announceSelection(in: entries)
            }
        case .merge, .pasteInOrder:
            guard selection.isSelecting else { return false }
            if !event.isARepeat {
                let chosen = selection.selectedEntries(in: entries)
                if command == .merge { merge(chosen, app: app) }
                else { startSequence(chosen, app: app) }
            }
        case .copyPin(let number):
            guard let id = history.pinSettings.assignments[number],
                  let entry = history.entry(id: id), entry.isPinned else { return false }
            if !event.isARepeat, model.placeClipboardEntry(entry) {
                model.showSnackbarUnlessActionable(.copied(count: 1))
            }
        case .preview, .togglePin, .delete:
            guard !event.isARepeat, let entry = entries.first(where: { $0.id == selection.id }) else { return true }
            switch command {
            case .preview: preview(entry)
            case .togglePin: togglePin(entry)
            case .delete: confirmRemoval(of: entry)
            default: break
            }
        case .perform(let action):
            if selection.isSelecting {
                if !event.isARepeat, let entry = entries.first(where: { $0.id == selection.id }) {
                    selection.select(entry)
                    announceSelection(in: entries)
                }
                return true
            }
            guard !event.isARepeat, let id = selection.id, entries.contains(where: { $0.id == id }) else { return true }
            coordinator.performClipboardAction(action, entryID: id, destination: app)
        case .cancel:
            guard !event.isARepeat else { return true }
            if selection.isSelecting {
                selection.endSelecting()
                focusedTarget = .clipboard
            } else if model.clipboardFilter.isEmpty {
                coordinator.hidePanel()
            } else {
                model.clipboardFilter = ""
            }
        }
        return true
    }

    private func announceSelection(in entries: [ClipboardEntry]) {
        guard NSWorkspace.shared.isVoiceOverEnabled,
              let index = entries.firstIndex(where: { $0.id == selection.id }) else { return }
        let entry = entries[index]
        let title = history.pinSettings.names[entry.id] ?? String(entry.clipboardTitle.prefix(80))
        var message = String(localized: "\(index + 1) of \(entries.count), \(title)")
        if selection.isSelecting {
            let state = selection.position(of: entry).map {
                String(localized: "Selected, position \($0)")
            } ?? String(localized: "Not selected")
            message += ". " + state
        }
        AccessibilityNotification.Announcement(message).post()
    }

    private func updateNumberedRows(_ ids: [UUID]) {
        commandNumberPicker.setOrderedTargets(ids.map(CommandNumberTarget.clipboardEntry), owner: commandNumberOwner)
    }

    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        if isInteractive, let id = selection.id { proxy.scrollTo(id, anchor: .center) }
    }
}

struct ClipboardEntryRow: View {
    let entry: ClipboardEntry
    let dragSessionController: PanelDragSessionController
    let commandNumber: Int?
    let onPickCommandNumber: () -> Void
    let copiedPulse: ClipboardCopyPulse?
    let onPreviewAttachments: ([URL], URL) -> Void
    var pinName: String?
    var match: ClipboardMatch?
    var edit: (() -> Void)?
    var namePin: (() -> Void)?
    var history: ClipboardHistory?
    let preview: () -> Void
    var isSelected = false
    var isFocusedRow = false
    var isSelecting = false
    var selectionNumber: Int?
    var onSelect: ((NSEvent.ModifierFlags) -> Void)?
    var paste: (() -> Void)?
    var plainTextAction: (() -> Void)?
    var filePreviewRevision = 0
    var syncStatus: String? = nil
    var retrySync: (() -> Void)? = nil
    let place: (ClipboardPlacementFeedback) -> Bool
    let save: () -> Void
    var pin: (() -> Void)? = nil
    var delete: (() -> Void)? = nil
    @Environment(\.displayScale) private var displayScale
    @State private var previewImages: [NSImage] = []
    @State private var isShowingCopyConfirmation = false
    @State private var copyConfirmationTask: Task<Void, Never>?

    private var dragAdapter: PanelDragSessionAdapter {
        .exporting(
            makeExport: {
                ClipboardEntryDragExportPackage(entry: entry)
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
                    if outcome == .copy {
                        _ = place(.silent)
                    }
                }
            )
        )
    }

    var body: some View {
        PanelContentCard(state: .init(isSelected: isSelected), alignment: .top) {
            if isSelecting, commandNumber == nil {
                PanelLeadingChip {
                    if let selectionNumber {
                        Text(selectionNumber, format: .number)
                            .appFont(.caption, weight: .semibold)
                            .minimumScaleFactor(0.65)
                            .accessibilityLabel("Selected, position \(selectionNumber)")
                    } else {
                        Image(systemName: "circle").accessibilityLabel("Not selected")
                    }
                }
            } else {
                PanelCopySlot(
                    isCopied: isShowingCopyConfirmation,
                    commandNumber: commandNumber,
                    copy: performCopy,
                    onPickCommandNumber: onPickCommandNumber
                )
            }
        } main: {
            ItemRowContent {
                let markedName = match?.excerpt.flatMap { String($0.characters) == pinName ? $0 : nil }
                if let pinName {
                    Text(markedName ?? AttributedString(pinName)).appFont(.headline).lineLimit(1)
                }
                ItemRowText(
                    content: match?.content ?? .literal(entry.clipboardTitle),
                    accessibilityIdentifier: "clipboard-text-\(entry.id)"
                )
                if let excerpt = match?.excerpt, markedName == nil {
                    Text(excerpt)
                        .appFont(.caption)
                        .lineLimit(2)
                        .foregroundStyle(.secondary)
                }
            } previews: {
                if !liveAttachmentPreviewItems.isEmpty {
                    AttachmentPreviewStrip(
                        items: liveAttachmentPreviewItems,
                        onPreviewImage: preview,
                        onPreview: { item in
                            guard let url = item.url else { return }
                            onPreviewAttachments(entry.fileURLs, url)
                        }
                    )
                    // Keep the row and its expanded text alive while retrying previews.
                    .id(filePreviewRevision)
                }
            } metadata: {
                ClipboardEntryMetadata(entry: entry)
                if let number = history?.pinSettings.number(for: entry.id) {
                    Text("⌥⌘\(number)").appFont(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel("Copy pin with Option-Command-\(number)")
                }
                if let syncStatus, entry.isSyncEligible {
                    Text(syncStatus).appFont(.caption2).foregroundStyle(.secondary)
                    if syncStatus == String(localized: "Upload failed"), let retrySync {
                        Button("Retry", action: retrySync).appFont(.caption2)
                    }
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if isSelecting && isFocusedRow {
                Capsule()
                    .fill(SnipSnapTheme.controlTint)
                    .frame(width: 3, height: PanelCardLeadingMetrics.side)
                    .padding(.leading, SnipSnapSpacing.relatedContent / 2)
                    .padding(.top, SnipSnapSpacing.cardContentInset)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .background {
            PanelDragSourceRegion(
                controller: dragSessionController,
                regionID: .clipboardEntry(entry.id),
                adapter: dragAdapter
            )
        }
        .simultaneousGesture(TapGesture().onEnded {
            onSelect?(NSApp.currentEvent?.modifierFlags ?? [])
        }, isEnabled: onSelect != nil)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityActions {
            if isSelecting, let onSelect {
                Button(isSelected ? "Deselect" : "Select") { onSelect([]) }
            }
        }
        .contextMenu {
            if onSelect != nil {
                Button("Copy", action: performCopy)
                if let paste { Button("Paste", action: paste) }
                if let plainTextAction {
                    Button(paste == nil ? "Copy as Plain Text" : "Paste as Plain Text", action: plainTextAction)
                }
                Divider()
            }
            Button("Preview", systemImage: "eye", action: preview)
            if let edit { Button("Edit Text…", systemImage: "pencil", action: edit) }
            if let namePin { Button("Name Pin…", systemImage: "tag", action: namePin) }
            Button("Add to Active List", systemImage: "plus", action: save)
            if entry.isPinned, let history { ClipboardPinShortcutMenu(entry: entry, history: history) }
            if let pin { Button(entry.isPinned ? "Unpin" : "Pin", systemImage: entry.isPinned ? "pin.slash" : "pin", action: pin) }
            if let delete { Button("Delete", role: .destructive, action: delete) }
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

    private func performCopy() {
        _ = place(.notify)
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
            Text("Only on this Mac").appFont(.caption2).foregroundStyle(.secondary)
                .help("Pin to sync this file when clipboard sync is enabled.")
        }
    }
}
