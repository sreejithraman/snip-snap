import Foundation
import Observation
import PhotosUI
import QuickLook
import SnipSnapCore
import SwiftUI

@Observable @MainActor
final class SnipEditorDraft {
    /// Where a picked file goes.
    private enum AttachmentTarget: Equatable {
        case append
        case replace(UUID)
    }

    /// Saving and staging both read the staging directory, so one runs at a time.
    private enum Work {
        case idle
        case staging(session: UUID, task: Task<Void, Never>, pending: PendingStaging)
        case saving(session: UUID)
    }

    /// Pending thumbnails for the attachments a staging pass adds, or for the one it replaces.
    private struct PendingStaging {
        let attachments: PendingAttachments
        let replacing: UUID?
    }

    /// A discarded draft keeps its staging directory until running work stops reading it.
    private enum Phase {
        case editing(Work)
        case discarded(finishing: Work)
    }

    /// Pickers and previews are modal, so one occupies the editor at a time.
    private enum Presentation: Equatable {
        case none
        case picker(AttachmentSource)
        case preparingPreview(session: UUID)
        case preview(URL)
    }

    let original: Snip
    var content: String
    private(set) var attachments: [AttachmentDraft]
    /// The Photos picker's selection, which the editor stages and clears.
    var selectedPhotos: [PhotosPickerItem] = []
    private var phase = Phase.editing(.idle)
    private var presentation = Presentation.none
    /// A picker's result can arrive after it closes.
    private var pendingPick: AttachmentTarget? = nil
    /// The camera can't redraw for a new size, so a layout swap rebuilds it under a new identity.
    private(set) var cameraIdentity = 0
    /// Tests replace this to hold staging open.
    @ObservationIgnored var mediaStager: AttachmentMediaStage = AttachmentMediaStager.stage(_:in:reportingTo:)
    private let stagingDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnipSnapAttachmentDrafts", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    init(snip: Snip) {
        original = snip
        content = snip.content
        attachments = snip.attachments.map { attachment in
            AttachmentDraft(
                id: attachment.id,
                fileName: attachment.fileName,
                byteCount: attachment.byteCount,
                url: nil,
                source: .existing(attachmentID: attachment.id),
                contentType: attachment.contentType
            )
        }
    }

    private var work: Work {
        switch phase {
        case .editing(let work), .discarded(finishing: let work): work
        }
    }

    var isSaving: Bool {
        if case .saving = work { true } else { false }
    }

    var isStaging: Bool {
        if case .staging = work { true } else { false }
    }

    private var pendingStaging: PendingStaging? {
        if case .staging(_, _, let pending) = work { pending } else { nil }
    }

    var pendingAttachments: PendingAttachments? { pendingStaging?.attachments }

    /// The attachment a running replacement stands in for.
    var pendingReplacementID: UUID? { pendingStaging?.replacing }

    var previewURL: URL? {
        if case .preview(let url) = presentation { url } else { nil }
    }

    var presentedPicker: AttachmentSource? {
        if case .picker(let source) = presentation { source } else { nil }
    }

    /// A replacing picker takes one item.
    var pickerReplacesAttachment: Bool {
        if case .some(.replace) = pendingPick { true } else { false }
    }

    private var isPreviewing: Bool {
        switch presentation {
        case .preparingPreview, .preview: true
        case .none, .picker: false
        }
    }

    var canDismiss: Bool {
        guard case .editing = phase else { return false }
        return AttachmentDraftLifecycle.allowsSaving(
            isSaving: isSaving,
            isStaging: isStaging,
            isImporting: presentedPicker == .files,
            isPickingMedia: presentedPicker == .photos || presentedPicker == .camera,
            isPreviewing: isPreviewing
        )
    }

    /// Whether saving would change the snip. An unchanged draft can give way to another snip.
    var hasChanges: Bool {
        content != original.content
            || attachments.count != original.attachments.count
            || attachments.contains { attachment in
                if case .existing = attachment.source { false } else { true }
            }
    }

    var canSave: Bool {
        canDismiss
            && (!content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    func save(using model: IOSAppModel) async -> Bool {
        guard canSave else { return false }
        let session = UUID()
        phase = .editing(.saving(session: session))
        let succeeded = await model.saveInlineSnipEdit(self)
        finishSaving(session, succeeded: succeeded)
        return succeeded
    }

    func stopImport() {
        if case .staging(session: _, task: let task, pending: _) = work { task.cancel() }
    }

    func discard() {
        guard case .editing(let work) = phase else { return }
        phase = .discarded(finishing: work)
        presentation = .none
        pendingPick = nil
        switch work {
        case .idle: cleanStagingDirectory()
        case .staging(session: _, task: let task, pending: _): task.cancel()
        case .saving: break
        }
    }

    func presentAttachmentPicker(_ source: AttachmentSource, replacing attachmentID: UUID? = nil) {
        presentation = .picker(source)
        pendingPick = attachmentID.map(AttachmentTarget.replace) ?? .append
    }

    /// The picker closed itself. Its pending pick waits for the result.
    func dismissAttachmentPicker(_ source: AttachmentSource) {
        guard presentation == .picker(source) else { return }
        presentation = .none
    }

    /// The root calls this after it swaps its compact and regular trees, as when an iPhone Duo folds. The
    /// camera stays up, rebuilt for the new size. An unconfirmed photo is discarded; the draft stays.
    func layoutDidSwap() {
        if presentation == .picker(.camera) { cameraIdentity += 1 }
    }

    func finishCameraCapture(_ image: UIImage?, using model: IOSAppModel) {
        dismissAttachmentPicker(.camera)
        if let image {
            stageMedia(.camera(image), using: model)
        } else {
            pendingPick = nil
        }
    }

    func previewAttachment(_ attachment: AttachmentDraft, using model: IOSAppModel) {
        guard case .editing = phase, presentation == .none else { return }
        let session = UUID()
        presentation = .preparingPreview(session: session)
        Task {
            let url = await attachment.previewURL(prepareExisting: {
                await model.prepareAttachmentPreview($0)
            })
            guard presentation == .preparingPreview(session: session) else { return }
            presentation = preparedPreview(of: attachment, at: url, using: model)
        }
    }

    func pageAttachmentPreview(to url: URL) {
        guard case .preview = presentation else { return }
        presentation = .preview(url)
    }

    func dismissAttachmentPreview() {
        guard case .preview = presentation else { return }
        presentation = .none
    }

    func stage(_ result: Result<[URL], any Error>, using model: IOSAppModel) {
        switch result {
        case .success(let urls):
            stageMedia(.files(urls), using: model)
        case .failure(let error):
            let nsError = error as NSError
            if nsError.domain != NSCocoaErrorDomain || nsError.code != NSUserCancelledError {
                model.presentError(error, operation: "attachment.import_select")
            }
            pendingPick = nil
        }
    }

    func stageMedia(_ input: AttachmentMediaInput, using model: IOSAppModel) {
        guard case .editing(.idle) = phase else { return }
        let target = pendingPick ?? .append
        pendingPick = nil
        let selectedInput: AttachmentMediaInput
        if case .files(let urls) = input, case .replace = target {
            selectedInput = .files(Array(urls.prefix(1)))
        } else {
            selectedInput = input
        }
        let replacing: UUID? = if case .replace(let id) = target { id } else { nil }
        let pending = PendingAttachments(count: selectedInput.itemCount)
        startStaging(
            failureOperation: "attachment.import_stage",
            pending: PendingStaging(attachments: pending, replacing: replacing),
            using: model
        ) { [mediaStager, stagingDirectory] in
            let staged = try await mediaStager(selectedInput, stagingDirectory, pending)
            return (staged, { $0.applyStaged(staged, to: target) })
        }
    }

    /// Pasted files and text land together, so typing waits for them.
    func stagePastedAttachments(_ providers: [NSItemProvider], at selection: NSRange, using model: IOSAppModel) {
        guard case .editing(.idle) = phase, presentation == .none else { return }
        let body = content
        startStaging(
            failureOperation: "composer.paste_stage",
            pending: PendingStaging(
                attachments: PendingAttachments(count: providers.filter(ComposerPasteboard.isAttachment).count),
                replacing: nil
            ),
            using: model
        ) { [stagingDirectory] in
            let pasted = try await ComposerPasteboard.stage(providers, in: stagingDirectory)
            return (pasted.files, { draft in
                draft.content = pasted.inserting(into: body, at: selection)
                draft.applyStaged(pasted.files, to: .append)
            })
        }
    }

    /// Runs one staging pass; its files apply only if the draft is still being edited.
    private func startStaging(
        failureOperation: StaticString,
        pending: PendingStaging,
        using model: IOSAppModel,
        _ stage: @escaping @MainActor () async throws -> ([StagedAttachment], (SnipEditorDraft) -> Void)
    ) {
        let session = UUID()
        // The task runs on the main actor, so it starts only after `phase` is set.
        let task = Task {
            var staged: [StagedAttachment] = []
            defer { finishStaging(session) }
            do {
                let (files, apply) = try await stage()
                staged = files
                try Task.checkCancellation()
                guard case .editing = phase else {
                    AttachmentDraftStager.clean(staged)
                    return
                }
                apply(self)
            } catch {
                AttachmentDraftStager.clean(staged)
                // A stopped pass reports nothing, even when it fails while stopping.
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                model.presentError(error, operation: failureOperation)
            }
        }
        phase = .editing(.staging(session: session, task: task, pending: pending))
    }

    private func finishSaving(_ session: UUID, succeeded: Bool) {
        switch phase {
        case .editing(.saving(session: let current)) where current == session:
            phase = .editing(.idle)
            if succeeded { cleanStagingDirectory() }
        case .discarded(finishing: .saving(session: let current)) where current == session:
            finishDiscardedWork()
        default:
            break
        }
    }

    private func finishStaging(_ session: UUID) {
        switch phase {
        case .editing(.staging(session: let current, task: _, pending: _)) where current == session:
            phase = .editing(.idle)
        case .discarded(finishing: .staging(session: let current, task: _, pending: _)) where current == session:
            finishDiscardedWork()
        default:
            break
        }
    }

    /// Running work no longer reads the discarded draft's staged files.
    private func finishDiscardedWork() {
        phase = .discarded(finishing: .idle)
        cleanStagingDirectory()
    }

    private func preparedPreview(
        of attachment: AttachmentDraft, at url: URL?, using model: IOSAppModel
    ) -> Presentation {
        guard let url, attachments.first(where: { $0.id == attachment.id }) == attachment else { return .none }
        if case .existing = attachment.source {
            return .preview(model.usableAttachmentURL(for: attachment.id) ?? url)
        }
        return .preview(url)
    }

    private func applyStaged(_ staged: [StagedAttachment], to target: AttachmentTarget) {
        if case .replace(let targetID) = target, let replacement = staged.first {
            replaceAttachment(id: targetID, with: replacement)
        } else {
            attachments.append(contentsOf: staged.map(AttachmentDraft.added))
        }
    }

    private func replaceAttachment(id: UUID, with file: StagedAttachment) {
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        let originalID = attachments[index].source.originalAttachmentID
        removeStagedFile(for: attachments[index])
        let source: AttachmentDraft.Source
        if let originalID {
            source = .replacement(attachmentID: originalID)
        } else {
            source = .added
        }
        attachments[index] = AttachmentDraft(
            id: id,
            fileName: file.fileName,
            byteCount: file.byteCount,
            url: file.url,
            source: source
        )
    }

    func removeAttachment(id: UUID) {
        guard let attachment = attachments.first(where: { $0.id == id }) else { return }
        removeStagedFile(for: attachment)
        attachments.removeAll { $0.id == id }
    }

    private func removeStagedFile(for attachment: AttachmentDraft) {
        guard attachment.source.isStaged, let url = attachment.url else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func cleanStagingDirectory() {
        AttachmentDraftStager.clean(stagingDirectory)
    }
}

/// Edits a saved snip in place of the composer, the way chat apps edit a sent message.
struct SnipEditComposer: View {
    @Bindable var draft: SnipEditorDraft
    let model: IOSAppModel
    @Binding var isFocused: Bool
    let controlLength: CGFloat
    let saveSize: CGSize
    let iconLength: CGFloat
    /// The most height the library layout leaves for this composer, or nil before it is known.
    let availableHeight: CGFloat?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false
    @State private var overflows = false
    @State private var height: CGFloat = 0
    @State private var cardHeight: CGFloat = 0
    @State private var cardContentHeight: CGFloat = 0
    @State private var fieldHeight: CGFloat = 0
    @State private var confirmsDiscard = false

    private var appearance: SnipListAppearance { listAppearance(for: draft.original, in: model.lists) }
    private var ownsPresentation: Bool { model.snipEditorDraft === draft }
    /// The least height that shows a whole line of text.
    @ScaledMetric(relativeTo: .body) private var scaledLineLength: CGFloat = 28
    /// At the largest text sizes, a control can be taller than all the available height.
    private var addButtonLength: CGFloat {
        let minimum = max(CompactControlMetrics.minimumInteractiveLength, scaledLineLength)
        return min(controlLength, max(minimum, availableHeight ?? .infinity))
    }
    /// The card gets what a failure message above it leaves, but stays as tall as the Add button beside it.
    private var cardAvailableHeight: CGFloat? {
        availableHeight.map { max(addButtonLength, $0 - (height - cardHeight)) }
    }
    /// The field gets what the card's other parts leave. At its one-line minimum, the card scrolls instead.
    private var fieldAvailableHeight: CGFloat? {
        cardAvailableHeight.map { $0 - (cardContentHeight - fieldHeight) }
    }

    var body: some View {
        VStack(spacing: SnipSnapSpacing.relatedContent) {
            IOSInlineFailureView(model: model, operations: ["snip.update", "snip.edit_attachments", "attachment.", "composer.paste_stage"])

            HStack(alignment: .bottom, spacing: SnipSnapSpacing.relatedContent) {
                addAttachmentButton

                GlassEffectContainer {
                    CappedHeight(maximum: cardAvailableHeight) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                header

                                if !draft.attachments.isEmpty || draft.pendingAttachments != nil {
                                    ScrollViewReader { proxy in
                                        AttachmentEditorControls(
                                            attachments: draft.attachments,
                                            model: model,
                                            isDisabled: !draft.canDismiss,
                                            pendingReplacementID: draft.pendingReplacementID,
                                            preview: { draft.previewAttachment($0, using: model) },
                                            replace: { attachment, source in
                                                draft.presentAttachmentPicker(source, replacing: attachment.id)
                                            },
                                            remove: { draft.removeAttachment(id: $0.id) }
                                        ) {
                                            if let pending = draft.pendingAttachments {
                                                HStack(alignment: .top, spacing: 12) {
                                                    ForEach(pending.progress.indices, id: \.self) { index in
                                                        PendingAttachmentEditorTile(progress: pending.progress[index])
                                                    }
                                                }
                                                .modifier(RevealPendingAttachments(proxy: proxy))
                                            }
                                        }
                                    }
                                    .padding(.horizontal, SnipSnapSpacing.cardContentInset)
                                    .padding(.bottom, SnipSnapSpacing.relatedContent)
                                }

                                HStack(alignment: .bottom, spacing: SnipSnapSpacing.relatedContent) {
                                    ComposerTextInput(
                                        prompt: String(localized: "Snip text"),
                                        text: $draft.content,
                                        isFocused: $isFocused,
                                        isEnabled: ownsPresentation && draft.canDismiss,
                                        isPasteEnabled: !draft.isStaging,
                                        isTextInputEnabled: !draft.isStaging,
                                        maximumLines: 6,
                                        availableHeight: fieldAvailableHeight,
                                        fillsAvailableHeight: isExpanded,
                                        onOverflowChange: { overflows = $0 },
                                        onPasteAttachments: { providers, selection in
                                            draft.stagePastedAttachments(providers, at: selection, using: model)
                                        }
                                    )
                                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fieldHeight = $0 }
                                    .padding(.horizontal, SnipSnapSpacing.relatedContent)
                                    .padding(.bottom, SnipSnapSpacing.relatedContent)
                                    .frame(minHeight: controlLength, alignment: .bottom)
                                    .accessibilityIdentifier("edit-snip-text")

                                    saveButton
                                }
                                .padding(.leading, SnipSnapSpacing.relatedContent / 2)
                                .padding(.trailing, SnipSnapSpacing.relatedContent)
                            }
                            .frame(minHeight: controlLength)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardContentHeight = $0 }
                        }
                        .accessibilityIdentifier("edit-snip-card")
                        .scrollBounceBehavior(.basedOnSize)
                        // Reaching the header keeps the keyboard. Dragging the text hides it.
                        .scrollDismissesKeyboard(.never)
                        // Text and Save show first; the header scrolls into view.
                        .defaultScrollAnchor(.bottom)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(appearance.color.opacity(0.6), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .animation(reduceMotion ? nil : .snappy, value: isExpanded)
        // Without the keyboard, the list controls return below the composer, so it collapses.
        .onChange(of: isFocused) { _, focused in
            if !focused { isExpanded = false }
        }
        .onChange(of: draft.content) {
            if ownsPresentation { model.haptics.invalidatePendingFeedback() }
        }
        .photosPicker(
            isPresented: pickerBinding(.photos),
            selection: $draft.selectedPhotos,
            maxSelectionCount: draft.pickerReplacesAttachment ? 1 : nil,
            matching: .images,
            preferredItemEncoding: .current
        )
        .onChange(of: draft.selectedPhotos) { _, items in
            guard ownsPresentation, !items.isEmpty else { return }
            draft.selectedPhotos = []
            draft.stageMedia(.photos(items), using: model)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "pencil")
                .foregroundStyle(appearance.color)
                .accessibilityHidden(true)
            Text("Editing Snip")
                .appFont(.footnote, weight: .semibold)
                .foregroundStyle(.secondary)
            Spacer(minLength: SnipSnapSpacing.relatedContent)
            if overflows || isExpanded { expandButton }
            cancelButton
        }
        .padding(.leading, SnipSnapSpacing.cardContentInset)
        .padding(.trailing, 2)
    }

    private func pickerBinding(_ source: AttachmentSource) -> Binding<Bool> {
        Binding(
            get: { ownsPresentation && draft.presentedPicker == source },
            set: { isPresented in
                guard ownsPresentation, !isPresented else { return }
                draft.dismissAttachmentPicker(source)
            }
        )
    }

    private var addAttachmentButton: some View {
        AttachmentSourceMenu(choose: { source in
            model.haptics.invalidatePendingFeedback()
            draft.presentAttachmentPicker(source)
        }) {
            Image(systemName: "plus")
                .appFont(.title3, weight: .medium)
                .frame(width: addButtonLength, height: addButtonLength)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .disabled(!draft.canDismiss)
        .accessibilityLabel("Add Attachments")
        .accessibilityIdentifier("edit-snip-add-attachments")
    }

    private var expandButton: some View {
        Button {
            isExpanded.toggle()
            // Editing with the keyboard hides the list controls, so the expanded field has the most room.
            if isExpanded { isFocused = true }
        } label: {
            EditorSecondaryActionIcon(
                systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isExpanded ? "Collapse Editor" : "Expand Editor")
        .accessibilityIdentifier("edit-snip-expand")
    }

    private var cancelButton: some View {
        Button {
            if draft.isStaging {
                draft.stopImport()
            } else if draft.hasChanges {
                confirmsDiscard = true
            } else {
                discard()
            }
        } label: {
            EditorSecondaryActionIcon(systemName: "xmark")
        }
        .buttonStyle(.plain)
        .disabled(!draft.canDismiss && !draft.isStaging)
        .confirmationDialog("Discard changes?", isPresented: $confirmsDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive, action: discard)
            Button("Keep Editing", role: .cancel) {}
        }
        .accessibilityLabel(draft.isStaging ? "Stop Import" : "Cancel Editing")
        .accessibilityIdentifier(draft.isStaging ? "cancel-attachment-import" : "edit-snip-cancel")
    }

    private func discard() {
        isFocused = false
        model.cancelInlineSnipEdit()
    }

    private var saveButton: some View {
        let colors = appearance.sendColors(in: colorScheme, chrome: .glass)
        let isEnabled = draft.canSave
        return Button {
            Task { @MainActor in
                if await draft.save(using: model) {
                    isFocused = false
                    model.finishInlineSnipEdit(draft)
                }
            }
        } label: {
            Group {
                if draft.isSaving {
                    ProgressView()
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: iconLength, weight: .semibold))
                }
            }
            .frame(width: saveSize.width, height: saveSize.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isEnabled ? colors.label : SnipSnapTheme.disabledActionGlassLabel)
        .glassEffect(
            .regular.tint(isEnabled ? colors.tint : SnipSnapTheme.disabledActionGlassTint),
            in: Capsule()
        )
        .frame(height: controlLength)
        .disabled(!isEnabled)
        .accessibilityLabel(draft.isSaving ? "Saving…" : "Save")
        .accessibilityIdentifier("edit-snip-save")
    }
}

/// Gives a scroll view its content's height, up to `maximum`.
private struct CappedHeight: Layout {
    let maximum: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let size = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: min(size.height, maximum ?? .infinity))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

enum ListEditorPresentation {
    static func animation(reduceMotion: Bool, isPresented: Bool) -> Animation {
        reduceMotion
            ? .easeOut(duration: 0.12)
            : .spring(duration: isPresented ? 0.3 : 0.22, bounce: 0)
    }
}

struct ListEditorRecession: ViewModifier {
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .opacity(isActive ? (contrast == .increased ? 0.7 : 0.4) : 1)
            .animation(
                ListEditorPresentation.animation(reduceMotion: reduceMotion, isPresented: isActive),
                value: isActive
            )
    }
}

private struct EditorSecondaryActionIcon: View {
    let systemName: String
    @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = 28
    @ScaledMetric(relativeTo: .body) private var symbolSize: CGFloat = 14

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: symbolSize, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: diameter, height: diameter)
            .background(SnipSnapTheme.compactActionFill, in: Circle())
            .overlay { Circle().strokeBorder(Color(uiColor: .separator), lineWidth: 0.5) }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}

extension View {
    @ViewBuilder
    func listEditorBar<Bar: View>(edge: VerticalEdge, @ViewBuilder content: () -> Bar) -> some View {
        if #available(iOS 27, *) {
            safeAreaBar(edge: edge, spacing: 0, content: content)
        } else {
            // On iOS 26.5, switching to Icon can leave keyboard focus in the list name.
            safeAreaInset(edge: edge, spacing: 0, content: content)
        }
    }
}

struct InlineListEditor: View {
    let model: IOSAppModel
    let list: SnipList
    let cancelNewList: (UUID) async -> Bool
    @Bindable private var draft: InlineListDraft
    @State private var didReceiveInitialFocus = false
    @FocusState private var focusedField: ListAppearanceField?
    @ScaledMetric(relativeTo: .body) private var actionSymbolSize: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var actionLabelSize: CGFloat = 20
    @Environment(\.self) private var environment
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled

    init(model: IOSAppModel, list: SnipList, cancelNewList: @escaping (UUID) async -> Bool) {
        self.model = model
        self.list = list
        self.cancelNewList = cancelNewList
        draft = model.listDraft(for: list)
    }

    var body: some View {
        VStack(spacing: 0) {
            if verticalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize {
                ScrollView {
                    VStack(spacing: 0) {
                        editorHeader
                        switch draft.appearanceTab {
                        case .icon:
                            CompactListIconSearch(query: $draft.iconQuery, focus: $focusedField)
                                .zIndex(1)
                            ListIconGrid(selection: $draft.systemImage, query: draft.iconQuery)
                                .padding(.horizontal, SnipSnapSpacing.paneContentInset)
                        case .color:
                            SnipListColorPicker(selection: $draft.color, automatic: SnipList.automaticColor(for: list.id), showsTitle: false)
                                .padding(SnipSnapSpacing.paneContentInset)
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("list-icon-results")
                .scrollDismissesKeyboard(.interactively)
                .scrollBounceBehavior(.basedOnSize)
            } else {
                editorHeader
                    .fixedSize(horizontal: false, vertical: true)
                appearancePicker
            }
        }
        .listEditorBar(edge: .bottom) { editorFooter }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .disabled(draft.isSaving)
        .background {
            let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
            if reduceTransparency || contrast == .increased {
                shape.fill(Color(uiColor: .secondarySystemBackground))
                    .overlay { shape.strokeBorder(SnipSnapTheme.emphasizedGlassEdge) }
            } else {
                GlassEffectContainer {
                    Color.clear
                        .glassEffect(.regular.tint(SnipSnapTheme.listEditorGlassTint), in: shape)
                }
            }
        }
        .padding(.horizontal, SnipSnapSpacing.relatedContent)
        .padding(.top, SnipSnapSpacing.relatedContent)
        .padding(.bottom, SnipSnapSpacing.relatedContent)
        .task(id: isEnabled) {
            guard isEnabled, !didReceiveInitialFocus,
                  model.newListID == list.id, !model.isSearchPresented else { return }
            focusedField = .name
        }
        .onChange(of: focusedField) { _, new in
            // Page entrance can disable the field before a request takes effect.
            if new != nil { didReceiveInitialFocus = true }
        }
        .onChange(of: model.isSearchPresented) { _, presented in
            if presented {
                focusedField = nil
            }
        }
    }

    private var appearancePicker: some View {
        Group {
            switch draft.appearanceTab {
            case .icon:
                InlineListIconPicker(selection: $draft.systemImage, query: $draft.iconQuery, searchFocus: $focusedField)
            case .color:
                ScrollView {
                    SnipListColorPicker(selection: $draft.color, automatic: SnipList.automaticColor(for: list.id), showsTitle: false)
                        .padding(.vertical, SnipSnapSpacing.relatedContent)
                }
                .scrollBounceBehavior(.basedOnSize)
                .padding(.horizontal, SnipSnapSpacing.paneContentInset)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var appearanceSelection: Binding<InlineListDraft.AppearanceTab> {
        Binding(get: { draft.appearanceTab }, set: { tab in
            let keepsKeyboard = focusedField != nil
            draft.appearanceTab = tab
            if keepsKeyboard {
                focusedField = tab == .color ? .name : .iconSearch
            }
        })
    }

    /// The list as it will look once saved.
    private var draftPreview: SnipList {
        var preview = list
        if !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { preview.name = draft.name }
        preview.systemImage = draft.systemImage
        preview.color = draft.color
        return preview
    }

    private var editorHeader: some View {
        VStack(alignment: .leading, spacing: SnipSnapSpacing.relatedContent) {
            HStack(spacing: 12) {
                SnipListMarkView(list: draftPreview, diameter: 40)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .frame(width: 44, height: 44)
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isImage)
                    .accessibilityLabel(
                        draftPreview.icon.map { "List icon: \(SnipListIconOptions.title(for: $0))" } ?? String(localized: "No icon")
                    )
                    .accessibilityIdentifier("list-icon-preview")

                TextField(list.displayName, text: $draft.name)
                    .appFont(.title, weight: .bold)
                    .foregroundStyle(draftPreview.accent.titleColor)
                    .textFieldStyle(.plain)
                    .lineLimit(1)
                    .textInputAutocapitalization(.words)
                    .focused($focusedField, equals: .name)
                    .submitLabel(.done)
                    .onSubmit { Task { await save() } }
                    .accessibilityLabel("List name")
                    .accessibilityIdentifier("list-name")

            }
            IOSInlineFailureView(model: model, operations: ["list."])
            Picker("List appearance", selection: appearanceSelection) {
                Text("Icon").tag(InlineListDraft.AppearanceTab.icon)
                Text("Color").tag(InlineListDraft.AppearanceTab.color)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("list-appearance-picker")
        }
        .padding(SnipSnapSpacing.paneContentInset)
    }

    private var editorFooter: some View {
        HStack(spacing: SnipSnapSpacing.relatedContent) {
            Button(role: .cancel) {
                if model.newListID == list.id {
                    Task { await cancelNewList() }
                } else {
                    focusedField = nil
                    model.finishListEditing(id: list.id)
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: actionSymbolSize, weight: .medium))
                    .frame(width: actionLabelSize, height: actionLabelSize)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel(model.newListID == list.id ? "Cancel new list" : "Cancel list editing")
            .accessibilityIdentifier(model.newListID == list.id ? "cancel-new-list" : "cancel-list-editing")

            Button {
                Task { await save() }
            } label: {
                Group {
                    if draft.isSaving {
                        ProgressView()
                            .tint(draftPreview.accent.filledControlLabel(in: environment))
                    } else {
                        Image(systemName: "checkmark")
                            .font(.system(size: actionSymbolSize, weight: .semibold))
                    }
                }
                .frame(width: actionLabelSize, height: actionLabelSize)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .tint(draftPreview.accent.controlTint)
            .foregroundStyle(draftPreview.accent.filledControlLabel(in: environment))
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel(draft.isSaving ? "Saving…" : model.newListID == list.id ? "Create list" : "Save list")
            .accessibilityIdentifier("save-list")
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, SnipSnapSpacing.paneContentInset)
        .padding(.vertical, SnipSnapSpacing.relatedContent)
    }

    private func save() async {
        if await model.saveListDraft(id: list.id) {
            focusedField = nil
        }
    }

    private func cancelNewList() async {
        _ = await cancelNewList(list.id)
    }

}

private struct CompactListIconSearch: View {
    @Binding var query: String
    let focus: FocusState<ListAppearanceField?>.Binding
    @State private var pinOffset: CGFloat = 0

    var body: some View {
        // Keep the text field mounted while the keyboard shrinks the scroll viewport.
        VStack(spacing: 0) {
            ListIconSearchField(query: $query, focus: focus, usesGlassBackground: true)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, SnipSnapSpacing.paneContentInset)
                .padding(.bottom, SnipSnapSpacing.relatedContent)
                .offset(y: pinOffset)
        }
        .onGeometryChange(for: CGFloat.self) { geometry in
            max(0, -geometry.frame(in: .scrollView(axis: .vertical)).minY)
        } action: { offset in
            pinOffset = offset
        }
    }
}

struct IOSInlineFailureView: View {
    let model: IOSAppModel
    let operations: [String]
    var includesProtectedUndoFailure = false

    var body: some View {
        if let failure = model.inlineFailure,
           failure.surface == .inline || includesProtectedUndoFailure,
           operations.contains(where: { failure.operation.hasPrefix($0) }) {
            VStack(alignment: .leading, spacing: 6) {
                Label(failure.message, systemImage: "exclamationmark.triangle")
                    .appFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Details") { model.showErrorDetails(failure) }
                    Button("Dismiss") { model.dismissError() }
                }
                .appFont(.subheadline)
            }
            .accessibilityIdentifier("inline-operation-error")
        }
    }
}
