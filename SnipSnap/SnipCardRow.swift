import SwiftUI
import SnipSnapCore

struct SnipCardRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.self) private var environment
    let snip: Snip
    let appearance: SnipListAppearance
    let isRecovered: Bool
    let isSelected: Bool
    let isEditing: Bool
    let commandNumber: Int?
    let onPickCommandNumber: () -> Void
    let editAttachments: [URL]
    let isSaving: Bool
    let attachmentURL: (SnipAttachment) -> URL?
    let onPreviewSavedAttachments: ([SnipAttachment], SnipAttachment) -> Void
    let onPreviewLocalAttachments: ([URL], URL) -> Void
    let onRemovePreviewURL: (URL) -> Void
    let onAddEditAttachments: ([URL]) -> Void
    let onRemoveEditAttachment: (URL) -> Void
    /// Selects the snip and says whether its text should expand or collapse too.
    let onSelect: (_ isPointerClick: Bool) -> Bool
    let onOpen: () -> Void
    /// Says what the leading control does: check off and copy, or check off and paste.
    let useSource: PanelUseSource
    let onToggleDone: (ClipboardAction) -> Void
    let onCopy: (ClipboardAction) async -> Bool
    let onChooseFiles: () -> Void
    let onCaptureScreenArea: (@escaping @MainActor (URL?) -> Void) -> Void
    let onCancelEdit: () -> Void
    let onSaveEdit: (String) async -> Bool
    let onEditError: (String) -> Void

    @State private var expansionRequests = 0
    @State private var isCopied = false
    @State private var copyConfirmationID = UUID()
    @State private var editText = ""
    @State private var temporaryAttachmentURLs: Set<URL> = []
    @State private var editSessionID = UUID()
    @State private var editorFocused = false

    var body: some View {
        PanelContentCard(
            state: PanelContentCardState(
                // The raised card marks the row being edited; a selection fill would gray it.
                isSelected: isSelected && !isEditing,
                isSubdued: snip.isDone && !snip.isPinned && !isEditing
            ),
            surface: isEditing ? .card : .row
        ) {
            if snip.isPinned {
                PanelUseReader(useSource) { label in
                    PanelCopySlot(
                        isCopied: isCopied,
                        isPinned: true,
                        appearance: appearance,
                        label: label,
                        commandNumber: commandNumber,
                        copy: {
                            Task {
                                guard await onCopy(label.action) else { return }
                                isCopied = true
                                copyConfirmationID = UUID()
                            }
                        },
                        onPickCommandNumber: onPickCommandNumber
                    )
                }
                .disabled(isEditing)
                .task(id: copyConfirmationID) {
                    guard isCopied else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled else { return }
                    isCopied = false
                }
            } else if let commandNumber {
                PanelCommandNumberButton(
                    number: commandNumber,
                    appearance: appearance,
                    action: onPickCommandNumber
                )
            } else {
                PanelUseReader(useSource) { label in
                    doneButton(label)
                }
            }
        } main: {
            if isEditing {
                editingBody
                    .transition(
                        reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom))
                    )
            } else {
                draggableBody
                    .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.opacity)
            }
        }
        .onTapGesture(count: 2) {
            if !isEditing { onOpen() }
        }
        .onTapGesture(count: 1) {
            if !isEditing, onSelect(true) { expansionRequests += 1 }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: isEditing)
        .onChange(of: isEditing, initial: true) { _, editing in
            guard editing else {
                editSessionID = UUID()
                removeTemporaryAttachments()
                editorFocused = false
                return
            }
            editSessionID = UUID()
            editText = snip.content
            Task { @MainActor in
                await Task.yield()
                editorFocused = true
            }
        }
        .onChange(of: isSaving) { _, saving in
            if saving { editSessionID = UUID() }
        }
        .onDisappear {
            editSessionID = UUID()
            removeTemporaryAttachments()
        }
    }

    private func doneButton(_ label: PanelUseLabel) -> some View {
        Button { onToggleDone(label.action) } label: {
            Image(systemName: snip.isDone ? "checkmark.circle.fill" : "circle")
                .resizable()
                .scaledToFit()
                .foregroundStyle(appearance.controlTint)
                .frame(
                    width: PanelCardLeadingMetrics.controlSide,
                    height: PanelCardLeadingMetrics.controlSide
                )
                .frame(
                    width: PanelCardLeadingMetrics.side,
                    height: PanelCardLeadingMetrics.side
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SnipCompletionLanguage.menuActionTitle(isDone: snip.isDone))
        .accessibilityValue(SnipCompletionLanguage.stateTitle(isDone: snip.isDone))
        .help(snip.isDone
            ? SnipCompletionLanguage.actionTitle(isDone: true)
            : String(localized: "\(SnipCompletionLanguage.menuActionTitle(isDone: false)) and \(label.title)"))
        .focusable(false)
        .disabled(isEditing)
    }

    private var draggableBody: some View {
        SnipMarkdownContent(source: snip.content) { text in
            ItemRowContent {
                if !snip.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ItemRowText(
                        content: text,
                        isDone: snip.isDone && !snip.isPinned,
                        expansionRequests: expansionRequests,
                        accessibilityIdentifier: "snip-text-\(snip.id)",
                        onActivate: onSelect,
                        onDoubleClick: onOpen
                    )
                }
            } previews: {
                if !snip.attachments.isEmpty {
                    AttachmentPreviewStrip(
                        items: attachmentPreviewItems,
                        onPreview: { item in
                            guard let attachment = snip.attachments.first(where: {
                                $0.id.uuidString == item.id
                            }) else { return }
                            onPreviewSavedAttachments(snip.attachments, attachment)
                        }
                    )
                }
            } metadata: {
                SnipRowMetadata(
                    date: snip.updatedAt,
                    isPinned: snip.isPinned,
                    isAgent: snip.origin == .agent,
                    agentContextLabel: snip.agentContextLabel,
                    isRecovered: isRecovered,
                    showsPin: false
                )
                SnipLinkPills(text: snip.content)
            }
        }
    }

    private var attachmentPreviewItems: [AttachmentPreviewItem] {
        snip.attachments.map { attachment in
            AttachmentPreviewItem(
                attachment: attachment,
                url: attachmentURL(attachment)
            )
        }
    }

    private var editingBody: some View {
        VStack(alignment: .leading, spacing: SnipSnapSpacing.relatedContent) {
            if !editAttachments.isEmpty {
                AttachmentPreviewStrip(
                    items: editAttachmentPreviewItems,
                    onPreview: { item in
                        guard let url = item.url else { return }
                        onPreviewLocalAttachments(editAttachments, url)
                    },
                    onRemove: { item in
                        guard let url = item.url else { return }
                        onRemovePreviewURL(url)
                        onRemoveEditAttachment(url)
                    }
                )
            }

            PanelMultilineTextInput(
                "Snip text",
                text: editTextBinding,
                lineRange: PanelInlineEditMetrics.textLineRange,
                lineSpacing: 2,
                isFocused: editorFocused,
                startsWithCaretAtEnd: true,
                attachesDroppedFiles: true,
                onFocusChange: { editorFocused = $0 },
                onPasteImages: pasteImagesIntoEdit,
                onPasteLargeText: pasteLargeTextIntoEdit,
                onSubmit: saveEdit
            )
                .onKeyPress(.escape) {
                    cancelEdit()
                    return .handled
                }
                .onKeyPress("s", phases: .down) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    saveEdit()
                    return .handled
                }

            editActions
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var editTextBinding: Binding<String> {
        Binding(
            get: { editText },
            set: { value in
                if let pasted = LargePastedText.largeInsertion(from: editText, to: value) {
                    pasteLargeTextIntoEdit(pasted)
                    return
                }
                editText = value
            }
        )
    }

    private var editAttachmentPreviewItems: [AttachmentPreviewItem] {
        editAttachments.map(AttachmentPreviewItem.init(url:))
    }

    @MainActor
    private func pasteLargeTextIntoEdit(_ text: String) {
        guard !isSaving else { return }
        let sessionID = editSessionID
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try LargePastedText.write(text) }
            }.value
            switch result {
            case .success(let url):
                guard editSessionID == sessionID else {
                    removeTemporaryFiles([url])
                    return
                }
                temporaryAttachmentURLs.insert(url)
                onAddEditAttachments([url])
            case .failure:
                onEditError(
                    String(localized: "Couldn’t prepare pasted text. Try again.")
                )
            }
        }
    }

    @MainActor
    private func pasteImagesIntoEdit(_ images: [PanelPastedImage]) {
        guard !isSaving else { return }
        let sessionID = editSessionID
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                PanelPastedImageStaging.write(images)
            }.value
            switch result {
            case .success(let urls):
                guard editSessionID == sessionID else {
                    removeTemporaryFiles(urls)
                    return
                }
                temporaryAttachmentURLs.formUnion(urls)
                onAddEditAttachments(urls)
            case .failure(let error):
                onEditError(error.localizedDescription)
            }
        }
    }

    private func captureScreenAreaIntoEdit() {
        guard !isSaving else { return }
        let sessionID = editSessionID
        onCaptureScreenArea { url in
            guard let url else { return }
            guard editSessionID == sessionID else {
                removeTemporaryFiles([url])
                return
            }
            temporaryAttachmentURLs.insert(url)
            onAddEditAttachments([url])
        }
    }

    private func removeTemporaryAttachments() {
        removeTemporaryFiles(Array(temporaryAttachmentURLs))
        temporaryAttachmentURLs.removeAll()
    }

    private func removeTemporaryFiles(_ urls: [URL]) {
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private var editActions: some View {
        HStack(spacing: SnipSnapSpacing.relatedContent) {
            Menu {
                Button("Choose Files…", action: onChooseFiles)
                Button("Capture Screen Area…", action: captureScreenAreaIntoEdit)
            } label: {
                editActionIcon("plus")
            }
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .disabled(isSaving)
            .help("Add Attachment")
            .accessibilityLabel("Add Attachment")

            Spacer(minLength: SnipSnapSpacing.relatedContent)

            PanelInlineEditCommitButtons(
                saveTitle: String(localized: "Save Snip"),
                canSave: canSaveEdit,
                tint: appearance.controlTint,
                labelColor: appearance.filledControlLabel(in: environment),
                cancel: cancelEdit,
                save: saveEdit
            )
        }
    }

    private func editActionIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: PanelControlMetrics.actionIconLength, weight: .semibold))
            .foregroundStyle(.secondary)
            .panelStandaloneActionControl(length: PanelControlMetrics.actionHeight)
    }

    private var canSaveEdit: Bool {
        !isSaving
            && (!editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !editAttachments.isEmpty)
    }

    private func cancelEdit() {
        guard !isSaving else { return }
        editorFocused = false
        onCancelEdit()
    }

    private func saveEdit() {
        guard canSaveEdit else { return }
        let text = editText
        Task { @MainActor in
            if await onSaveEdit(text) {
                editorFocused = false
            }
        }
    }
}
