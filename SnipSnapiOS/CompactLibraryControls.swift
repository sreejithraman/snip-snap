import Observation
import PhotosUI
import QuickLook
import SnipSnapCore
import SwiftUI
import UniformTypeIdentifiers
import UIKit

enum CompactControlMetrics {
    static let minimumInteractiveLength: CGFloat = 44
}

private struct CompactGlassCircleButton<Label: View>: View {
    let length: CGFloat
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: action) {
            label()
                .frame(width: length, height: length)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
    }
}

private struct SendDestinationRequest {
    let sourceID: UUID
    let libraryRevision: UUID
}

/// The draft the mounted composer shows, and the list it belongs to.
private struct ShownDraft {
    var listID: UUID?
    var draft = ComposerDraft()
}

struct CompactLibraryControls: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.prefersSideButtons) private var prefersSideButtons
    let model: IOSAppModel
    let clipboard: IOSClipboardModel
    let storage: CompactComposerStorage
    let showsListTabs: Bool
    let isSelecting: Bool
    @Binding var motion: ListPageMotion
    let pageFrame: ListPageFrame?
    let pageWidth: CGFloat
    /// Where the page's content starts below its navigation bar, in global coordinates.
    let contentTop: () -> CGFloat?
    let deleteList: (UUID) async -> Void
    let createList: (LibraryPage, [LibraryPage]) async -> Void
    @Namespace private var composerGlass
    @Binding var sheet: AppSheet?

    @State private var sendDestination: SendDestinationRequest?
    @State private var shownDraft = ShownDraft()
    @State private var toolbarWidth: CGFloat = 320
    @State private var composerBottom: CGFloat?
    @State private var composerHeights: [LibraryPage: CGFloat] = [:]
    @State private var composerFieldID = UUID()
    @Binding private var isComposerFocused: Bool
    @ScaledMetric(relativeTo: .body) private var scaledControlLength =
        CompactControlMetrics.minimumInteractiveLength
    @ScaledMetric(relativeTo: .body) private var sendIconLength: CGFloat = 16

    private var controlLength: CGFloat {
        max(CompactControlMetrics.minimumInteractiveLength, scaledControlLength)
    }

    private var sendSize: CGSize {
        let height = controlLength - 12
        return CGSize(width: height + sendIconLength, height: height)
    }

    init(
        model: IOSAppModel,
        clipboard: IOSClipboardModel,
        storage: CompactComposerStorage,
        isComposerFocused: Binding<Bool>,
        showsListTabs: Bool = true,
        isSelecting: Bool = false,
        sheet: Binding<AppSheet?>,
        motion: Binding<ListPageMotion> = .constant(ListPageMotion()),
        pageFrame: ListPageFrame? = nil,
        pageWidth: CGFloat = 0,
        contentTop: @escaping () -> CGFloat?,
        deleteList: @escaping (UUID) async -> Void,
        createList: @escaping (LibraryPage, [LibraryPage]) async -> Void
    ) {
        self.model = model
        self.clipboard = clipboard
        self.storage = storage
        self.showsListTabs = showsListTabs
        self.isSelecting = isSelecting
        _motion = motion
        self.pageFrame = pageFrame
        self.pageWidth = pageWidth
        self.contentTop = contentTop
        self.deleteList = deleteList
        self.createList = createList
        _isComposerFocused = isComposerFocused
        _sheet = sheet
    }

    private var previewURL: URL? { storage.attachmentPreview?.url }

    /// The keyboard yields to a presented picker or preview, and focus returns when it closes. Layout
    /// keeps following `isComposerFocused`, so nothing under the presentation changes or flickers.
    /// A resign caused by the presentation must not clear the user's focus.
    private var composerKeyboardFocus: Binding<Bool> {
        keyboardFocus(yieldingWhile: { storage.isPresentingAttachment })
    }

    private func keyboardFocus(yieldingWhile isPresenting: @escaping () -> Bool) -> Binding<Bool> {
        Binding(
            get: { isComposerFocused && !isPresenting() },
            set: { focused in
                guard !isPresenting() else { return }
                isComposerFocused = focused
            }
        )
    }
    private var isClipboardSelected: Bool { model.selectedPage == .clipboard }

    private var showsComposerPages: Bool {
        !model.isSearchPresented && !isSelecting && !showsListEditor
    }

    private var showsComposer: Bool { showsComposerPages && !isClipboardSelected }

    private var showsListEditor: Bool {
        !isClipboardSelected && !model.isSearchPresented
            && model.editingListID == model.lastSelectedListID
    }

    /// The editing composer shows its own composer and attachment failures.
    private var composerFailureOperations: [String] {
        let shared = ["snip.add", "snip.paste_save", "list.create"]
        return editDraft(for: model.lastSelectedListID) == nil ? shared + ["composer.", "attachment.import_"] : shared
    }

    private var showsNavigation: Bool {
        !model.isSearchPresented && !showsListEditor && !isComposerFocused
    }

    var body: some View {
        VStack(spacing: SnipSnapSpacing.relatedContent) {
            if showsComposer {
                IOSInlineFailureView(model: model, operations: composerFailureOperations)
            }
            if showsComposerPages {
                GlassEffectContainer(spacing: SnipSnapSpacing.relatedContent) {
                    composerPages
                }
            }

            if showsListTabs && showsNavigation {
                navigationControls
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, SnipSnapSpacing.cardContentInset)
        .padding(.top, showsListEditor ? 0 : SnipSnapSpacing.relatedContent)
        // At rest the controls sit on the safe area; above the keyboard they need a gap.
        .padding(.bottom, isComposerFocused ? SnipSnapSpacing.relatedContent : 0)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { toolbarWidth = $0 }
        .toolbar {
            if prefersSideButtons {
                ToolbarSpacer(.flexible, placement: .bottomBar)
                    .sideButton()
                if !model.isSearchPresented {
                    ToolbarItem(placement: .bottomBar) {
                        Button(pasteLabel, systemImage: "doc.on.clipboard", action: paste)
                            .disabled(isToolbarPasteDisabled)
                            .accessibilityIdentifier("paste-to-clipboard")
                    }
                    .sideButton()
                }
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                    .sideButton()
            } else if !showsListTabs {
                let placesSearchInTopBar = UIDevice.current.userInterfaceIdiom == .phone
                if !model.isSearchPresented {
                    // Paste draws its own glass circle because the system folds the Search item into
                    // the shared background of the item before it. Placing Search explicitly instead
                    // turns it into a full search field on iPad.
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                    ToolbarItem(placement: .topBarTrailing) {
                        CompactGlassCircleButton(length: Self.toolbarCircleLength, action: paste) {
                            Image(systemName: "doc.on.clipboard")
                                .font(.system(size: 18))
                                .imageScale(.medium)
                        }
                        .disabled(isToolbarPasteDisabled)
                        .accessibilityLabel(pasteLabel)
                        .accessibilityShowsLargeContentViewer {
                            Label(pasteLabel, systemImage: "doc.on.clipboard")
                        }
                        .accessibilityIdentifier("paste-to-clipboard")
                    }
                    .sharedBackgroundVisibility(.hidden)
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }
                if placesSearchInTopBar {
                    DefaultToolbarItem(kind: .search, placement: .topBarTrailing)
                }
            }
        }
        .onAppear {
            shownDraft.listID = model.lastSelectedListID
            shownDraft.draft = storage.draftStore.draft(for: model.lastSelectedListID)
        }
        .onChange(of: model.lastSelectedListID) { _, listID in
            sendDestination = nil
            replaceComposerField()
            shownDraft = ShownDraft(listID: listID, draft: storage.draftStore.draft(for: listID))
        }
        .onChange(of: model.libraryRevision) { _, _ in sendDestination = nil }
        .onChange(of: model.lists.map(\.id)) { _, listIDs in storage.stopImport(unlessListIn: listIDs) }
        .onChange(of: model.snipEditorFocusRequest) {
            sendDestination = nil
            replaceComposerField()
            // List changes from search also clear focus during this update; take it afterwards.
            Task { @MainActor in
                await Task.yield()
                guard model.snipEditorDraft != nil, showsComposer else { return }
                isComposerFocused = true
            }
        }
        .onChange(of: model.snipEditorDraft == nil) { _, ended in
            if ended { isComposerFocused = false }
        }
        .onChange(of: showsComposer) { _, visible in
            if !visible { isComposerFocused = false; sendDestination = nil }
        }
        .onChange(of: previewURL) { _, url in
            if url != nil { sendDestination = nil }
        }
        .onChange(of: model.isManagingLists) { _, presented in
            if presented { isComposerFocused = false; sendDestination = nil }
        }
        .onChange(of: sheet) { _, sheet in
            if sheet != nil { sendDestination = nil }
        }
        .onChange(of: storage.draftRevision) { _, _ in
            let listID = model.lastSelectedListID
            guard shownDraft.listID == listID else { return }
            shownDraft.draft = storage.draftStore.draft(for: listID)
        }
        .onDisappear {
            sendDestination = nil
            storage.draftStore.flushText()
        }
    }

    // Matches the system's glass circles in the navigation bar.
    private static let toolbarCircleLength: CGFloat = 44

    // Matches compact, which hides Paste while typing.
    private var isToolbarPasteDisabled: Bool { isPasteDisabled || isComposerFocused }

    private var navigationWidth: CGFloat { max(0, toolbarWidth - 32) }

    private var navigationControlLength: CGFloat {
        // Let icon buttons grow into the margins without shrinking tab labels.
        max(48, min(controlLength, (navigationWidth - listToolbarWidth) / 2 - 8))
    }

    private var listToolbarWidth: CGFloat {
        // Reserve the same space on both sides for Paste and Search.
        max(120, min(256, toolbarWidth - 168))
    }

    private var navigationControls: some View {
        let length = navigationControlLength
        let progress = min(1, motion.dragDistance / length)
        let selectorWidth = listToolbarWidth + (navigationWidth - listToolbarWidth) * progress
        let direction: CGFloat = layoutDirection == .rightToLeft ? -1 : 1
        let travel = reduceMotion ? 0 : (length + 24) * progress * direction

        return ZStack {
            ListSelector(
                model: model,
                controlLength: length,
                pageWidth: pageWidth,
                sheet: $sheet,
                deleteList: deleteList,
                createList: createList,
                labelViewport: listToolbarWidth,
                motion: $motion,
                pageFrame: frame
            )
            .frame(width: selectorWidth, height: length + 8)

            HStack {
                pasteButton
                    .offset(x: -travel)
                    .allowsHitTesting(!frame.isMoving)
                    .accessibilityHidden(frame.isMoving)

                Spacer(minLength: 0)

                CompactGlassCircleButton(length: length) {
                    model.isSearchPresented = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: length * 22 / 48, weight: .medium))
                }
                .accessibilityLabel("Search")
                .offset(x: travel)
                .allowsHitTesting(!frame.isMoving)
                .accessibilityHidden(frame.isMoving)
            }
            .opacity(1 - progress)
        }
        .frame(width: navigationWidth, height: length + 8)
        .animation(motion.isDragging || reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.12), value: motion.dragDistance)
    }

    private var pasteButton: some View {
        CompactGlassCircleButton(length: navigationControlLength, action: paste) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: navigationControlLength * 20 / 48, weight: .medium))
        }
        .disabled(isPasteDisabled)
        .accessibilityLabel(pasteLabel)
        .accessibilityIdentifier("paste-to-clipboard")
        .glassEffectID("paste", in: composerGlass)
        .glassEffectTransition(.materialize)
    }

    private var pasteLabel: String { isClipboardSelected ? "Paste" : "Paste and Save" }

    private var isPasteDisabled: Bool {
        isClipboardSelected
            ? clipboard.isPasting
            : !showsComposer || storage.pendingSnips.isPasting
    }

    private func paste() {
        guard !frame.isMoving else { return }
        if isClipboardSelected {
            let providers = UIPasteboard.general.itemProviders
            Task { await clipboard.capture(providers) }
        } else {
            pasteAndSave()
        }
    }

    /// Starts reading the clipboard during the tap, so its row shows at once.
    private func pasteAndSave() {
        guard showsComposer, !storage.pendingSnips.isPasting else { return }
        model.haptics.invalidatePendingFeedback()
        let listID = model.lastSelectedListID
        Task.immediate { @MainActor in await storage.pasteAndSave(to: listID, model: model) }
    }

    private var frame: ListPageFrame {
        pageFrame ?? ListPageFrame(
            pages: [model.selectedPage], position: 0,
            retainedPages: [model.selectedPage], isMoving: false
        )
    }

    private var visibleComposerPages: [LibraryPage] {
        guard showsComposerPages else { return [] }
        return frame.retainedPages.filter { if case .list = $0 { true } else { false } }
    }

    private var composerHeight: CGFloat {
        guard showsComposerPages else { return 0 }
        // Interpolate the occupied height as Clipboard (which has no composer)
        // enters, keeping the last frame identical to the resting layout.
        return frame.retainedPages.reduce(0) { result, page in
            guard case .list = page else { return result }
            let weight = frame.weight(for: page)
            return result + weight * (composerHeights[page] ?? controlLength)
        }
    }

    /// The composer's bottom stays put as it grows, so the space above it reaches up to the page's content.
    private var composerAvailableHeight: CGFloat? {
        guard let contentTop = contentTop(), let composerBottom else { return nil }
        return composerBottom - contentTop - Self.contentClearance
    }

    /// A tall composer stops this far below the navigation bar.
    private static let contentClearance: CGFloat = 18

    private var composerPages: some View {
        ZStack(alignment: .bottom) {
            ForEach(visibleComposerPages, id: \.self) { page in
                if case .list(let id) = page,
                   let list = model.lists.first(where: { $0.id == id }) {
                    let isPreview = page != model.selectedPage
                    Group {
                        if !isPreview, let editDraft = editDraft(for: id) {
                            SnipEditComposer(
                                draft: editDraft,
                                model: model,
                                isFocused: editKeyboardFocus(for: editDraft),
                                controlLength: controlLength,
                                saveSize: sendSize,
                                iconLength: sendIconLength,
                                availableHeight: composerAvailableHeight
                            )
                            .id(ObjectIdentifier(editDraft))
                        } else {
                            composer(
                                for: list,
                                draft: draft(for: id),
                                isPreview: isPreview
                            )
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(ListEditorRecession(isActive: model.editingListID == id && !isComposerFocused))
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeights[page] = $0 }
                    .offset(x: frame.offset(
                        for: page, width: pageWidth > 0 ? pageWidth : toolbarWidth,
                        layoutDirection: layoutDirection, reduceMotion: reduceMotion
                    ))
                    .opacity(frame.opacity(for: page, reduceMotion: reduceMotion))
                    .accessibilityHidden(isPreview || frame.isMoving)
                    .allowsHitTesting(!isPreview && !frame.isMoving)
                }
            }
        }
        .frame(height: composerHeight, alignment: .bottom)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { composerBottom = $0 }
    }

    /// Tells the composer why Add and Send wait, when the wait isn't its own import.
    private func busyNotice(for list: SnipList) -> CompactComposerBusyNotice? {
        guard let pendingImport = storage.pendingImport, pendingImport.listID != list.id else { return nil }
        // A stopped Files import ends only once its current copy does.
        guard let importList = model.lists.first(where: { $0.id == pendingImport.listID }) else {
            return CompactComposerBusyNotice(message: Text("Stopping an import…"), identifier: "composer-stopping-import")
        }
        let message = pendingImport.attachments.progress.count == 1
            ? Text("Adding an attachment to \(importList.displayName)…")
            : Text("Adding attachments to \(importList.displayName)…")
        return CompactComposerBusyNotice(message: message, identifier: "composer-import-elsewhere")
    }

    private func composer(for list: SnipList, draft: ComposerDraft, isPreview: Bool) -> some View {
        HStack(alignment: .bottom, spacing: SnipSnapSpacing.relatedContent) {
            AttachmentSourceMenu(choose: { source in
                guard !isPreview else { return }
                model.haptics.invalidatePendingFeedback()
                storage.presentAttachmentPicker(ComposerAttachmentPickerRequest(
                    source: source, listID: model.lastSelectedListID
                ))
            }) {
                Image(systemName: "plus")
                    .appFont(.title3, weight: .medium)
                    .frame(width: controlLength, height: controlLength)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Circle())
            .disabled(storage.isStaging)
            .accessibilityLabel("Add Attachments")
            .modifier(ComposerAccessibility(isPreview: isPreview, identifier: "composer-add-attachments"))
            .modifier(ComposerGlassID(isPreview: isPreview, id: "attachments", namespace: composerGlass))

            GlassEffectContainer {
                VStack(spacing: SnipSnapSpacing.relatedContent) {
                    if let notice = busyNotice(for: list) {
                        notice
                            .padding(.horizontal, SnipSnapSpacing.cardContentInset)
                            .padding(.top, 10)
                    }

                    let pending = storage.pendingAttachments(for: list.id)
                    if !draft.attachments.isEmpty || pending != nil {
                        attachmentStrip(for: draft, pending: pending, isPreview: isPreview)
                            .padding(.horizontal, SnipSnapSpacing.cardContentInset)
                            .padding(.top, 10)
                    }

                    HStack(alignment: .bottom, spacing: SnipSnapSpacing.relatedContent) {
                        ComposerTextInput(
                            prompt: "Add to \(list.displayName)…",
                            text: isPreview ? .constant(draft.text) : composerText(for: list.id),
                            isFocused: isPreview ? .constant(false) : composerKeyboardFocus,
                            isEnabled: !isPreview,
                            isPasteEnabled: !storage.isStaging,
                            isTextInputEnabled: !storage.isStagingPaste,
                            onPasteAttachments: { providers, selection in
                                if !isPreview {
                                    storage.stagePastedAttachments(providers, at: selection, to: list.id, model: model)
                                }
                            }
                        )
                            .padding(SnipSnapSpacing.relatedContent)
                            .frame(minHeight: controlLength, alignment: .center)
                            .modifier(ComposerAccessibility(isPreview: isPreview, identifier: "composer-text"))

                        Color.clear
                            .frame(width: sendSize.width, height: controlLength)
                            .allowsHitTesting(false)
                    }
                    .padding(.leading, SnipSnapSpacing.relatedContent / 2)
                    .padding(.trailing, SnipSnapSpacing.relatedContent)
                    // Keep the native field alive when a preview becomes the active page.
                    .id(composerFieldID.uuidString)
                }
                .frame(minHeight: controlLength)
                .glassEffect(
                    .regular,
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(
                            !isPreview && isComposerFocused
                                ? SnipSnapTheme.focusedGlassEdge
                                : SnipSnapTheme.emphasizedGlassEdge,
                            lineWidth: !isPreview && isComposerFocused ? 1 : 0.75
                        )
                }
                .modifier(ComposerGlassID(isPreview: isPreview, id: "input", namespace: composerGlass))
            }
            // Keep Send's glass separate, with its visible capsule inset in the input.
            .overlay(alignment: .bottomTrailing) {
                GlassEffectContainer {
                    let colors = list.accent.sendColors(in: colorScheme, chrome: .glass)
                    AppMorphingSendControl(
                        sourceID: list.id, isEnabled: !isPreview && canSend(draft: draft),
                        usesRootSurface: !frame.isMoving,
                        projectsClosedButton: false,
                        tint: colors.tint, labelColor: colors.label,
                        size: sendSize, minimumHitHeight: controlLength, iconLength: sendIconLength,
                        destinations: model.lists,
                        isPresented: Binding(
                            get: { !isPreview && sendDestination?.sourceID == list.id },
                            set: { sendDestination = $0 ? SendDestinationRequest(
                                sourceID: list.id, libraryRevision: model.libraryRevision
                            ) : nil }
                        ),
                        send: {
                            guard !isPreview else { return }
                            send(from: list.id, to: list.id, expectedLibraryRevision: model.libraryRevision)
                        },
                        choose: { destinationID in
                            guard let request = sendDestination, request.sourceID == list.id else { return }
                            sendDestination = nil
                            send(
                                from: request.sourceID, to: destinationID,
                                expectedLibraryRevision: request.libraryRevision
                            )
                        }
                    )
                    .accessibilityHidden(isPreview)
                    .padding(.trailing, SnipSnapSpacing.relatedContent)
                }
            }
        }
    }

    private func attachmentStrip(
        for draft: ComposerDraft, pending: PendingAttachments?, isPreview: Bool
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(draft.attachments, id: \.self) { url in
                        CompactDraftAttachment(
                            url: url,
                            preview: {
                                guard !isPreview else { return }
                                model.haptics.invalidatePendingFeedback()
                                storage.presentAttachmentPreview(ComposerAttachmentPreviewRequest(
                                    url: url, listID: model.lastSelectedListID
                                ))
                            },
                            remove: {
                                guard !isPreview else { return }
                                removeAttachment(url)
                            }
                        )
                    }
                    if let pending {
                        HStack(spacing: 8) {
                            ForEach(pending.progress.indices, id: \.self) { index in
                                CompactPendingAttachment(progress: pending.progress[index]) {
                                    guard !isPreview else { return }
                                    model.haptics.invalidatePendingFeedback()
                                    storage.stopStaging()
                                }
                            }
                        }
                        .modifier(RevealPendingAttachments(proxy: proxy))
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    /// The composer edits a saved snip on that snip's list. Other lists keep their new-snip drafts.
    private func editDraft(for listID: UUID) -> SnipEditorDraft? {
        guard let draft = model.snipEditorDraft else { return nil }
        let snipListID = model.snips.first(where: { $0.id == draft.original.id })?.listID ?? draft.original.listID
        return snipListID == listID ? draft : nil
    }

    /// Like the new-snip field, the edit field yields the keyboard to its pickers and previews.
    private func editKeyboardFocus(for draft: SnipEditorDraft) -> Binding<Bool> {
        keyboardFocus(yieldingWhile: { draft.presentedPicker != nil || draft.previewURL != nil })
    }

    private func draft(for listID: UUID) -> ComposerDraft {
        if shownDraft.listID == listID { return shownDraft.draft }
        return storage.draftStore.draft(for: listID)
    }

    private func composerText(for listID: UUID) -> Binding<String> {
        let fieldID = composerFieldID
        return Binding(
            get: { draft(for: listID).text },
            set: { value in
                guard fieldID == composerFieldID, listID == model.lastSelectedListID,
                      shownDraft.listID == listID else { return }
                model.haptics.invalidatePendingFeedback()
                if let pasted = LargePastedText.largeInsertion(from: shownDraft.draft.text, to: value) {
                    stagePastedText(pasted)
                    return
                }
                shownDraft.draft.text = value
                storage.draftStore.setText(value, for: listID)
            }
        )
    }

    /// A new field identity ends editing in the old field; keep the keyboard decision explicit.
    private func replaceComposerField() {
        composerFieldID = UUID()
        isComposerFocused = false
    }

    private func canSend(draft: ComposerDraft) -> Bool {
        AttachmentDraftLifecycle.allowsSaving(
            isSaving: false,
            isStaging: storage.isStaging,
            isImporting: storage.attachmentPicker?.source == .files,
            isPickingMedia: storage.attachmentPicker.map { $0.source != .files } ?? false,
            isPreviewing: previewURL != nil
        )
            && (!draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !draft.attachments.isEmpty)
    }

    /// The draft leaves the composer during the tap and shows as a pending snip until it saves.
    private func send(from sourceID: UUID, to destinationID: UUID, expectedLibraryRevision: UUID) {
        guard expectedLibraryRevision == model.libraryRevision,
              !frame.isMoving, sourceID == model.lastSelectedListID,
              model.lists.contains(where: { $0.id == destinationID }),
              canSend(draft: draft(for: sourceID)) else { return }
        replaceComposerField()
        Task.immediate { @MainActor in await storage.send(sourceID, to: destinationID, model: model) }
        shownDraft.draft = storage.draftStore.draft(for: sourceID)
    }

    private func stagePastedText(_ text: String) {
        guard !storage.isStaging else { return }
        let listID = model.lastSelectedListID
        storage.stage {
            var unclaimedURL: URL?
            defer { if let unclaimedURL { try? FileManager.default.removeItem(at: unclaimedURL) } }
            do {
                let url = try LargePastedText.write(text, to: storage.stagingDirectory)
                unclaimedURL = url
                guard model.lists.contains(where: { $0.id == listID }) else { return }
                storage.addStagedAttachments([url], to: listID)
                unclaimedURL = nil
            } catch {
                model.presentError(
                    String(localized: "Couldn’t prepare pasted text. Try again."),
                    operation: "composer.paste_stage",
                    diagnosticCode: diagnosticErrorCode(error)
                )
            }
        }
    }

    private func removeAttachment(_ url: URL) {
        model.haptics.invalidatePendingFeedback()
        storage.draftStore.remove(url, from: model.lastSelectedListID)
        shownDraft.draft = storage.draftStore.draft(for: model.lastSelectedListID)
    }

}

private struct ComposerAccessibility: ViewModifier {
    let isPreview: Bool
    let identifier: String

    func body(content: Content) -> some View {
        content
            .accessibilityIdentifier(isPreview ? "" : identifier)
            .accessibilityHidden(isPreview)
    }
}

private struct ComposerGlassID: ViewModifier {
    let isPreview: Bool
    let id: String
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        content
            .glassEffectID(isPreview ? nil : id, in: namespace)
            .glassEffectTransition(.materialize)
    }
}

@MainActor
@Observable
final class CompactComposerStorage {
    private enum Staging {
        case idle
        case active(session: UUID, task: Task<Void, Never>, blocksTyping: Bool, pending: PendingDraftAttachments?)
    }

    /// Staging that adds attachments to a list's draft shows them as pending thumbnails in that list's composer.
    private struct PendingDraftAttachments {
        let listID: UUID
        let attachments: PendingAttachments
    }

    /// The picker and preview share one modal slot.
    private enum AttachmentPresentation: Equatable {
        case idle
        case picker(ComposerAttachmentPickerRequest)
        case preview(ComposerAttachmentPreviewRequest)
    }

    let draftStore: ComposerDraftStore
    let stagingDirectory: URL
    /// Snips the composer sent, or Paste and Save made, until the library saves them.
    let pendingSnips: PendingSnipSaves
    @ObservationIgnored private let mediaStager: AttachmentMediaStage
    /// Staging outlives a composer that a size-class change replaces, such as opening an iPhone Duo.
    private var staging = Staging.idle
    /// The root presents the picker and preview, so a fold that replaces the composer leaves Files,
    /// Photos, or a preview open.
    private var attachmentPresentation = AttachmentPresentation.idle
    /// Changes when storage changes a draft outside the mounted composer, so the composer reloads it.
    private(set) var draftRevision = 0

    var stagingTask: Task<Void, Never>? {
        if case .active(_, let task, _, _) = staging { task } else { nil }
    }

    var isStaging: Bool { stagingTask != nil }

    /// Pasted attachments rewrite the draft's text when they finish, so typing waits for them.
    var isStagingPaste: Bool {
        if case .active(_, _, let blocksTyping, _) = staging { blocksTyping } else { false }
    }

    /// The list the running staging adds attachments to, and their pending thumbnails.
    var pendingImport: (listID: UUID, attachments: PendingAttachments)? {
        guard case .active(_, _, _, let pending?) = staging else { return nil }
        return (pending.listID, pending.attachments)
    }

    func pendingAttachments(for listID: UUID) -> PendingAttachments? {
        guard let pendingImport, pendingImport.listID == listID else { return nil }
        return pendingImport.attachments
    }

    var attachmentPicker: ComposerAttachmentPickerRequest? {
        if case .picker(let request) = attachmentPresentation { request } else { nil }
    }

    var attachmentPreview: ComposerAttachmentPreviewRequest? {
        if case .preview(let request) = attachmentPresentation { request } else { nil }
    }

    var isPresentingAttachment: Bool { attachmentPresentation != .idle }

    /// Every storage in this process stages here, so a launch can remove what earlier processes staged.
    static let processStagingRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnipSnapCompactDrafts", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    init(
        defaults: UserDefaults = .standard,
        pendingDirectory: URL = PendingSnipSaves.defaultDirectory,
        mediaStager: @escaping AttachmentMediaStage = AttachmentMediaStager.stage(_:in:reportingTo:)
    ) {
        let stagingDirectory = Self.processStagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let textDefaultsKey: String
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if environment["SNIP_SNAP_UI_TESTING"] == "1",
           let storeName = environment["SNIP_SNAP_UI_TEST_STORE"]
        {
            textDefaultsKey = "snipsnap.ios.composer.text.v1.ui-test.\(storeName)"
        } else {
            textDefaultsKey = "snipsnap.ios.composer.text.v1"
        }
#else
        textDefaultsKey = "snipsnap.ios.composer.text.v1"
#endif
        self.stagingDirectory = stagingDirectory
        pendingSnips = PendingSnipSaves(directory: pendingDirectory)
        self.mediaStager = mediaStager
        draftStore = ComposerDraftStore(
            defaults: defaults,
            textDefaultsKey: textDefaultsKey,
            temporaryRootDirectory: stagingDirectory
        )
    }

    func addStagedAttachments(_ urls: [URL], to listID: UUID) {
        for url in urls {
            draftStore.addTemporary(url, to: listID)
        }
        draftRevision += 1
    }

    /// Runs `work` unless another staging is running. `pending` shows its pending thumbnails in the
    /// list's composer until `work` returns.
    func stage(
        blocksTyping: Bool = false,
        pending: (listID: UUID, attachments: PendingAttachments)? = nil,
        _ work: @escaping @MainActor () async -> Void
    ) {
        guard case .idle = staging else { return }
        let session = UUID()
        // The task runs on the main actor, so it starts only after `staging` is set.
        let task = Task { [self] in
            await work()
            finishStaging(session)
        }
        staging = .active(
            session: session, task: task, blocksTyping: blocksTyping,
            pending: pending.map { PendingDraftAttachments(listID: $0.listID, attachments: $0.attachments) }
        )
    }

    /// Stops the running staging. What it staged is removed, and it adds nothing.
    func stopStaging() {
        stagingTask?.cancel()
    }

    /// An import into a list that no longer exists would add nothing, so it stops instead of holding
    /// every composer busy.
    func stopImport(unlessListIn listIDs: some Sequence<UUID>) {
        guard let listID = pendingImport?.listID, !listIDs.contains(listID) else { return }
        stopStaging()
    }

    /// Stages into the list that opened the picker, which may no longer be the selected one.
    func stagePickedMedia(
        _ result: Result<AttachmentMediaInput, any Error>, to listID: UUID, model: IOSAppModel
    ) {
        dismissAttachmentPicker()
        let input: AttachmentMediaInput
        switch result {
        case .success(let picked):
            input = picked
        case .failure(let error):
            let nsError = error as NSError
            if nsError.domain != NSCocoaErrorDomain || nsError.code != NSUserCancelledError {
                model.presentError(error, operation: "attachment.import_select")
            }
            return
        }
        let pending = PendingAttachments(count: input.itemCount)
        stage(pending: (listID, pending)) { [self] in
            do {
                let stagedFiles = try await mediaStager(input, stagingDirectory, pending)
                guard !Task.isCancelled, model.lists.contains(where: { $0.id == listID }) else {
                    AttachmentDraftStager.clean(stagedFiles)
                    return
                }
                addStagedAttachments(stagedFiles.map(\.url), to: listID)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                model.presentError(error, operation: "attachment.import_stage")
            }
        }
    }

    /// Inserts pasted text at `selection` in the list's draft and adds its attachments, after all of them stage.
    func stagePastedAttachments(
        _ providers: [NSItemProvider], at selection: NSRange, to listID: UUID, model: IOSAppModel
    ) {
        guard !isStaging else { return }
        let body = draftStore.draft(for: listID).text
        let scope = draftStore.scope
        let pending = PendingAttachments(count: providers.filter(ComposerPasteboard.isAttachment).count)
        stage(blocksTyping: true, pending: (listID, pending)) { [self] in
            do {
                let pasted = try await ComposerPasteboard.stage(providers, in: stagingDirectory)
                guard !Task.isCancelled, draftStore.scope == scope,
                      model.lists.contains(where: { $0.id == listID }) else {
                    AttachmentDraftStager.clean(pasted.files)
                    return
                }
                draftStore.setText(pasted.inserting(into: body, at: selection), for: listID)
                addStagedAttachments(pasted.files.map(\.url), to: listID)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                model.presentError(error, operation: "composer.paste_stage")
            }
        }
    }

    /// Hands the list's draft to a pending snip in `destinationID`, which empties the composer at once,
    /// then saves it.
    func send(_ listID: UUID, to destinationID: UUID, model: IOSAppModel) async {
        let snapshot = draftStore.beginSave(listID: listID)
        let requestID: UUID
        do {
            requestID = try pendingSnips.add(
                content: snapshot.draft.text, attachments: snapshot.draft.attachments, to: destinationID
            )
        } catch {
            draftStore.finishSave(snapshot, saved: false)
            model.presentError(error, operation: "snip.add")
            return
        }
        draftStore.finishSave(snapshot, saved: true)
        draftStore.flushText()
        draftRevision += 1
        await pendingSnips.save(requestID, using: model)
    }

    /// Shows a pending snip from the tap while `read` reads the clipboard, then saves what it read. An empty
    /// or unreadable clipboard removes the row and says why.
    func pasteAndSave(
        to listID: UUID,
        model: IOSAppModel,
        read: @MainActor (URL) async throws -> ComposerPastedContent = { root in
            try await ComposerPasteboard.stageForSaving(from: .general, in: root)
        }
    ) async {
        let requestID = pendingSnips.beginPaste(to: listID)
        var stagedFiles: [StagedAttachment] = []
        // Removes the folders the read staged into; their files have moved to the pending snip.
        defer { AttachmentDraftStager.clean(stagedFiles) }
        do {
            let pasted = try await read(stagingDirectory)
            stagedFiles = pasted.files
            try pendingSnips.finishPaste(requestID, content: pasted.text, attachments: pasted.files.map(\.url))
        } catch {
            pendingSnips.cancelPaste(requestID)
            if let failure = error as? ComposerPasteFailure {
                model.presentError(failure.message, operation: "snip.paste_read", diagnosticCode: failure.diagnosticCode)
            } else {
                model.presentError(error, operation: "snip.paste_save")
            }
            return
        }
        await pendingSnips.save(requestID, using: model)
    }

    /// A pasted-attachment staging rewrites its list's text when it finishes, so putting a snip back into
    /// that list waits for it. An edit with changes holds the composer the snip would go to.
    func canRestore(_ snip: PendingSnip, model: IOSAppModel) -> Bool {
        !model.holdsSnipEdit && !(isStagingPaste && pendingImport?.listID == restoreListID(for: snip, model: model))
    }

    /// Puts a failed snip back in the composer of the list that shows it, after that list's draft.
    func restore(_ snip: PendingSnip, model: IOSAppModel) {
        guard canRestore(snip, model: model), model.yieldUnchangedSnipEdit() else { return }
        let listID = restoreListID(for: snip, model: model)
        let taken: (content: String, attachments: [URL], missing: [String])?
        do {
            taken = try pendingSnips.takeBack(snip.requestID, into: stagingDirectory)
        } catch {
            model.presentError(error, operation: "composer.restore_snip")
            return
        }
        guard let taken else { return }
        let text = draftStore.draft(for: listID).text
        if !taken.content.isEmpty {
            draftStore.setText(text.isEmpty ? taken.content : text + "\n\n" + taken.content, for: listID)
        }
        draftStore.flushText()
        addStagedAttachments(taken.attachments, to: listID)
        pendingSnips.discard(snip.requestID)
        if !taken.missing.isEmpty {
            let names = taken.missing.formatted(.list(type: .and))
            model.presentError(
                taken.missing.count == 1
                    ? String(localized: "Couldn’t restore \(names). Add it again.")
                    : String(localized: "Couldn’t restore \(names). Add them again."),
                operation: "composer.restore_snip", diagnosticCode: "snip.attachmentMissing"
            )
        }
    }

    private func restoreListID(for snip: PendingSnip, model: IOSAppModel) -> UUID {
        model.lists.contains(where: { $0.id == snip.listID }) ? snip.listID : SnipList.inboxID
    }

    /// Saves what an earlier launch handed off, and removes what its composers staged.
    func resumePendingSnips(model: IOSAppModel) async {
        let root = Self.processStagingRoot
        let removal = Task.detached { Self.removeStaging(besides: root) }
        await pendingSnips.resume(using: model)
        await removal.value
    }

    nonisolated static func removeStaging(besides root: URL) {
        let fileManager = FileManager.default
        let folders = (try? fileManager.contentsOfDirectory(
            at: root.deletingLastPathComponent(), includingPropertiesForKeys: nil
        )) ?? []
        for folder in folders where folder.lastPathComponent != root.lastPathComponent {
            try? fileManager.removeItem(at: folder)
        }
    }

    func presentAttachmentPicker(_ request: ComposerAttachmentPickerRequest) {
        attachmentPresentation = .picker(request)
    }

    /// With a `source`, closes the picker only if it shows that source, as a presenter's own dismissal does.
    func dismissAttachmentPicker(_ source: AttachmentSource? = nil) {
        guard let picker = attachmentPicker, source == nil || picker.source == source else { return }
        attachmentPresentation = .idle
    }

    func presentAttachmentPreview(_ request: ComposerAttachmentPreviewRequest) {
        attachmentPresentation = .preview(request)
    }

    func pageAttachmentPreview(to url: URL) {
        guard let preview = attachmentPreview else { return }
        attachmentPresentation = .preview(ComposerAttachmentPreviewRequest(url: url, listID: preview.listID))
    }

    func dismissAttachmentPreview() {
        guard attachmentPreview != nil else { return }
        attachmentPresentation = .idle
    }

    /// The root calls this after it swaps its compact and regular trees. The camera can't redraw for the
    /// new size, and on a closed iPhone Duo it can't be cancelled, so it closes. An unconfirmed photo is
    /// discarded; the draft stays.
    func layoutDidSwap() {
        if attachmentPicker?.source == .camera { attachmentPresentation = .idle }
    }

    private func finishStaging(_ session: UUID) {
        guard case .active(let current, _, _, _) = staging, current == session else { return }
        staging = .idle
    }
}

struct ComposerAttachmentPickerRequest: Equatable {
    let source: AttachmentSource
    let listID: UUID
}

struct ComposerAttachmentPreviewRequest: Equatable {
    let url: URL
    let listID: UUID
}

/// Applied beside the root's compact and regular trees, so a fold doesn't dismiss Files, Photos, or a preview.
/// It sits in a sibling background, so the inline editor's Photos picker isn't nested under it. The editor's
/// camera, Files picker, and preview present here too: a fold remounts the editor, and a presentation torn
/// down and presented again mid-fold lays out for the panel the app is leaving or loses its callback.
struct ComposerAttachmentPresentations: ViewModifier {
    let model: IOSAppModel
    let storage: CompactComposerStorage
    @State private var selectedPhotos: [PhotosPickerItem] = []
    /// A picker can deliver its result after its dismissal clears the request.
    @State private var listID: UUID?

    func body(content: Content) -> some View {
        content
            .fileImporter(
                isPresented: isPresenting(.files),
                allowedContentTypes: [.data],
                allowsMultipleSelection: true
            ) { result in
                stage(result.map(AttachmentMediaInput.files))
            }
            .photosPicker(
                isPresented: isPresenting(.photos),
                selection: $selectedPhotos,
                matching: .images,
                preferredItemEncoding: .current
            )
            .onChange(of: selectedPhotos) { _, items in
                guard !items.isEmpty else { return }
                selectedPhotos = []
                stage(.success(.photos(items)))
            }
            .fullScreenCover(isPresented: isPresenting(.camera)) {
                AttachmentCameraPicker { image in
                    if let image {
                        stage(.success(.camera(image)))
                    } else {
                        stage(.failure(CocoaError(.userCancelled)))
                    }
                }
            }
            .onChange(of: storage.attachmentPicker, initial: true) { _, request in
                if let request { listID = request.listID }
            }
            .attachmentPreview(previewURL, in: previewAttachments)
            .background {
                Color.clear.fullScreenCover(isPresented: isPresentingEditorCamera) {
                    if let draft = model.snipEditorDraft {
                        AttachmentCameraPicker { draft.finishCameraCapture($0, using: model) }
                            .id(draft.cameraIdentity)
                    }
                }
            }
            .background {
                Color.clear.fileImporter(
                    isPresented: isPresentingEditorFiles,
                    allowedContentTypes: [.data],
                    allowsMultipleSelection: model.snipEditorDraft?.pickerReplacesAttachment != true
                ) { result in
                    model.snipEditorDraft?.stage(result, using: model)
                }
            }
            .background {
                Color.clear.attachmentPreview(editorPreviewURL, in: editorPreviewAttachments)
            }
    }

    private var isPresentingEditorFiles: Binding<Bool> {
        Binding(
            get: { model.snipEditorDraft?.presentedPicker == .files },
            set: { presented in
                if !presented { model.snipEditorDraft?.dismissAttachmentPicker(.files) }
            }
        )
    }

    private var editorPreviewURL: Binding<URL?> {
        Binding(
            get: { model.snipEditorDraft?.previewURL },
            set: { url in
                if let url {
                    model.snipEditorDraft?.pageAttachmentPreview(to: url)
                } else {
                    model.snipEditorDraft?.dismissAttachmentPreview()
                }
            }
        )
    }

    private var editorPreviewAttachments: [URL] {
        model.snipEditorDraft?.attachments.compactMap { attachment in
            if case .existing = attachment.source {
                return model.usableAttachmentURL(for: attachment.id)
            }
            return attachment.url
        } ?? []
    }

    private var isPresentingEditorCamera: Binding<Bool> {
        Binding(
            get: { model.snipEditorDraft?.presentedPicker == .camera },
            set: { presented in
                if !presented { model.snipEditorDraft?.dismissAttachmentPicker(.camera) }
            }
        )
    }

    /// Quick Look can page to another of the list's attachments, so keep the list when the URL changes.
    private var previewURL: Binding<URL?> {
        Binding(
            get: { storage.attachmentPreview?.url },
            set: { url in
                if let url { storage.pageAttachmentPreview(to: url) } else { storage.dismissAttachmentPreview() }
            }
        )
    }

    private var previewAttachments: [URL] {
        storage.attachmentPreview.map { storage.draftStore.draft(for: $0.listID).attachments } ?? []
    }

    private func isPresenting(_ source: AttachmentSource) -> Binding<Bool> {
        Binding(
            get: { storage.attachmentPicker?.source == source },
            set: { presented in
                if !presented { storage.dismissAttachmentPicker(source) }
            }
        )
    }

    private func stage(_ result: Result<AttachmentMediaInput, any Error>) {
        guard let listID else {
            storage.dismissAttachmentPicker()
            return
        }
        storage.stagePickedMedia(result, to: listID, model: model)
    }
}

private struct CompactDraftAttachment: View {
    let url: URL
    let preview: () -> Void
    let remove: () -> Void

    var body: some View {
        CompactAttachmentTile {
            Button(action: preview) {
                AttachmentThumbnail(url: url)
                    .frame(width: 62, height: 62)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Preview \(url.lastPathComponent)")
            .accessibilityIdentifier("composer-attachment-\(url.lastPathComponent)")
        } remove: {
            CompactAttachmentRemoveButton(action: remove)
                .accessibilityLabel("Remove \(url.lastPathComponent)")
                .accessibilityIdentifier("composer-remove-attachment-\(url.lastPathComponent)")
        }
    }
}

/// Stands in for an attachment while it's being added. Its remove button stops the import.
private struct CompactPendingAttachment: View {
    let progress: Double?
    let stop: () -> Void

    var body: some View {
        CompactAttachmentTile {
            PendingAttachmentThumbnail(progress: progress)
                .frame(width: 62, height: 62)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityIdentifier("composer-pending-attachment")
        } remove: {
            CompactAttachmentRemoveButton(action: stop)
                .accessibilityLabel("Stop Import")
                .accessibilityIdentifier("composer-stop-attachment-import")
        }
    }
}

/// A caption at the top of the composer card while another task holds Add, Paste, and Send.
private struct CompactComposerBusyNotice: View {
    let message: Text
    let identifier: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            if reduceMotion {
                Image(systemName: "hourglass")
            } else {
                ProgressView()
                    .controlSize(.mini)
            }
            message
                .lineLimit(1)
        }
        .appFont(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(message)
        .accessibilityIdentifier(identifier)
    }
}

private struct CompactAttachmentTile<Thumbnail: View, Remove: View>: View {
    @ViewBuilder let thumbnail: () -> Thumbnail
    @ViewBuilder let remove: () -> Remove

    var body: some View {
        ZStack(alignment: .topTrailing) {
            thumbnail()
            remove()
                .offset(x: 16, y: -16)
        }
        .padding(.top, 5)
        .padding(.trailing, 5)
    }
}

private struct CompactAttachmentRemoveButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .appFont(.caption2, weight: .bold)
                .foregroundStyle(.primary)
                .frame(width: 22, height: 22)
                .background(.thickMaterial, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
