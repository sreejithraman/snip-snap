import AppKit
import Combine
import Foundation
import SnipSnapCore
import SnipSnapPersistence
import UniformTypeIdentifiers

struct ArchiveAttachmentPreparationError: Error {
    let underlying: any Error
}

@MainActor
final class AppModel: ObservableObject {
    enum FailurePresentation {
        case automatic
        case detailsOnly
    }

    static let sortModeDefaultsKey = "snipSortMode"
    static let activeListDefaultsKey = "activeListID"
    static let listDraftsDefaultsKey = "listDrafts"
    static let appearanceDefaultsKey = "appAppearance"

    @Published private(set) var snips: [Snip] = []
    @Published private(set) var lists: [SnipList] = [.inbox]
    @Published private(set) var libraryRevision = UUID()
    @Published var activeListID: UUID
    @Published private(set) var isShowingClipboard = false
    @Published var clipboardFilter = ""
    @Published var clipboardViewOptions = ClipboardViewOptions()
    private enum SearchMode: Equatable {
        case closed
        case open(query: String)
    }

    @Published private var searchMode = SearchMode.closed
    var isSearchExpanded: Bool { searchMode != .closed }
    var query: String {
        get {
            guard case .open(let query) = searchMode else { return "" }
            return query
        }
        set {
            guard editingID == nil || newValue == query else { return }
            switch searchMode {
            case .open:
                searchMode = .open(query: newValue)
                if hasActiveQuery { reconcileSelection() } else { selection = [] }
            case .closed:
                guard !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                selection = []
                searchMode = .open(query: newValue)
            }
        }
    }
    @Published private var storedCompletionFilter: SnipCompletionFilter = .all
    var completionFilter: SnipCompletionFilter {
        get { storedCompletionFilter }
        set {
            guard editingID == nil || newValue == storedCompletionFilter else { return }
            storedCompletionFilter = newValue
            reconcileSelection()
        }
    }
    @Published private var storedOriginFilter: SnipOriginFilter = .all
    var originFilter: SnipOriginFilter {
        get { storedOriginFilter }
        set {
            guard editingID == nil || newValue == storedOriginFilter else { return }
            storedOriginFilter = newValue
            reconcileSelection()
        }
    }
    @Published private(set) var selectionState = SnipSelection.Update.empty
    var selection: Set<UUID> {
        get { selectionState.selection }
        set {
            let orderedIDs = filteredSnips.map(\.id)
            let kept = selectionState.order.filter(newValue.contains)
            let added = orderedIDs.filter { newValue.contains($0) && !kept.contains($0) }
            selectionState = SnipSelection.Update(
                order: kept + added, anchor: selectionState.anchor, focus: selectionState.focus
            ).keeping(orderedIDs)
        }
    }

    /// Selected snips in the order they were selected.
    var orderedSelectedSnips: [Snip] {
        let byID = Dictionary(uniqueKeysWithValues: snips.map { ($0.id, $0) })
        return selectionState.order.compactMap { byID[$0] }
    }

    func applySelection(_ update: SnipSelection.Update) {
        selectionState = update
    }

    func reconcileSelection() {
        selection = selection
    }

    func selectSnip(_ id: UUID, modifiers: SnipSelection.Modifiers) {
        applySelection(SnipSelection.click(
            id, orderedIDs: filteredSnips.map(\.id), current: selectionState, modifiers: modifiers
        ))
    }
    private struct InlineEdit {
        let sessionID: UUID
        let snipID: UUID
        let origin: (list: SnipList, index: Int)?
        var attachments: [URL]
    }

    private enum InlineEditor {
        case closed
        case editing(InlineEdit)
        case saving(InlineEdit)

        var edit: InlineEdit? {
            switch self {
            case .closed: nil
            case .editing(let edit), .saving(let edit): edit
            }
        }

        mutating func updateEdit(_ update: (inout InlineEdit) -> Void) {
            switch self {
            case .closed:
                return
            case .editing(var edit):
                update(&edit)
                self = .editing(edit)
            case .saving(var edit):
                update(&edit)
                self = .saving(edit)
            }
        }
    }

    @Published private var inlineEditor = InlineEditor.closed
    private var pendingEditOpening: (snipID: UUID, request: UUID)?
    var editingID: UUID? { inlineEditor.edit?.snipID }
    /// The Clipboard entry being edited in its row. Keys go to its editor meanwhile.
    @Published var editingClipboardEntryID: UUID?

    /// Replacing the page would discard a row's unsaved text.
    var isEditingRow: Bool { editingID != nil || editingClipboardEntryID != nil }

    /// Keeps an edit that is still preparing attachments from opening under newer work.
    func cancelPendingEditOpening() { pendingEditOpening = nil }

    var inlineEditSessionID: UUID? { inlineEditor.edit?.sessionID }
    var inlineEditAttachments: [URL] { inlineEditor.edit?.attachments ?? [] }
    var isSavingInlineEdit: Bool {
        guard case .saving = inlineEditor else { return false }
        return true
    }

    func cancelEditing() {
        guard case .editing = inlineEditor else { return }
        closeInlineEditor()
    }

    func addInlineEditAttachments(_ urls: [URL], to sessionID: UUID) {
        guard case .editing(var edit) = inlineEditor, edit.sessionID == sessionID else { return }
        edit.attachments.append(
            contentsOf: PanelFileDropValidation.newFiles(in: urls, excluding: edit.attachments)
        )
        inlineEditor = .editing(edit)
    }

    func removeInlineEditAttachment(_ url: URL, from sessionID: UUID) {
        guard inlineEditSessionID == sessionID else { return }
        inlineEditor.updateEdit { edit in edit.attachments.removeAll { $0 == url } }
    }

    /// Returns true only when this call saved and closed its own edit session.
    func saveInlineEdit(content: String, in sessionID: UUID) async -> Bool {
        guard case .editing(let edit) = inlineEditor, edit.sessionID == sessionID else { return false }
        inlineEditor = .saving(edit)
        let snipID = edit.snipID
        let attachmentURLs = edit.attachments
        let result: Result<Void, Error>? = await withCommandLock {
            guard savingEdit(sessionID) != nil else { return nil }
            return await performMutationUnlocked {
                try await performUpdate(
                    id: snipID, content: content,
                    attachmentURLs: attachmentURLs, expectedUpdatedAt: nil
                )
            }
        }
        guard let result else { return false }
        switch result {
        case .failure(let error):
            presentError(error, operation: "snip.update")
            if let current = savingEdit(sessionID) {
                inlineEditor = .editing(current)
            }
            return false
        case .success:
            clearFailure(for: "snip.update")
            guard savingEdit(sessionID) != nil else { return false }
            closeInlineEditor()
            return true
        }
    }

    private func savingEdit(_ sessionID: UUID) -> InlineEdit? {
        guard case .saving(let edit) = inlineEditor, edit.sessionID == sessionID else { return nil }
        return edit
    }

    private func openInlineEdit(_ snip: Snip) {
        pendingEditOpening = nil
        let originIndex = lists.firstIndex(where: { $0.id == snip.listID })
        inlineEditor = .editing(InlineEdit(
            sessionID: UUID(),
            snipID: snip.id,
            origin: originIndex.map { (list: lists[$0], index: $0) },
            attachments: snip.attachments.compactMap { attachmentURL(for: $0) }
        ))
        reconcileActiveList()
    }

    private func closeInlineEditor() {
        guard editingID != nil else { return }
        inlineEditor = .closed
        reconcileActiveList()
        reconcileSelection()
    }

    @Published var snackbarAndErrors = SnackbarAndErrorPresentation() {
        didSet {
            // Deleted Clipboard entries and their file bytes go once their Undo toast does.
            if let undo = clipboardUndo, snackbarAndErrors.snackbar?.id != undo.toastID { clipboardUndo = nil }
        }
    }
    var toast: AppToast? { snackbarAndErrors.snackbar }
    var presentedError: String? { snackbarAndErrors.presentedFailure?.message }
    var presentedErrorTitle: String? { snackbarAndErrors.presentedTitle }
    var latestFailure: AppFailure? { snackbarAndErrors.latestFailure }
    var errorDetails: AppFailure? { snackbarAndErrors.errorDetails }
    var inlineFailure: AppFailure? { snackbarAndErrors.inlineFailure }
    var pendingUndoFailure: AppFailure? { snackbarAndErrors.pendingUndoFailure }

    var canRetryErrorAction: Bool {
        dialogFailure.map { snackbarAndErrors.undoToRetry(for: $0) != nil } ?? false
    }

    var errorRetryAction: (() -> Void)? {
        guard canRetryErrorAction, let failure = dialogFailure else { return nil }
        return { [weak self] in self?.retryPendingUndo(failure) }
    }

    var dialogFailure: AppFailure? {
        if let errorDetails { return errorDetails }
        guard let presented = snackbarAndErrors.presentedFailure, presented.surface == .dialog else { return nil }
        return presented
    }
    @Published private(set) var latestAddedSnipID: UUID?
    @Published private(set) var doneLimit: SnipDoneLimit
    @Published private(set) var doneWindow: SnipDoneWindow
    @Published private(set) var collapsedDoneListIDs: Set<UUID>
    /// Lists showing every Done snip until the user collapses the section or changes a limit.
    @Published private(set) var revealedDoneListIDs: Set<UUID> = []
    @Published private(set) var sortMode: SnipSortMode
    @Published private(set) var appearance: AppAppearance
    @Published var recoverySnapshot: SnipRecoverySnapshot = .empty
    @Published var legacyDraftCount = 0
    @Published var backupImport = BackupImportPresentation()
    var pendingImportPreview: SavedSnipsImportPreview? { backupImport.preview }
    @Published var clipboardCopyPulse: ClipboardCopyPulse?
    /// The latest Clipboard deletion, while its toast can undo it.
    var clipboardUndo: (toastID: UUID, deletion: ClipboardDeletion)?
    @Published private(set) var cliScopeChangeInProgress = false
    private(set) var cliMutationInProgress = false
    var cliDialogIsPresented: @MainActor () -> Bool = { false }

    var isCLIInteractionReserved: Bool { cliScopeChangeInProgress || cliMutationInProgress }

    private var pendingLibraryWork = 0

    var canLeaveLibrary: Bool {
        editingID == nil && pendingEditOpening == nil && pendingImportPreview == nil
            && !isCLIInteractionReserved && !cliDialogIsPresented()
            && clipboardWrites.pendingTask == nil && pendingLibraryWork == 0
    }

    /// Reserve this library before enqueuing work that outlives the view event.
    func runLibraryTask(_ action: @escaping @MainActor () async -> Void) {
        pendingLibraryWork += 1
        Task {
            defer { pendingLibraryWork -= 1 }
            await action()
        }
    }

    func whileUsingLibrary<Value>(_ action: () async throws -> Value) async rethrows -> Value {
        pendingLibraryWork += 1
        defer { pendingLibraryWork -= 1 }
        return try await action()
    }

    func beginCLIScopeChange() throws {
        guard !isCLIInteractionReserved else { throw SnipLibraryError.modeTransitionInProgress }
        guard editingID == nil, !cliDialogIsPresented() else {
            throw SnipCLIRequestError.editingInProgress
        }
        cliScopeChangeInProgress = true
    }

    func endCLIScopeChange() { cliScopeChangeInProgress = false }

    func beginCLIMutation() throws {
        guard !isCLIInteractionReserved else { throw SnipLibraryError.modeTransitionInProgress }
        guard !cliDialogIsPresented() else { throw SnipCLIRequestError.editingInProgress }
        cliMutationInProgress = true
    }

    func endCLIMutation() { cliMutationInProgress = false }

    func enterSearch() {
        guard editingID == nil, searchMode == .closed else { return }
        selection = []
        searchMode = .open(query: "")
    }

    func exitSearch() {
        guard editingID == nil, searchMode != .closed else { return }
        selection = []
        searchMode = .closed
    }

    var listScope: PanelListScope { isSearchExpanded ? .search : .page }

    var restingFocusTarget: PanelFocusTarget {
        isSearchExpanded ? .search : (isShowingClipboard ? .clipboard : .list(.page))
    }

    var focusTargetAfterInlineEdit: PanelFocusTarget {
        guard isSearchExpanded else { return restingFocusTarget }
        return filteredSnips.isEmpty && clipboardSearchMatches.isEmpty ? .search : .list(.search)
    }

    var hasActiveQuery: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canSelectVisibleSnips: Bool {
        guard !filteredSnips.isEmpty else { return false }
        return isSearchExpanded ? hasActiveQuery : !isShowingClipboard
    }

    func canReorder(ids: Set<UUID>) -> Bool {
        guard !hasActiveQuery,
              completionFilter == .all,
              originFilter == .all,
              !ids.isEmpty,
              !snips.contains(where: { ids.contains($0.id) && $0.isPinned }) else { return false }
        let listIDs = Set(snips.filter { ids.contains($0.id) }.map(\.listID))
        guard listIDs.count == 1, let listID = listIDs.first else { return false }
        let visibleIDs = Set(filteredSnips(in: listID).map(\.id))
        // The Done section hides only Done snips, which sort after open ones; moving Done snips needs them all.
        let movesDone = snips.contains { ids.contains($0.id) && $0.isDone }
        return snips.allSatisfy { snip in
            snip.listID != listID || (snip.isDone && !movesDone) || visibleIDs.contains(snip.id)
        }
    }

    let session: SavedSnipsSession
    let attachmentPreparation: AttachmentPreparationCoordinator
    let diagnostics: AppDiagnosticRecorder
    private(set) var librarySync: (any LibrarySyncing)?
    private(set) var attachmentHandler: (any SyncedAttachmentHandling)?
    private let defaults: UserDefaults
    let appearanceDefaults: UserDefaults
    let composerDrafts: ComposerDraftStore

    var composerRedirection = ComposerRedirection()
    let preparePasteboardExport: @Sendable (String, [URL]) async throws
        -> SnipPasteboardExport
    private let publishShareDestinations: (([SnipList]) -> Void)?
    private static let libraryLoad: StaticString = "library.load"
    private static let recoveryChoice: StaticString = "recovery.resolve"
    private var unsavedRecoveryID: UUID?
    let clipboardWrites = ClipboardWriteSequence()
    private var initialLoadTask: Task<Void, Never>?
    let clipboardHistory: ClipboardHistory
    let additionalAccountID: UUID?
    private(set) var recoveryScope: SnipRecoveryScope?

    var filteredSnips: [Snip] {
        filteredSnips(in: activeListID)
    }

    var displayedLists: [SnipList] {
        guard let origin = inlineEditor.edit?.origin,
              !lists.contains(where: { $0.id == origin.list.id }) else { return lists }
        var displayed = lists
        displayed.insert(origin.list, at: min(origin.index, displayed.count))
        return displayed
    }

    func snipListSnapshot(in listID: UUID) -> SnipListSnapshot {
        SnipListSnapshot(
            visibleSnips: filteredSnips(in: listID), allSnips: snips,
            lists: displayedLists, selection: selection,
            keepsEmptyListID: hasActiveQuery ? nil : listID,
            attachmentURL: attachmentURL
        )
    }

    func doneSection(in listID: UUID) -> SnipDoneSection? {
        hasActiveQuery ? nil : doneLayout(of: matchingSnips(in: listID), in: listID).section
    }

    private func doneLayout(of filtered: [Snip], in listID: UUID) -> SnipDoneLayout {
        SnipDoneLayout.make(
            orderedSnips: filtered,
            limit: doneLimit,
            window: doneWindow,
            isCollapsed: collapsedDoneListIDs.contains(listID),
            isRevealed: revealedDoneListIDs.contains(listID),
            completionFilter: completionFilter,
            query: query
        )
    }

    /// Snips matching the search and filters, before the Done section's limits.
    private func matchingSnips(in listID: UUID) -> [Snip] {
        SnipFilter.apply(
            snips: hasActiveQuery ? snips : snips.filter { $0.listID == listID },
            query: query,
            completionFilter: hasActiveQuery ? .all : completionFilter,
            originFilter: originFilter,
            listNames: Dictionary(uniqueKeysWithValues: lists.map { ($0.id, $0.name) }),
            sourceLabel: { $0.displaySourceLabel }
        )
    }

    func filteredSnips(in listID: UUID) -> [Snip] {
        let matches = doneLayout(of: matchingSnips(in: listID), in: listID).snips
        let rendered: [Snip]
        if let editingID, let origin = inlineEditor.edit?.origin {
            let matchingIDs = Set(matches.map(\.id))
            // Moving the mounted row would discard its draft and temporary attachments.
            rendered = snips.compactMap { snip in
                if snip.id == editingID {
                    var editor = snip
                    editor.listID = origin.list.id
                    return editor
                }
                return matchingIDs.contains(snip.id) ? snip : nil
            }
        } else {
            rendered = matches
        }
        guard hasActiveQuery else {
            return rendered.filter { $0.listID == listID }
        }
        let matchesByList = Dictionary(grouping: rendered, by: \.listID)
        return displayedLists.flatMap { matchesByList[$0.id] ?? [] }
    }

    var selectedSnips: [Snip] {
        let selected = selection
        return snips.filter { selected.contains($0.id) }
    }

    var clipboardSearchMatches: [ClipboardEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        return clipboardHistory.entries.filter {
            $0.searchText.localizedCaseInsensitiveContains(needle)
                || clipboardHistory.extraSearchText(for: $0).localizedCaseInsensitiveContains(needle)
        }
    }

    var activeList: SnipList {
        displayedLists.first(where: { $0.id == activeListID }) ?? .inbox
    }

    func attachmentURL(for attachment: SnipAttachment) -> URL? {
        attachmentPreparation.cachedURL(for: attachment)
    }

    init(
        library: any SnipLibrary,
        defaults: UserDefaults = .standard,
        appearanceDefaults: UserDefaults? = nil,
        clipboardHistory: ClipboardHistory? = nil,
        additionalAccountID: UUID? = nil,
        initialError: String? = nil,
        recoveryScope: SnipRecoveryScope? = nil,
        librarySync: (any LibrarySyncing)? = nil,
        attachmentHandler: (any SyncedAttachmentHandling)? = nil,
        previewBackupImport: @escaping SnipBackupImportPreviewer = { _, _ in
            throw SnipLibraryError.transferUnsupported
        },
        preparePasteboardExport: @escaping @Sendable (String, [URL]) async throws
            -> SnipPasteboardExport = {
            try await SnipPasteboardExport.preparingClipboardExport(
                text: $0,
                attachmentURLs: $1
            )
        },
        diagnostics: AppDiagnosticRecorder = AppDiagnosticRecorder.live,
        publishShareDestinations: (([SnipList]) -> Void)? = nil
    ) {
        self.defaults = defaults
        self.appearanceDefaults = appearanceDefaults ?? defaults
        self.additionalAccountID = additionalAccountID
        self.recoveryScope = recoveryScope
        composerDrafts = ComposerDraftStore(
            defaults: defaults,
            textDefaultsKey: Self.listDraftsDefaultsKey,
            scope: additionalAccountID?.uuidString ?? Self.draftScope(for: recoveryScope)
        )
        self.clipboardHistory = clipboardHistory ?? ClipboardHistory()
        activeListID = defaults.string(forKey: Self.activeListDefaultsKey)
            .flatMap(UUID.init(uuidString:)) ?? SnipList.inboxID
        doneLimit = SnipDoneLimit.load(from: defaults)
        doneWindow = SnipDoneWindow.load(from: defaults)
        collapsedDoneListIDs = SnipDoneCollapsedLists.load(from: defaults)
        sortMode = SnipSortMode(
            rawValue: defaults.string(forKey: Self.sortModeDefaultsKey) ?? ""
        ) ?? .chronological
        appearance = AppAppearance(
            rawValue: self.appearanceDefaults.string(forKey: Self.appearanceDefaultsKey) ?? ""
        ) ?? .system
        let attachmentFilesInUse = AttachmentFilesInUse(
            drafts: composerDrafts, history: self.clipboardHistory
        )
        session = SavedSnipsSession(
            library: library,
            previewBackupImport: previewBackupImport,
            recoveryScope: recoveryScope,
            attachmentsInUse: { await attachmentFilesInUse.attachmentIDs() }
        )
        attachmentPreparation = AttachmentPreparationCoordinator(
            attachmentHandler: attachmentHandler
        )
        self.librarySync = librarySync
        self.attachmentHandler = attachmentHandler
        self.preparePasteboardExport = preparePasteboardExport
        self.diagnostics = diagnostics
        self.publishShareDestinations = publishShareDestinations
        legacyDraftCount = composerDrafts.unattributedLegacyDrafts().count
        attachmentFilesInUse.filesHeldByModel = { [weak self] in
            guard let self else { return [] }
            guard clipboardWrites.pendingTask == nil else { return nil }
            return inlineEditAttachments + (clipboardUndo?.deletion.entries.flatMap(\.fileURLs) ?? [])
        }
        presentError(
            initialError,
            operation: "app.startup",
            diagnosticCode: "presentation.startup"
        )
        initialLoadTask = Task { [weak self] in
            await self?.reload()
        }
    }

    func connectSync(_ sync: any LibrarySyncing, attachmentHandler handler: (any SyncedAttachmentHandling)?) {
        librarySync = sync
        attachmentHandler = handler
        attachmentPreparation.setAttachmentHandler(handler)
    }

    func prepareAttachments(
        _ attachments: [SnipAttachment],
        for use: SyncedAttachmentUse
    ) async throws -> [UUID: URL] {
        try await attachmentPreparation.prepare(attachments, for: use)
    }

    func prepareAttachmentPreview(
        _ attachments: [SnipAttachment],
        selected: SnipAttachment
    ) async throws -> (urls: [URL], selectedURL: URL)? {
        try await attachmentPreparation.preparePreview(attachments, selected: selected)
    }

    @discardableResult
    func prepareAttachmentsForExternalDrag(snipIDs: [UUID]) async -> Bool {
        let ids = Set(snipIDs)
        let attachments = snips
            .filter { ids.contains($0.id) }
            .flatMap(\.attachments)
        do {
            _ = try await prepareAttachments(attachments, for: .export)
            return true
        } catch is CancellationError {
            return false
        } catch {
            presentError(error, operation: "attachment.prepare")
            return false
        }
    }

    func waitForInitialLoad() async {
        await initialLoadTask?.value
    }

    func reload() async {
        await withCommandLock { await reloadUnlocked() }
    }

    /// Keeps what is shown and throws when the library can't be read.
    func reloadIfReadable() async throws {
        let result: Result<Void, Error> = await withCommandLock { await readLibraryUnlocked() }
        try result.get()
    }

    func replaceLibrary(
        _ library: any SnipLibrary,
        recoveryScope: SnipRecoveryScope?
    ) async {
        await withCommandLock {
            let read = try? await library.scopedSnapshot(sortedBy: sortMode, assuming: recoveryScope)
            await replaceLibraryUnlocked(
                library, reading: read?.snapshot,
                recoveryScope: read == nil ? recoveryScope : read?.recoveryScope
            )
        }
    }

    /// Keeps the current library and throws when `unread` can't be read.
    func replaceLibraryIfReadable(_ unread: UnreadSnipLibrary) async throws {
        let result: Result<Void, Error> = await withCommandLock {
            do {
                let read = try await unread.read(sortMode)
                await replaceLibraryUnlocked(
                    unread.library, reading: read.snapshot, recoveryScope: read.recoveryScope
                )
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        try result.get()
    }

    /// The command lock orders this read before any later reload, so it can't replace newer content.
    private func replaceLibraryUnlocked(
        _ library: any SnipLibrary,
        reading snapshot: SnipLibrarySnapshot?,
        recoveryScope: SnipRecoveryScope?
    ) async {
        clearPendingUndoToast()
        selection = []
        // An additional account retains its own drafts during the first
        // merge of its local library into iCloud.
        let newDraftScope = additionalAccountID?.uuidString ?? Self.draftScope(for: recoveryScope)
        let scopeChanged = composerDrafts.scope != newDraftScope
        if (recoveryScope == nil && additionalAccountID == nil) || scopeChanged {
            closeInlineEditor()
        }
        let previousListIDs = Set(lists.map(\.id))
        if await session.replaceLibrary(library, recoveryScope: recoveryScope, sortedBy: sortMode) {
            scheduleCloudSync()
        }
        let recovery = await session.refreshRecovery()
        if self.recoveryScope != recoveryScope { clearFailure(for: Self.recoveryChoice) }
        self.recoveryScope = recoveryScope
        if scopeChanged {
            composerDrafts.switchScope(to: newDraftScope)
        }
        if let snapshot {
            apply(snapshot, reconcileOrphanDrafts: false)
        } else if scopeChanged {
            showNoSnips()
        }
        recoverySnapshot = recovery
        libraryRevision = UUID()
        let currentListIDs = Set(lists.map(\.id))
        if scopeChanged {
            composerRedirection.switchScope(retiring: previousListIDs.subtracting(currentListIDs))
        }
        // Only a checked read may move drafts out of lists that are gone.
        if let snapshot {
            apply(snapshot)
            clearLibraryFailure()
        } else {
            await reloadUnlocked()
        }
    }

    /// Hides another account's content without telling the share sheet that its lists are gone.
    private func showNoSnips() {
        snips = []
        lists = [.inbox]
        attachmentPreparation.replaceCachedURLs(with: [:])
        reconcileSelection()
    }

    func createBackup(at url: URL) async throws {
        let archive = try await session.withExclusiveAccess { session in
            try await session.archive()
        }
        try await writeBackup(archive, at: url)
    }

    func writeBackup(_ archive: SnipLibraryArchive, at url: URL) async throws {
        try await JSONSnipArchiveTransfer.write(
            archive,
            to: url,
            preparingAttachment: { attachment in
                do {
                    let prepared = try await self.attachmentPreparation.prepare(
                        [attachment],
                        for: .export,
                        fallbackURLs: archive.attachmentURLs
                    )
                    guard let readyURL = prepared[attachment.id] else {
                        throw SnipLibraryError.attachmentCopyFailed
                    }
                    return readyURL
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw ArchiveAttachmentPreparationError(underlying: error)
                }
            }
        )
    }

    private func reloadUnlocked() async {
        if case .failure(let error) = await readLibraryUnlocked() { presentLibraryFailure(error) }
    }

    /// Keeps what is shown when the library can't be read.
    private func readLibraryUnlocked() async -> Result<Void, Error> {
        do {
            let state = try await session.state(sortedBy: sortMode)
            apply(state.library)
            clearLibraryFailure()
            recoverySnapshot = state.recovery
            return .success(())
        } catch {
            recoverySnapshot = await session.refreshRecovery()
            return .failure(error)
        }
    }

    /// Startup, reloads and command-line readiness can all find the same unreadable library.
    func presentLibraryFailure(_ error: any Error) {
        // A recovery choice's failure is the only sign that the choice wasn't saved, so it stays until
        // a retry works or it is dismissed.
        guard !Task.isCancelled, !showsLibraryFailure, !showsRecoveryFailure else { return }
        presentError(
            AppFailure.unreadableLibraryMessage(for: error),
            operation: Self.libraryLoad, diagnosticCode: diagnosticErrorCode(error)
        )
    }

    private func clearLibraryFailure() {
        clearFailure(for: "app.startup")
        clearFailure(for: Self.libraryLoad)
    }

    var showsLibraryFailure: Bool {
        let shown = snackbarAndErrors.presentedFailure?.operation
        return shown == "app.startup" || shown == "\(Self.libraryLoad)"
    }

    var showsRecoveryFailure: Bool {
        snackbarAndErrors.presentedFailure?.operation == "\(Self.recoveryChoice)"
    }

    var needsAttentionCount: Int {
        recoverySnapshot.needsAttentionCount + legacyDraftCount
    }
    var unattributedLegacyDrafts: [(id: UUID, text: String)] {
        composerDrafts.unattributedLegacyDrafts()
    }

    func moveUnattributedLegacyDraftToInbox(_ id: UUID) {
        composerDrafts.moveUnattributedLegacyDraftToInbox(id)
        legacyDraftCount = composerDrafts.unattributedLegacyDrafts().count
        composerRedirection.inboxChanged()
    }
    var pendingRecoveredSnips: [RecoveredSnip] { recoverySnapshot.pendingSnips }
    var pendingRecoveredLists: [RecoveredListEdit] { recoverySnapshot.pendingLists }

    /// Saving another choice doesn't explain why this one is still pending.
    func recoveryChoiceSaved(_ id: UUID) {
        if id == unsavedRecoveryID { clearFailure(for: Self.recoveryChoice) }
    }

    @discardableResult
    func resolveRecovery(
        _ id: UUID, choice: SnipRecoveryChoice, shown: SnipRecoveryExpectation? = nil
    ) async -> Bool {
        let expectation = shown ?? recoveryExpectation(for: id)
        return await withCommandLock {
            guard editingID == nil else { return false }
            do {
                let resolved = try await resolveSavedSnipsRecovery(id, choice: choice, expectation: expectation)
                if resolved { recoveryChoiceSaved(id) }
                return resolved
            } catch {
                unsavedRecoveryID = id
                presentError(error, operation: Self.recoveryChoice)
                await reloadUnlocked()
                return false
            }
        }
    }

    func apply(_ state: SavedSnipsSessionState) {
        apply(state.library, reconcileOrphanDrafts: false)
        recoverySnapshot = state.recovery
    }

    func apply(_ snapshot: SnipLibrarySnapshot, reconcileOrphanDrafts: Bool = true) {
        snips = snapshot.snips
        lists = snapshot.lists
        let liveIDs = Set(lists.map(\.id))
        composerRedirection.listsReturned(liveIDs)
        if reconcileOrphanDrafts {
            for id in composerDrafts.draftListIDs()
                where !liveIDs.contains(id) && !composerRedirection.isRetired(id) {
                redirectDeletedListDraft(from: id)
            }
        }
        attachmentPreparation.replaceCachedURLs(with: snapshot.attachmentURLs)
        if let editingID, !snips.contains(where: { $0.id == editingID }) {
            closeInlineEditor()
        }
        reconcileActiveList()
        reconcileSelection()
        publishShareDestinations?(lists)
    }

    private func reconcileActiveList() {
        guard !displayedLists.contains(where: { $0.id == activeListID }) else { return }
        activeListID = SnipList.inboxID
        defaults.set(SnipList.inboxID.uuidString, forKey: Self.activeListDefaultsKey)
    }

    func setDoneLimit(_ limit: SnipDoneLimit) {
        guard editingID == nil else { return }
        doneLimit = limit
        limit.save(to: defaults)
        revealedDoneListIDs = []
        reconcileSelection()
    }

    func setDoneWindow(_ window: SnipDoneWindow) {
        guard editingID == nil else { return }
        doneWindow = window
        window.save(to: defaults)
        revealedDoneListIDs = []
        reconcileSelection()
    }

    func setDoneSectionCollapsed(_ collapsed: Bool, in listID: UUID) {
        guard editingID == nil else { return }
        if collapsed {
            collapsedDoneListIDs.insert(listID)
            revealedDoneListIDs.remove(listID)
        } else {
            collapsedDoneListIDs.remove(listID)
        }
        SnipDoneCollapsedLists.save(collapsedDoneListIDs, to: defaults)
        reconcileSelection()
    }

    func revealHiddenDone(in listID: UUID) {
        revealedDoneListIDs.insert(listID)
    }

    func setSortMode(_ mode: SnipSortMode) {
        guard sortMode != mode else { return }
        sortMode = mode
        defaults.set(mode.rawValue, forKey: Self.sortModeDefaultsKey)
        snips = Snip.sorted(snips, by: mode)
        reconcileSelection()
    }

    func setAppearance(_ appearance: AppAppearance) {
        guard self.appearance != appearance else { return }
        self.appearance = appearance
        appearanceDefaults.set(appearance.rawValue, forKey: Self.appearanceDefaultsKey)
    }

    @discardableResult
    func add(
        content: String,
        origin: SnipOrigin,
        source: SnipSource? = nil,
        attachmentURLs: [URL] = [],
        listID: UUID? = nil,
        requestID: UUID = UUID()
    ) async -> Bool {
        switch await addResult(
            content: content,
            origin: origin,
            source: source,
            attachmentURLs: attachmentURLs,
            listID: listID,
            requestID: requestID
        ) {
        case .success(.added):
            return true
        case .success(.duplicate):
            return false
        case .failure(let error):
            presentError(error, operation: "snip.add")
            return false
        }
    }

    func addResult(
        content: String,
        origin: SnipOrigin,
        source: SnipSource? = nil,
        attachmentURLs: [URL] = [],
        listID: UUID? = nil,
        requestID: UUID = UUID()
    ) async -> Result<SnipAddOutcome, Error> {
        await withCommandLock {
            await addResultUnlocked(
                content: content, origin: origin, source: source,
                attachmentURLs: attachmentURLs, listID: listID, requestID: requestID
            )
        }
    }

    func addResultUnlocked(
        content: String,
        origin: SnipOrigin,
        source: SnipSource?,
        attachmentURLs: [URL],
        listID: UUID?,
        requestID: UUID
    ) async -> Result<SnipAddOutcome, Error> {
        let result = await performMutationUnlocked {
            let update = try await session.perform(
                .add(
                    content: content,
                    origin: origin,
                    source: source,
                    listID: listID ?? activeList.id,
                    attachmentURLs: attachmentURLs,
                    requestID: requestID,
                    now: Date()
                ),
                sortedBy: sortMode
            )
            return (update, update)
        }
        switch result {
        case .success(let update):
            clearFailure(for: "snip.add")
            guard case .add(let outcome) = update.outcome else {
                preconditionFailure("The library returned the wrong add outcome.")
            }
            switch outcome {
            case .added(let id):
                latestAddedSnipID = id
                return .success(.added(id))
            case .duplicate:
                return .success(.duplicate)
            }
        case .failure(let error):
            return .failure(error)
        }
    }

    func update(
        id: UUID,
        content: String,
        attachmentURLs: [URL]? = nil,
        expectedUpdatedAt: Date? = nil
    ) async -> Bool {
        switch await updateResult(
            id: id,
            content: content,
            attachmentURLs: attachmentURLs,
            expectedUpdatedAt: expectedUpdatedAt
        ) {
        case .success:
            clearFailure(for: "snip.update")
            return true
        case .failure(let error):
            presentError(error, operation: "snip.update")
            return false
        }
    }

    func updateResult(
        id: UUID,
        content: String,
        attachmentURLs: [URL]? = nil,
        expectedUpdatedAt: Date? = nil
    ) async -> Result<Void, Error> {
        await performMutation {
            try await performUpdate(
                id: id, content: content,
                attachmentURLs: attachmentURLs, expectedUpdatedAt: expectedUpdatedAt
            )
        }
    }

    private func performUpdate(
        id: UUID,
        content: String,
        attachmentURLs: [URL]?,
        expectedUpdatedAt: Date?
    ) async throws -> (SnipLibraryUpdate, Void) {
        let update = try await session.perform(
            .update(
                id: id,
                content: content,
                attachmentURLs: attachmentURLs,
                expectedUpdatedAt: expectedUpdatedAt,
                now: Date()
            ),
            sortedBy: sortMode
        )
        return (update, ())
    }

    func selectList(_ list: SnipList, preservingSelection: Bool = false) {
        exitSearch()
        showListPage(list, preservingSelection: preservingSelection)
    }

    /// Changes the page without closing search, so a search selection moved
    /// to a new list stays on its results.
    private func showListPage(_ list: SnipList, preservingSelection: Bool) {
        guard editingID == nil else { return }
        activeListID = list.id
        defaults.set(list.id.uuidString, forKey: Self.activeListDefaultsKey)
        isShowingClipboard = false
        if !preservingSelection { selection = [] }
    }

    func showClipboard() {
        guard editingID == nil else { return }
        exitSearch()
        clipboardFilter = ""
        isShowingClipboard = true
        selection = []
    }

    func createList(
        name: String,
        systemImage: String,
        color: SnipListColorPreset? = nil,
        movingIDs: Set<UUID> = []
    ) async -> Bool {
        let result: Result<Void, Error>? = await withCommandLock {
            guard editingID == nil else { return nil }
            switch await runSavedSnipsCommand(
                .createList(name: name, systemImage: systemImage, color: color)
            ) {
            case .failure(let error):
                return .failure(error)
            case .success(.listCreated(let list)):
                let selectedMovingIDs = selection.intersection(movingIDs)
                showListPage(list, preservingSelection: !movingIDs.isEmpty)
                guard !movingIDs.isEmpty else { return .success(()) }
                let orderedIDs = snips.filter { movingIDs.contains($0.id) }.map(\.id)
                guard !orderedIDs.isEmpty else { return .success(()) }
                let move: SnipLibraryCommand
                let nextSortMode: SnipSortMode?
                if sortMode == .manual {
                    move = .place(
                        ids: orderedIDs,
                        in: list.id,
                        before: nil,
                        basedOn: .manual
                    )
                    nextSortMode = .manual
                } else {
                    move = .moveChronologically(ids: orderedIDs, to: list.id)
                    nextSortMode = nil
                }
                let moveResult = await performCommandUnlocked(
                    command: move,
                    afterSelection: selectedMovingIDs,
                    afterSortMode: nextSortMode,
                    affectedIDs: Set(orderedIDs)
                )
                // The list is saved, so retrying the whole request would make a second one.
                if case .failure(let error)? = moveResult { presentError(error, operation: "snip.move") }
                return .success(())
            case .success:
                preconditionFailure("The library returned the wrong list outcome.")
            }
        }
        guard let result else { return false }
        if case .failure(let error) = result {
            presentError(error, operation: "list.create")
            return false
        }
        clearFailure(for: "list.create")
        return true
    }

    func deleteList(_ list: SnipList) async {
        guard list.id != SnipList.inboxID else { return }
        let result: Result<Void, Error>? = await withCommandLock {
            guard editingID == nil else { return nil }
            return await runSavedSnipsCommand(.deleteList(id: list.id)).map { _ in () }
        }
        if case .some(.failure(let error)) = result {
            presentError(error, operation: "list.delete")
        } else if case .some(.success) = result {
            clearDraft(for: list.id)
        }
    }

    func updateList(_ list: SnipList, name: String, systemImage: String, color: SnipListColorChange = .keep) async -> Bool {
        let result: Result<Void, Error>? = await withCommandLock {
            guard editingID == nil else { return nil }
            return await runSavedSnipsCommand(
                .updateList(id: list.id, name: name, systemImage: systemImage, color: color)
            ).map { _ in () }
        }
        guard let result else { return false }
        if case .failure(let error) = result {
            presentError(error, operation: "list.update")
            return false
        }
        clearFailure(for: "list.update")
        return true
    }

    /// Moves a list in front of another, or to the end.
    func moveList(id: UUID, before destinationID: UUID?) async -> Bool {
        let result: Result<Void, Error>? = await withCommandLock {
            guard editingID == nil else { return nil }
            return await runSavedSnipsCommand(.moveList(id: id, before: destinationID)).map { _ in () }
        }
        guard let result else { return false }
        if case .failure(let error) = result {
            presentError(error, operation: "list.move")
            return false
        }
        clearFailure(for: "list.move")
        return true
    }

    /// Saves to the active list unless another list is named.
    func saveClipboardEntry(_ entry: ClipboardEntry, to listID: UUID? = nil) async -> Bool {
        pendingLibraryWork += 1
        defer { pendingLibraryWork -= 1 }
        let entry = clipboardHistory.resolvedEntry(entry)
        let materialization: ClipboardSnipMaterialization
        do {
            materialization = try await Task.detached(priority: .utility) {
                try entry.materializeForSnip()
            }.value
        } catch {
            presentError(
                String(localized: "Couldn’t prepare the clipboard image. Try again."),
                operation: "attachment.prepare", diagnosticCode: diagnosticErrorCode(error)
            )
            return false
        }
        defer { materialization.removeTemporaryFiles() }
        let result = await addResult(
            content: materialization.text,
            origin: .clipboard,
            source: materialization.source,
            attachmentURLs: materialization.fileURLs,
            listID: listID ?? activeListID
        )
        switch result {
        case .success(.added):
            return true
        case .success(.duplicate):
            return false
        case .failure(let error):
            presentError(error, operation: "snip.add")
            return false
        }
    }

    func deleteSelectionNow(ids targets: Set<UUID>? = nil) async {
        let ids = targets ?? selection
        guard !ids.isEmpty else { return }
        await withCommandLock {
            let deletableIDs = ids.subtracting(editingID.map { [$0] } ?? [])
            _ = await deleteSavedSnips(ids: deletableIDs)
        }
    }

    func performUndoAction(_ toast: AppToast) async {
        if await undoClipboardDeletion(toast) { return }
        await withCommandLock { await restoreUndo(toast) }
    }

    func expireUnavailableUndoRetry(token: UUID, operation: StaticString) {
        guard snackbarAndErrors.retainsUndo(token) else { return }
        presentError(
            String(localized: "Undo is no longer available because the snips changed."),
            operation: operation, diagnosticCode: "undo.unavailable"
        )
    }

    func showSnackbar(_ snackbar: AppToast) {
        let replaced = toast
        snackbarAndErrors.show(snackbar)
        guard let replaced, replaced.action == .undoDelete, replaced.id != snackbar.id,
              !snackbarAndErrors.retainsUndo(replaced.id) else { return }
        stopHoldingDeletion(token: replaced.id)
    }

    func showSnackbarUnlessActionable(_ snackbar: AppToast) {
        snackbarAndErrors.showUnlessActionable(snackbar)
    }

    var importPreviewSummary: String {
        pendingImportPreview?.value.localizedSummary ?? ""
    }

    func previewBackupImport(from url: URL) async {
        await withCommandLock {
            let operation = backupImport.beginPreview(keepingCurrentPreview: true)
            do {
                let preview = try await stageBackupImport(from: url)
                backupImport.present(preview, for: operation)
            } catch {
                backupImport.failPreview(operation)
                presentError(error)
            }
        }
    }

    func confirmBackupImport() async {
        guard let preview = backupImport.beginConfirmation(keepingPreviewVisible: true) else { return }
        await withCommandLock {
            guard editingID == nil else { return }
            do {
                let imported = try await applyBackupImport(preview.id, sortedBy: sortMode)
                presentImportedBackup(imported)
                scheduleCloudSync()
            } catch {
                backupImport.finishConfirmation()
                presentError(error)
                await reloadUnlocked()
            }
        }
    }

    var copiedButCouldNotMarkDone: String {
        String(localized: "Copied, but couldn’t mark Done. Try marking Done again.")
    }

    func toggleDoneNow(
        ids: Set<UUID>,
        to pasteboard: NSPasteboard = .app
    ) async {
        guard !ids.isEmpty else { return }
        let shouldMarkDone = snips.contains {
            ids.contains($0.id) && $0.id != editingID && !$0.isPinned && !$0.isDone
        }
        await setDoneNow(shouldMarkDone, ids: ids, to: pasteboard)
    }

    func setDone(_ done: Bool, ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        runLibraryTask { await self.setDoneNow(done, ids: ids) }
    }

    func setDoneNow(
        _ done: Bool,
        ids: Set<UUID>,
        to pasteboard: NSPasteboard = .app
    ) async {
        guard !ids.isEmpty else { return }
        let snipsToCheck = done ? snips.filter {
            ids.contains($0.id) && $0.id != editingID && !$0.isPinned && !$0.isDone
        } : []
        if snipsToCheck.isEmpty {
            await withCommandLock {
                await setDoneWithoutCopyUnlocked(done, ids: ids)
            }
        } else {
            let versions = copiedSnipVersions(snipsToCheck)
            _ = await copyBeforeCommandLock(snipsToCheck, to: pasteboard) {
                await setDoneWithoutCopyUnlocked(
                    done,
                    ids: ids,
                    versions: versions,
                    copyToast: .copied(count: snipsToCheck.count)
                )
            }
        }
    }

    @discardableResult
    func setDoneWithoutCopyUnlocked(
        _ done: Bool,
        ids: Set<UUID>,
        versions: [UUID: Date]? = nil,
        copyToast: AppToast? = nil
    ) async -> Bool {
        let changing = completionCandidates(ids: ids, excluding: editingID, versions: versions)
            .filter { $0.isDone != done }
        return await changeCompletion(done, snips: changing, guardingChanges: true, copyToast: copyToast)
    }

    func toggleDone(id: UUID) {
        runLibraryTask { await self.toggleDoneNow(id: id) }
    }

    func toggleDoneNow(
        id: UUID,
        to pasteboard: NSPasteboard = .app
    ) async {
        await toggleDoneNow(ids: [id], to: pasteboard)
    }

    func togglePinned(id: UUID) async {
        await withCommandLock {
            guard editingID != id else { return }
            await performPinCommand(.togglePinned(id: id))
        }
    }

    func setPinned(ids: Set<UUID>, pinned: Bool) async {
        await withCommandLock {
            let eligibleIDs = ids.subtracting(editingID.map { [$0] } ?? [])
            guard !eligibleIDs.isEmpty else { return }
            await performPinCommand(.setPinned(ids: eligibleIDs, pinned: pinned))
        }
    }

    func setDoneAfterExternalDrop(versions: [UUID: Date]) {
        runLibraryTask { await self.setDoneAfterExternalDropNow(versions: versions) }
    }

    func setDoneAfterExternalDropNow(versions: [UUID: Date]) async {
        await withCommandLock {
            let changing = completionCandidates(excluding: editingID, versions: versions).filter { !$0.isDone }
            _ = await changeCompletion(true, snips: changing, guardingChanges: true, copyToast: nil)
        }
    }

    @discardableResult
    func moveToList(ids: [UUID], listID: UUID) async -> Bool {
        let command = moveToListCommand(ids: ids, to: listID, sortedBy: sortMode, in: snips)
        return await moveSnips(command, ids: ids, afterSortMode: sortMode == .manual ? .manual : nil)
    }

    @discardableResult
    func move(ids: [UUID], to listID: UUID, before destinationID: UUID?) async -> Bool {
        await moveSnips(
            .place(ids: ids, in: listID, before: destinationID, basedOn: sortMode),
            ids: ids, afterSortMode: .manual
        )
    }

    @discardableResult
    func moveChronologically(ids: [UUID], to listID: UUID) async -> Bool {
        await moveSnips(.moveChronologically(ids: ids, to: listID), ids: ids)
    }

    private func moveSnips(
        _ command: SnipLibraryCommand,
        ids: [UUID],
        afterSortMode: SnipSortMode? = nil
    ) async -> Bool {
        guard !ids.isEmpty, !ids.contains(where: { $0 == editingID }) else { return false }
        switch await performCommand(
            command: command,
            afterSortMode: afterSortMode,
            affectedIDs: Set(ids)
        ) {
        case .success: return true
        case .failure(let error):
            presentError(error, operation: "snip.move")
            return false
        case nil: return false
        }
    }

    func moveSelectionNow(by offset: Int, ids targets: Set<UUID>? = nil) async {
        guard offset == -1 || offset == 1 else { return }
        let selectedIDs = targets ?? selection
        guard canReorder(ids: selectedIDs) else { return }
        let lists = Set(snips.filter { selectedIDs.contains($0.id) }.map(\.listID))
        guard let listID = lists.first else { return }
        let ids = snips.filter { $0.listID == listID && !$0.isPinned }.map(\.id)
        guard let firstSelectedIndex = ids.firstIndex(where: selectedIDs.contains) else { return }
        let movingIDs = ids.filter(selectedIDs.contains)
        let remainingIDs = ids.filter { !selectedIDs.contains($0) }
        let unselectedBefore = ids[..<firstSelectedIndex].filter { !selectedIDs.contains($0) }.count
        let insertionIndex = min(
            max(unselectedBefore + offset, 0),
            remainingIDs.count
        )
        guard insertionIndex != unselectedBefore else { return }
        let destinationID = insertionIndex < remainingIDs.count ? remainingIDs[insertionIndex] : nil
        _ = await move(ids: movingIDs, to: listID, before: destinationID)
    }

    func selectAllVisible() {
        guard canSelectVisibleSnips else { return }
        applySelection(SnipSelection.all(filteredSnips.map(\.id)))
    }

    private var inlineEditOpeningView: (
        isShowingClipboard: Bool, isSearchExpanded: Bool, query: String, activeListID: UUID
    ) {
        (isShowingClipboard, isSearchExpanded, query, activeListID)
    }

    private var canOpenInlineEdit: Bool {
        (!isSearchExpanded || hasActiveQuery) && (!isShowingClipboard || isSearchExpanded)
    }

    @discardableResult
    func beginEditing(_ id: UUID) async -> Bool {
        guard !isCLIInteractionReserved else { return false }
        if editingID == id { return true }
        guard editingID == nil,
              canOpenInlineEdit,
              let snip = filteredSnips.first(where: { $0.id == id }) else { return false }
        let request = UUID()
        pendingEditOpening = (snipID: id, request: request)
        let startingView = inlineEditOpeningView
        do {
            _ = try await prepareAttachments(snip.attachments, for: .open)
            return await withCommandLock {
                if editingID == id { return true }
                guard pendingEditOpening?.snipID == id,
                      !isCLIInteractionReserved, editingID == nil,
                      inlineEditOpeningView == startingView,
                      let current = filteredSnips.first(where: { $0.id == id }),
                      current.attachments == snip.attachments else {
                    endEditOpening(request)
                    return false
                }
                openInlineEdit(current)
                return true
            }
        } catch is CancellationError {
            endEditOpening(request)
            return false
        } catch {
            let isLatest = pendingEditOpening?.request == request
            endEditOpening(request)
            if isLatest { presentError(error, operation: "attachment.prepare") }
            return false
        }
    }

    private func endEditOpening(_ request: UUID) {
        guard pendingEditOpening?.request == request else { return }
        pendingEditOpening = nil
    }

    func mergeSelectionNow(ids targets: Set<UUID>? = nil) async {
        let ids = targets ?? selection
        let snipsToMerge = snips.filter { ids.contains($0.id) }
        guard ids.count >= 2, snipsToMerge.count >= 2 else { return }
        let result = await performCommand(
            command: .merge(ids: ids, now: Date()),
            affectedIDs: ids
        )
        guard let result else { return }
        switch result {
        case .success(.merged(let merged)):
            applySelection(SnipSelection.Update(only: merged.id))
            showSnackbarUnlessActionable(.merged(count: snipsToMerge.count, entries: false))
        case .success:
            preconditionFailure("The library returned the wrong merge outcome.")
        case .failure(let error):
            presentError(error, operation: "snip.merge")
        }
    }

    private func performMutation<Value: Sendable>(
        _ mutation: () async throws -> (SnipLibraryUpdate, Value)
    ) async -> Result<Value, Error> {
        await withCommandLock {
            await performMutationUnlocked(mutation)
        }
    }

    func performMutationUnlocked<Value: Sendable>(
        didMutate: @MainActor @Sendable (Value) -> Bool = { _ in true },
        _ mutation: () async throws -> (SnipLibraryUpdate, Value)
    ) async -> Result<Value, Error> {
        do {
            let undoToken = snackbarAndErrors.undoToken
            let (update, value) = try await mutation()
            let changed = didMutate(value)
            if changed { await clearUndoUnlessRetained(undoToken) }
            apply(update.snapshot)
            if changed { scheduleCloudSync() }
            return .success(value)
        } catch {
            return .failure(error)
        }
    }

    func clearUndoUnlessRetained(_ token: UUID?) async {
        if let token, await session.retainsUndo(token: token) { return }
        clearPendingUndoToast()
    }

    private func performPinCommand(_ command: SnipLibraryCommand) async {
        switch await runSavedSnipsCommand(command) {
        case .failure(let error): presentError(error, operation: "snip.pin")
        case .success: clearFailure(for: "snip.pin")
        }
    }

    private func performCommand(
        command: SnipLibraryCommand,
        afterSelection: Set<UUID>? = nil,
        afterSortMode: SnipSortMode? = nil,
        affectedIDs: Set<UUID>
    ) async -> Result<SnipLibraryOutcome, Error>? {
        await withCommandLock {
            await performCommandUnlocked(
                command: command,
                afterSelection: afterSelection,
                afterSortMode: afterSortMode,
                affectedIDs: affectedIDs
            )
        }
    }

    private func performCommandUnlocked(
        command: SnipLibraryCommand,
        afterSelection: Set<UUID>? = nil,
        afterSortMode: SnipSortMode? = nil,
        affectedIDs: Set<UUID>
    ) async -> Result<SnipLibraryOutcome, Error>? {
        if let editingID, affectedIDs.contains(editingID) { return nil }
        return await runSavedSnipsCommand(command) { _ in
            if let afterSortMode { setSortMode(afterSortMode) }
            if let afterSelection { selection = afterSelection }
        }
    }

    func withCommandLock<Value: Sendable>(
        _ operation: @MainActor @Sendable () async -> Value
    ) async -> Value {
        await whileUsingLibrary {
            await session.withExclusiveAccess { _ in await operation() }
        }
    }

    func scheduleCloudSync() {
        guard let librarySync else { return }
        Task { await librarySync.scheduleAfterLocalChange() }
    }
}
