import Foundation

public struct SnipLibraryCommandResult: Sendable {
    public let update: SnipLibraryUpdate
    public let didChange: Bool

    public init(update: SnipLibraryUpdate, didChange: Bool) {
        self.update = update
        self.didChange = didChange
    }
}

public typealias SnipBackupImportPreviewer = @Sendable (
    _ backupURL: URL,
    _ target: any SnipLibrary
) async throws -> SnipImportPreview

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

/// Owns saved-snips changes and their short Undo windows. A change that alters the library ends the
/// window and removes attachment files nothing refers to; a failed command or no-op keeps both.
/// `attachmentsInUse` names attachments whose files something besides a snip still points at. Nil
/// means that's unknown, so nothing is removed.
/// Callers that change snips hold `withExclusiveAccess` so changes can't interleave.
public actor SavedSnipsSession {
    private struct PendingDeletion {
        let token: UUID
        let snips: [Snip]
    }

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
    private let previewBackupImport: SnipBackupImportPreviewer
    private let attachmentsInUse: @Sendable () async -> Set<UUID>?
    private var recoveryScope: SnipRecoveryScope?
    private var importPreview: ImportPreviewPhase = .none
    private var pendingDeletion: PendingDeletion?
    private var pendingDoneUndo: PendingDoneUndo?
    private var exclusiveAccess: ExclusiveAccess = .available

    public init(
        library: any SnipLibrary,
        previewBackupImport: @escaping SnipBackupImportPreviewer = { _, _ in
            throw SnipLibraryError.transferUnsupported
        },
        recoveryScope: SnipRecoveryScope? = nil,
        attachmentsInUse: @escaping @Sendable () async -> Set<UUID>? = { [] }
    ) {
        self.attachmentsInUse = attachmentsInUse
        self.library = library
        self.previewBackupImport = previewBackupImport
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

    public func state(sortedBy sortMode: SnipSortMode) async -> SavedSnipsSessionState {
        SavedSnipsSessionState(
            library: await library.snapshot(sortedBy: sortMode),
            recovery: await refreshRecovery()
        )
    }

    public func replaceLibrary(
        _ library: any SnipLibrary,
        recoveryScope: SnipRecoveryScope?,
        sortedBy sortMode: SnipSortMode
    ) async -> SavedSnipsSessionState {
        // Discard against the old library: it owns the deleted attachments.
        if pendingDeletion != nil { await endUndoWindow(sortedBy: sortMode) }
        pendingDoneUndo = nil
        self.library = library
        self.recoveryScope = recoveryScope
        importPreview = .none
        return await state(sortedBy: sortMode)
    }

    public func archive() async throws -> SnipLibraryArchive {
        try await library.archive()
    }

    public func checkedSnapshot(sortedBy sortMode: SnipSortMode) async throws -> SnipLibrarySnapshot {
        try await library.checkedSnapshot(sortedBy: sortMode)
    }

    public func perform(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate {
        try await performWithResult(command, sortedBy: sortMode).update
    }

    public func performWithResult(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryCommandResult {
        let before = try await library.checkedSnapshot(sortedBy: sortMode)
        let update = try await library.perform(command, sortedBy: sortMode)
        let didChange = before != update.snapshot
        if didChange { await endUndoWindow(sortedBy: sortMode) }
        return SnipLibraryCommandResult(update: update, didChange: didChange)
    }

    public func setDone(
        ids: Set<UUID>,
        done: Bool,
        expectation: SnipLibraryExpectation? = nil,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SavedSnipsDoneChange {
        let before = try await library.checkedSnapshot(sortedBy: sortMode)
        let changing = before.snips.filter {
            ids.contains($0.id) && !$0.isPinned && $0.isDone != done
        }
        guard !changing.isEmpty else {
            let update: SnipLibraryUpdate
            if let expectation {
                update = try await library.perform(
                    .guarded(expectation: expectation, command: .batch([])),
                    sortedBy: sortMode
                )
            } else {
                update = SnipLibraryUpdate(snapshot: before, outcome: .none)
            }
            return SavedSnipsDoneChange(
                update: update,
                undo: nil,
                didChange: false
            )
        }
        let changedIDs = Set(changing.map(\.id))
        let guardedChange = SnipLibraryCommand.guarded(
            expectation: SnipLibraryExpectation(expectedCompletionSnips: changing),
            command: .setDone(ids: changedIDs, done: done)
        )
        let command = expectation.map {
            SnipLibraryCommand.guarded(expectation: $0, command: guardedChange)
        } ?? guardedChange
        let update = try await perform(
            command,
            sortedBy: sortMode
        )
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
        let current = try await library.checkedSnapshot(sortedBy: sortMode)
        guard self.pendingDoneUndo?.token == token else { return nil }
        let currentByID = Dictionary(uniqueKeysWithValues: current.snips.map { ($0.id, $0) })
        let unchanged = pendingDoneUndo.snips.filter {
            $0.isDone && !$0.isPinned && currentByID[$0.id] == $0
        }
        guard !unchanged.isEmpty else {
            self.pendingDoneUndo = nil
            return nil
        }
        return try await perform(
            .guarded(
                expectation: SnipLibraryExpectation(expectedSnips: unchanged),
                command: .setDone(ids: Set(unchanged.map(\.id)), done: false)
            ),
            sortedBy: sortMode
        )
    }

    public func discardDone(token: UUID) {
        if pendingDoneUndo?.token == token { pendingDoneUndo = nil }
    }

    /// Reports retained token identity; the inverse still validates current records when performed.
    public func retainsUndo(token: UUID) -> Bool {
        pendingDoneUndo?.token == token || pendingDeletion?.token == token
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
        let before = try await library.checkedSnapshot(sortedBy: sortMode)
        let deleted = before.snips.filter { ids.contains($0.id) }
        let deletion = SnipLibraryCommand.delete(ids: ids)
        let command = expectation.map { SnipLibraryCommand.guarded(expectation: $0, command: deletion) }
            ?? deletion
        let update = try await library.perform(command, sortedBy: sortMode)
        let didChange = before != update.snapshot
        if didChange {
            pendingDoneUndo = nil
            pendingDeletion = deleted.isEmpty ? nil : PendingDeletion(token: token, snips: deleted)
            await pruneAttachments(
                retaining: Set(deleted.flatMap(\.attachments).flatMap { [$0.id, $0.folderID ?? $0.id] }),
                sortedBy: sortMode
            )
        }
        return SnipLibraryCommandResult(update: update, didChange: didChange)
    }

    /// A failed restore keeps the token so the caller can retry.
    public func restoreDeletion(
        token: UUID,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate? {
        guard let pendingDeletion, pendingDeletion.token == token else { return nil }
        let update = try await library.perform(
            .restore(snips: pendingDeletion.snips),
            sortedBy: sortMode
        )
        await endUndoWindow(sortedBy: sortMode)
        return update
    }

    public func discardDeletion(token: UUID, sortedBy sortMode: SnipSortMode) async {
        guard pendingDeletion?.token == token else { return }
        pendingDeletion = nil
        await pruneAttachments(retaining: [], sortedBy: sortMode)
    }

    public func refreshRecovery() async -> SnipRecoverySnapshot {
        (try? await checkedRecovery()) ?? .empty
    }

    public func checkedRecovery() async throws -> SnipRecoverySnapshot {
        guard let recoveryScope else { return .empty }
        return try await library.recoverySnapshot(in: recoveryScope)
    }

    public func resolveRecovery(
        _ id: UUID,
        choice: SnipRecoveryChoice,
        expectation: SnipRecoveryExpectation? = nil,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SavedSnipsSessionState? {
        guard let recoveryScope else { return nil }
        _ = try await library.resolveRecovery(id, in: recoveryScope, choice: choice,
                                              expectation: expectation)
        await endUndoWindow(sortedBy: sortMode)
        return await state(sortedBy: sortMode)
    }

    /// Throws `CancellationError` when the library is replaced or a newer preview starts first.
    public func previewImport(from url: URL) async throws -> SavedSnipsImportPreview {
        let id = UUID()
        importPreview = .previewing(id)
        let value: SnipImportPreview
        do {
            value = try await previewBackupImport(url, library)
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
        let applied = try await library.applyImport(preview.value)
        await endUndoWindow(sortedBy: sortMode)
        let result = SnipImportResult(
            snapshot: try await library.checkedSnapshot(sortedBy: sortMode),
            addedSnipCount: applied.addedSnipCount,
            recoveredSnipCount: applied.recoveredSnipCount
        )
        return (result, await refreshRecovery())
    }

    private func endUndoWindow(sortedBy sortMode: SnipSortMode) async {
        pendingDoneUndo = nil
        pendingDeletion = nil
        await pruneAttachments(retaining: [], sortedBy: sortMode)
    }

    private func pruneAttachments(retaining ids: Set<UUID>, sortedBy sortMode: SnipSortMode) async {
        guard let inUse = await attachmentsInUse() else { return }
        _ = try? await library.perform(
            .pruneAttachments(retaining: ids.union(inUse)), sortedBy: sortMode
        )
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
