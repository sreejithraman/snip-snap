import Foundation

public struct SavedSnipsSessionState: Sendable {
    public let library: SnipLibrarySnapshot
    public let recovery: SnipRecoverySnapshot

    public init(library: SnipLibrarySnapshot, recovery: SnipRecoverySnapshot) {
        self.library = library
        self.recovery = recovery
    }
}

public struct SavedSnipsImportPreview: Equatable, Sendable {
    public let id: UUID
    public let value: SnipImportPreview

    public init(id: UUID, value: SnipImportPreview) {
        self.id = id
        self.value = value
    }
}

public struct SavedSnipsDoneUndo: Equatable, Sendable {
    public let id: UUID
    public let count: Int

    public init(id: UUID, count: Int) {
        self.id = id
        self.count = count
    }
}

public struct SavedSnipsDoneChange: Sendable {
    public let update: SnipLibraryUpdate
    public let undo: SavedSnipsDoneUndo?
    public let didChange: Bool

    public init(update: SnipLibraryUpdate, undo: SavedSnipsDoneUndo?, didChange: Bool) {
        self.update = update
        self.undo = undo
        self.didChange = didChange
    }
}

public actor SavedSnipsSession {
    private struct PendingDoneUndo {
        let token: UUID
        let snips: [Snip]
    }

    private enum ImportPreviewPhase {
        case none
        case previewing(UUID)
        case pending(SavedSnipsImportPreview)
    }

    private enum ExclusiveAccess {
        case available
        case held(waiters: [CheckedContinuation<Void, Never>])
    }

    private var library: any SnipLibrary
    private var userActions: any SnipLibraryUserActions
    private let userActionsFactory: SnipLibraryUserActionsFactory
    public private(set) var recoveryScope: SnipRecoveryScope?
    private var importPreview: ImportPreviewPhase = .none
    private var pendingDeletionToken: UUID?
    private var pendingDoneUndo: PendingDoneUndo?
    private var exclusiveAccess: ExclusiveAccess = .available

    public init(
        library: any SnipLibrary,
        userActions: (any SnipLibraryUserActions)? = nil,
        userActionsFactory: @escaping SnipLibraryUserActionsFactory = { DirectSnipLibraryUserActions(library: $0) },
        recoveryScope: SnipRecoveryScope? = nil
    ) {
        self.library = library
        self.userActionsFactory = userActionsFactory
        self.userActions = userActions ?? userActionsFactory(library)
        self.recoveryScope = recoveryScope
    }

    public func withExclusiveAccess<Result: Sendable>(
        _ operation: @MainActor @Sendable (SavedSnipsSession) async throws -> Result
    ) async rethrows -> Result {
        await acquire()
        do {
            let result = try await operation(self)
            release()
            return result
        } catch {
            release()
            throw error
        }
    }

    /// Throws when the library can't be read, so an app never shows a damaged library as an empty one.
    public func state(sortedBy sortMode: SnipSortMode) async throws -> SavedSnipsSessionState {
        SavedSnipsSessionState(
            library: try await checkedSnapshot(sortedBy: sortMode),
            recovery: await refreshRecovery()
        )
    }

    /// Reads nothing from `library`, which may not be readable.
    public func replaceLibrary(
        _ library: any SnipLibrary,
        recoveryScope: SnipRecoveryScope?,
        sortedBy sortMode: SnipSortMode
    ) async {
        await discardPendingDeletion(sortedBy: sortMode)
        pendingDoneUndo = nil
        self.library = library
        userActions = userActionsFactory(library)
        self.recoveryScope = recoveryScope
        importPreview = .none
    }

    public func archive() async throws -> SnipLibraryArchive {
        try await library.archive()
    }

    public func checkedSnapshot(sortedBy sortMode: SnipSortMode) async throws -> SnipLibrarySnapshot {
        try await library.checkedSnapshot(sortedBy: sortMode)
    }

    public func performLibraryCommand(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate {
        try await performLibraryCommandWithResult(command, sortedBy: sortMode).update
    }

    public func performLibraryCommand(
        sortedBy sortMode: SnipSortMode,
        decide: @escaping SnipLibraryDecision
    ) async throws -> SnipLibraryUpdate {
        try await performLibraryCommandWithResult(sortedBy: sortMode, decide: decide).update
    }

    public func performLibraryCommandWithResult(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryCommandResult {
        try await performLibraryCommandWithResult(sortedBy: sortMode) { _ in command }
    }

    private func performLibraryCommandWithResult(
        sortedBy sortMode: SnipSortMode,
        decide: @escaping SnipLibraryDecision
    ) async throws -> SnipLibraryCommandResult {
        let result = try await library.performWithResult(
            sortedBy: sortMode, retainingAttachments: nil, decide: decide
        )
        if result.didChange {
            pendingDoneUndo = nil
            await discardPendingDeletion(sortedBy: sortMode)
        }
        return result
    }

    public func performUserCommand(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate {
        try await performUserCommandWithResult(command, sortedBy: sortMode).update
    }

    public func performUserCommandWithResult(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryCommandResult {
        try await performUserCommandWithResult(sortedBy: sortMode) { _ in command }
    }

    private func performUserCommandWithResult(
        sortedBy sortMode: SnipSortMode,
        decide: @escaping SnipLibraryDecision
    ) async throws -> SnipLibraryCommandResult {
        let result = try await userActions.performWithResult(sortedBy: sortMode, decide: decide)
        if result.didChange {
            pendingDeletionToken = nil
            pendingDoneUndo = nil
        }
        return result
    }

    public func setDone(
        ids: Set<UUID>,
        done: Bool,
        expectation: SnipLibraryExpectation? = nil,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SavedSnipsDoneChange {
        let snipsToChange: @Sendable (SnipLibrarySnapshot) -> [Snip] = { before in
            before.snips.filter { ids.contains($0.id) && !$0.isPinned && $0.isDone != done }
        }
        let result = try await performUserCommandWithResult(sortedBy: sortMode) { before in
            let changing = snipsToChange(before)
            let change: SnipLibraryCommand? = changing.isEmpty ? nil : .guarded(
                expectation: SnipLibraryExpectation(expectedCompletionSnips: changing),
                command: .setDone(ids: Set(changing.map(\.id)), done: done)
            )
            // The caller's expectation must hold even when nothing changes.
            guard let expectation else { return change }
            return .guarded(expectation: expectation, command: change ?? .batch([]))
        }
        let update = result.update
        let changedIDs = Set(snipsToChange(result.before).map(\.id))
        guard !changedIDs.isEmpty else {
            return SavedSnipsDoneChange(update: update, undo: nil, didChange: false)
        }
        guard done else { return SavedSnipsDoneChange(update: update, undo: nil, didChange: true) }
        let newlyDone = update.snapshot.snips.filter { changedIDs.contains($0.id) && $0.isDone }
        let token = UUID()
        pendingDoneUndo = PendingDoneUndo(token: token, snips: newlyDone)
        return SavedSnipsDoneChange(
            update: update,
            undo: SavedSnipsDoneUndo(id: token, count: newlyDone.count),
            didChange: true
        )
    }

    public func restoreDone(
        token: UUID,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate? {
        guard let pendingDoneUndo, pendingDoneUndo.token == token else { return nil }
        // Snips changed since they were marked Done stay as they are.
        let result = try await performUserCommandWithResult(sortedBy: sortMode) { current in
            let currentByID = Dictionary(uniqueKeysWithValues: current.snips.map { ($0.id, $0) })
            let unchanged = pendingDoneUndo.snips.filter {
                $0.isDone && !$0.isPinned && currentByID[$0.id] == $0
            }
            return unchanged.isEmpty ? nil : .guarded(
                expectation: SnipLibraryExpectation(expectedSnips: unchanged),
                command: .setDone(ids: Set(unchanged.map(\.id)), done: false)
            )
        }
        guard result.didChange else {
            if self.pendingDoneUndo?.token == token { self.pendingDoneUndo = nil }
            return nil
        }
        return result.update
    }

    public func discardDone(token: UUID) {
        if pendingDoneUndo?.token == token { pendingDoneUndo = nil }
    }

    /// Reports retained token identity; the inverse still validates current records when performed.
    public func retainsUndo(token: UUID) -> Bool {
        pendingDoneUndo?.token == token || pendingDeletionToken == token
    }

    public func delete(
        ids: Set<UUID>,
        token: UUID,
        expectation: SnipLibraryExpectation? = nil,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate {
        try await deleteWithResult(
            ids: ids, token: token, expectation: expectation, sortedBy: sortMode
        ).update
    }

    public func deleteWithResult(
        ids: Set<UUID>,
        token: UUID,
        expectation: SnipLibraryExpectation? = nil,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryCommandResult {
        let result = try await userActions.deleteWithResult(
            ids: ids, token: token, expectation: expectation, sortedBy: sortMode
        )
        if result.didChange {
            pendingDeletionToken = token
            pendingDoneUndo = nil
        }
        return result
    }

    public func restoreDeletion(
        token: UUID,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate? {
        let update = try await userActions.restoreDeletion(token: token, sortedBy: sortMode)
        if update != nil {
            pendingDeletionToken = nil
            pendingDoneUndo = nil
        }
        return update
    }

    public func discardDeletion(token: UUID, sortedBy sortMode: SnipSortMode) async {
        await userActions.discardDeletion(token: token, sortedBy: sortMode)
        if pendingDeletionToken == token { pendingDeletionToken = nil }
    }

    public func refreshRecovery() async -> SnipRecoverySnapshot {
        (try? await checkedRecovery()) ?? .empty
    }

    public func checkedRecovery() async throws -> SnipRecoverySnapshot {
        guard let recoveryScope else { return .empty }
        return try await library.recoverySnapshot(in: recoveryScope)
    }

    /// Succeeds once the choice is saved, even if the library can't be read again.
    public func resolveRecovery(
        _ id: UUID,
        choice: SnipRecoveryChoice,
        expectation: SnipRecoveryExpectation? = nil,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SavedSnipsSessionState? {
        guard let recoveryScope else { return nil }
        let saved = try await library.resolveRecovery(id, in: recoveryScope, choice: choice,
                                                      expectation: expectation)
        pendingDoneUndo = nil
        await discardPendingDeletion(sortedBy: sortMode)
        let snipsByList = Dictionary(grouping: saved.snips, by: \.listID)
        return SavedSnipsSessionState(
            library: SnipLibrarySnapshot(
                snips: saved.lists.flatMap { Snip.sorted(snipsByList[$0.id] ?? [], by: sortMode) },
                lists: saved.lists,
                attachmentURLs: saved.attachmentURLs
            ),
            recovery: await refreshRecovery()
        )
    }

    /// Throws `CancellationError` when the library is replaced or a newer preview starts first.
    public func previewImport(from url: URL) async throws -> SavedSnipsImportPreview {
        let id = UUID()
        importPreview = .previewing(id)
        let value: SnipImportPreview
        do {
            value = try await userActions.previewImport(backupURL: url)
        } catch {
            if isPreviewing(id) { importPreview = .none }
            throw error
        }
        guard isPreviewing(id) else { throw CancellationError() }
        let preview = SavedSnipsImportPreview(id: id, value: value)
        importPreview = .pending(preview)
        return preview
    }

    public func hasPendingImport(id: UUID) -> Bool {
        pendingImport(id: id) != nil
    }

    @discardableResult
    public func cancelImport(id: UUID) -> Bool {
        guard hasPendingImport(id: id) else { return false }
        importPreview = .none
        return true
    }

    public func applyPendingImport(
        id: UUID,
        sortedBy sortMode: SnipSortMode
    ) async throws -> (SnipImportResult, SnipRecoverySnapshot)? {
        guard let preview = pendingImport(id: id) else { return nil }
        importPreview = .none
        let result = try await userActions.applyImport(preview.value, sortedBy: sortMode)
        pendingDeletionToken = nil
        pendingDoneUndo = nil
        return (result, await refreshRecovery())
    }

    private func discardPendingDeletion(sortedBy sortMode: SnipSortMode) async {
        guard let token = pendingDeletionToken else { return }
        pendingDeletionToken = nil
        await userActions.discardDeletion(token: token, sortedBy: sortMode)
    }

    private func isPreviewing(_ id: UUID) -> Bool {
        guard case .previewing(let current) = importPreview else { return false }
        return current == id
    }

    private func pendingImport(id: UUID) -> SavedSnipsImportPreview? {
        guard case .pending(let preview) = importPreview, preview.id == id else { return nil }
        return preview
    }

    private func acquire() async {
        guard case .held(let waiters) = exclusiveAccess else {
            exclusiveAccess = .held(waiters: [])
            return
        }
        await withCheckedContinuation { exclusiveAccess = .held(waiters: waiters + [$0]) }
    }

    /// Diagnostic seam: how many callers are queued behind the current exclusive holder.
    package var exclusiveAccessWaiterCount: Int {
        guard case .held(let waiters) = exclusiveAccess else { return 0 }
        return waiters.count
    }

    private func release() {
        guard case .held(var waiters) = exclusiveAccess, !waiters.isEmpty else {
            exclusiveAccess = .available
            return
        }
        let next = waiters.removeFirst()
        exclusiveAccess = .held(waiters: waiters)
        next.resume()
    }
}
