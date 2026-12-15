import AppKit
import SnipSnapCore
import SwiftUI

struct ClipboardListView: View {
    @ObservedObject var model: AppModel
    let coordinator: AppCoordinator
    let dragSessionController: PanelDragSessionController
    @ObservedObject var commandNumberPicker: CommandNumberPicker
    @FocusState.Binding var focusedTarget: PanelFocusTarget?
    let isInteractive: Bool
    @Binding var showingClearConfirmation: Bool
    let onPreviewAttachments: ([URL], URL) -> Void
    @ObservedObject private var history: ClipboardHistory
    @ObservedObject private var destination: ClipboardDestination
    @ObservedObject private var permissions: AccessibilityPermissionController
    private var query: String { model.clipboardFilter.trimmingCharacters(in: .whitespacesAndNewlines) }
    @State private var selection = ClipboardSelection()
    @State private var commandNumberOwner = CommandNumberOwner()
    @State private var hasScrolledFromTop = false

    init(
        model: AppModel,
        coordinator: AppCoordinator,
        dragSessionController: PanelDragSessionController,
        commandNumberPicker: CommandNumberPicker,
        focusedTarget: FocusState<PanelFocusTarget?>.Binding,
        isInteractive: Bool,
        showingClearConfirmation: Binding<Bool>,
        onPreviewAttachments: @escaping ([URL], URL) -> Void
    ) {
        self.model = model
        self.coordinator = coordinator
        self.dragSessionController = dragSessionController
        self.commandNumberPicker = commandNumberPicker
        _focusedTarget = focusedTarget
        self.isInteractive = isInteractive
        _showingClearConfirmation = showingClearConfirmation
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
        let entries = ClipboardSelection.filter(
            model.clipboardViewOptions.apply(to: history.entries), by: filter, additionalText: history.imageText
        )
        let app = target
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                entryList(entries, app: app)
                    .onChange(of: entries.map(\.id)) { _, ids in
                        guard isInteractive else { return }
                        updateNumberedRows(ids)
                        selection.reconcile(entries, searching: !query.isEmpty)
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
            if let entry = entries.first(where: { $0.id == selection.id }) {
                actionBar(entry, app: app)
            }
        }
        .background {
            if isInteractive {
                PanelListKeyTarget(slot: \.clipboardKeyTarget) { event in
                    // The field editor can change before the next SwiftUI update.
                    guard filter == query else { return false }
                    return handleKey(event, entries: entries, app: app)
                }
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
            if destination.application?.isTerminated == true { destination.application = nil }
        }
        .onDisappear { commandNumberPicker.releaseOwner(commandNumberOwner) }
    }

    private func entryList(_ entries: [ClipboardEntry], app: NSRunningApplication?) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    LazyVStack(alignment: .leading, spacing: PanelListMetrics.rowSpacing) {
                        ForEach(entries) { entry in
                            entryRow(entry, app: app)
                                .id(entry.id)
                        }
                    }
                    .padding(.horizontal, PanelListMetrics.horizontalContentInset)
                    .padding(.vertical, PanelListMetrics.verticalContentInset)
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
                        } else {
                            Button(history.isPaused ? "Resume" : "Pause") {
                                history.setPaused(!history.isPaused)
                            }
                        }
                        Menu("History actions", systemImage: "ellipsis.circle") {
                            if !history.skipsNextCopy {
                                Button("Skip Next Copy", systemImage: "forward.end") {
                                    history.setSkipsNextCopy(true)
                                }
                                .disabled(history.isPaused)
                                Divider()
                            }
                            Button("Clear unpinned history", systemImage: "trash", role: .destructive) {
                                showingClearConfirmation = true
                            }
                            .disabled(!history.entries.contains { !$0.isPinned })
                        }
                        .labelStyle(.iconOnly)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("History actions")
                    }
                    .background { PanelDragBlockingRegion(controller: dragSessionController) }
                }
            }
        }
        .scrollEdgeEffectStyle(.hard, for: .top)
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
            if entries.isEmpty { emptyState.allowsHitTesting(false) }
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

    private func entryRow(_ entry: ClipboardEntry, app: NSRunningApplication?) -> some View {
        let key = CommandNumberTarget.clipboardEntry(entry.id)
        return ClipboardEntryRow(
            entry: history.resolvedEntry(entry),
            dragSessionController: dragSessionController,
            commandNumber: commandNumberPicker.displayedNumber(for: key),
            onPickCommandNumber: { commandNumberPicker.pick(key) },
            copiedPulse: model.clipboardCopyPulse,
            onPreviewAttachments: onPreviewAttachments,
            query: query,
            history: history,
            preview: { preview(entry) },
            isSelected: selection.id == entry.id,
            onSelect: {
                selection.select(entry.id)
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

    private func actionBar(_ entry: ClipboardEntry, app: NSRunningApplication?) -> some View {
        let primary = ClipboardAction.primary(pasteOnReturn: history.pasteOnReturn, canPaste: app != nil)
        let pasteTitle = app?.localizedName.map { String(localized: "Paste in \($0)") } ?? String(localized: "Paste")
        return HStack(spacing: SnipSnapSpacing.relatedContent) {
            Button("Preview", systemImage: "eye") { preview(entry) }
                .labelStyle(.iconOnly)
                .help("Preview (⌘Y)")
                .accessibilityIdentifier("clipboard-preview")
            if entry.supportsPlainText {
                Button("Plain text") {
                    perform(.plainText(canPaste: app != nil), entry.id, app)
                }
                .help(app == nil ? "Copy as Plain Text (⌥⇧↩)" : "Paste as Plain Text (⌥⇧↩)")
                .accessibilityLabel(app == nil ? "Copy as Plain Text" : "Paste as Plain Text")
            }
            Spacer(minLength: 0)
            if app != nil {
                Button(primary == .copy ? pasteTitle : String(localized: "Copy")) {
                    perform(primary == .copy ? .paste : .copy, entry.id, app)
                }
                .help("Option-Return")
            }
            AppPrimaryActionButton {
                perform(primary, entry.id, app)
            } label: {
                HStack {
                    Text(primary == .paste ? pasteTitle : String(localized: "Copy"))
                    Image(systemName: "return").accessibilityHidden(true)
                }
            }
            .accessibilityIdentifier("clipboard-primary-action")
        }
        .lineLimit(1)
        .controlSize(.small)
        .padding(.horizontal, PanelListMetrics.horizontalContentInset)
        .padding(.vertical, SnipSnapSpacing.relatedContent)
        .background { PanelDragBlockingRegion(controller: dragSessionController) }
    }

    private func preview(_ entry: ClipboardEntry) {
        guard isInteractive else { return }
        coordinator.presentPanelDialog(
            id: .clipboardPreview, title: String(localized: "Clipboard Preview"), onDismiss: {}
        ) {
            ClipboardPreviewDialog(history: history, entryID: entry.id) {
                coordinator.dismissPanelDialog(id: .clipboardPreview)
            }
        }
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

    private func handleKey(_ event: NSEvent, entries: [ClipboardEntry], app: NSRunningApplication?) -> Bool {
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
            guard editingFilter else { return false }
        }
        switch command {
        case .move(let delta):
            let previous = selection.id
            selection.move(delta, in: entries)
            if selection.id != previous, NSWorkspace.shared.isVoiceOverEnabled,
               let index = entries.firstIndex(where: { $0.id == selection.id }) {
                let entry = entries[index]
                let fallback = entry.standaloneImageRepresentations.isEmpty
                    ? String(localized: "Clipboard item") : String(localized: "Image")
                let title = entry.text.isEmpty ? fallback : String(entry.text.prefix(80))
                let message = String(localized: "\(index + 1) of \(entries.count), \(title)")
                AccessibilityNotification.Announcement(message).post()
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
            guard !event.isARepeat, let id = selection.id, entries.contains(where: { $0.id == id }) else { return true }
            coordinator.performClipboardAction(action, entryID: id, destination: app)
        case .cancel:
            guard !event.isARepeat else { return true }
            if model.clipboardFilter.isEmpty { coordinator.hidePanel() } else { model.clipboardFilter = "" }
        }
        return true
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
    var query = ""
    var history: ClipboardHistory?
    var preview: (() -> Void)?
    var isSelected = false
    var onSelect: (() -> Void)?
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
            PanelCopySlot(
                isCopied: isShowingCopyConfirmation,
                commandNumber: commandNumber,
                copy: performCopy,
                onPickCommandNumber: onPickCommandNumber
            )
        } main: {
            ItemRowContent {
                let match = ClipboardMatch(entry: entry, query: query, additionalText: history?.imageText(for: entry) ?? "")
                ItemRowText(
                    content: match.content,
                    accessibilityIdentifier: "clipboard-text-\(entry.id)"
                )
                if let excerpt = match.excerpt {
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
            if isSelected {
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
        .simultaneousGesture(TapGesture().onEnded { onSelect?() }, isEnabled: onSelect != nil)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .contextMenu {
            if onSelect != nil {
                Button("Copy", action: performCopy)
                if let paste { Button("Paste", action: paste) }
                if let plainTextAction {
                    Button(paste == nil ? "Copy as Plain Text" : "Paste as Plain Text", action: plainTextAction)
                }
                Divider()
            }
            if let preview { Button("Preview", systemImage: "eye", action: preview) }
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
                        content: .literal(entry.text.isEmpty ? String(localized: "Clipboard item") : entry.text),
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

struct ClipboardMatch {
    let content: SnipTextContent
    let excerpt: AttributedString?

    init(entry: ClipboardEntry, query: String, additionalText: String = "") {
        let text = entry.text.isEmpty ? String(localized: "Clipboard item") : entry.text
        let needle = query
        guard !needle.isEmpty else {
            content = .literal(text)
            excerpt = nil
            return
        }
        if !entry.text.isEmpty, text.utf8.count <= SnipTextPreview.characterLimit,
           let range = text.localizedStandardRange(of: needle),
           text[..<range.lowerBound].count < 55,
           !text[..<range.lowerBound].contains(where: \.isNewline) {
            content = .prepared(source: text, text: Self.highlight(text[...], range), accessibilityText: text)
            excerpt = nil
            return
        }
        content = .literal(text)
        let fields = [entry.text] + entry.fileNames + [additionalText]
        guard let searchable = fields.first(where: { $0.localizedStandardContains(needle) }),
              let range = searchable.localizedStandardRange(of: needle) else {
            excerpt = nil
            return
        }
        let context = searchable[..<range.lowerBound].suffix(18)
        let start = context.lastIndex(where: \.isNewline).map { searchable.index(after: $0) } ?? context.startIndex
        let end = searchable[range.upperBound...].prefix(44).endIndex
        excerpt = Self.highlight(searchable[start..<end], range)
    }

    private static func highlight(_ text: Substring, _ match: Range<String.Index>) -> AttributedString {
        var marked = AttributedString(text[match])
        marked.backgroundColor = SnipSnapColors.searchMatch
        marked.inlinePresentationIntent = .stronglyEmphasized
        return AttributedString(text[..<match.lowerBound]) + marked + AttributedString(text[match.upperBound...])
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
