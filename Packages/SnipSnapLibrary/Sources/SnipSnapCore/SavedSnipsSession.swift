import Foundation

public struct SnipLibraryCommandResult: Sendable {
    public let before: SnipLibrarySnapshot
    public let update: SnipLibraryUpdate
    public let didChange: Bool
    /// The store the command ran in. Nil for a library that never changes stores.
    public let store: SnipLibraryStore?

    public init(before: SnipLibrarySnapshot, update: SnipLibraryUpdate, store: SnipLibraryStore? = nil) {
        self.before = before
        self.update = update
        self.store = store
        didChange = before != update.snapshot
    }

    /// No command ran.
    public init(before: SnipLibrarySnapshot, store: SnipLibraryStore? = nil) {
        self.before = before
        self.store = store
        update = SnipLibraryUpdate(snapshot: before, outcome: .none)
        didChange = false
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
/// window and removes attachment files that nothing referred to before it; a failed command or no-op
/// keeps both. Undo changes only the store the original change was made in.
/// `attachmentsInUse` names attachments whose files something besides a snip still points at. Nil
/// means that's unknown, so nothing is removed.
/// Callers that change snips hold `withExclusiveAccess` so changes can't interleave.
public actor SavedSnipsSession {
    private struct PendingDeletion {
        let token: UUID
        let store: SnipLibraryStore?
        let snips: [Snip]
    }

    private struct PendingDoneUndo {
        let token: UUID
        let store: SnipLibraryStore?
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
    public private(set) var recoveryScope: SnipRecoveryScope?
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

    /// Throws when the library can't be read, so an app never shows a damaged library as an empty one.
    public func state(sortedBy sortMode: SnipSortMode) async throws -> SavedSnipsSessionState {
        // The library may have changed stores since the last read.
        let read = try await library.scopedSnapshot(sortedBy: sortMode, assuming: recoveryScope)
        recoveryScope = read.recoveryScope
        return SavedSnipsSessionState(library: read.snapshot, recovery: await refreshRecovery())
    }

    /// Reads nothing from `library`, which may not be readable.
    /// Returns whether iCloud was still waiting for a delete, so the caller can start a sync.
    @discardableResult
    public func replaceLibrary(
        _ library: any SnipLibrary,
        recoveryScope: SnipRecoveryScope?,
        sortedBy sortMode: SnipSortMode
    ) async -> Bool {
        // Discard against the old library: it owns the deleted attachments.
        let deleteWasWaiting = pendingDeletion == nil ? false : await endUndoWindow(sortedBy: sortMode)
        pendingDoneUndo = nil
        self.library = library
        self.recoveryScope = recoveryScope
        importPreview = .none
        return deleteWasWaiting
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

    public func perform(
        sortedBy sortMode: SnipSortMode,
        decide: @escaping SnipLibraryDecision
    ) async throws -> SnipLibraryUpdate {
        try await performWithResult(sortedBy: sortMode, decide: decide).update
    }

    public func performWithResult(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryCommandResult {
        try await performWithResult(sortedBy: sortMode) { _ in command }
    }

    private func performWithResult(
        sortedBy sortMode: SnipSortMode,
        onlyIn store: SnipLibraryStore? = nil,
        decide: @escaping SnipLibraryDecision
    ) async throws -> SnipLibraryCommandResult {
        let result = try await library.performWithResult(
            sortedBy: sortMode, onlyIn: store, retainingAttachments: await attachmentRetention(),
            decide: decide
        )
        if result.didChange {
            pendingDoneUndo = nil
            await endDeletion()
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
        let result = try await performWithResult(sortedBy: sortMode) { before in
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
        pendingDoneUndo = PendingDoneUndo(token: token, store: result.store, snips: newlyDone)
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
        let result = try await undo(in: pendingDoneUndo.store, sortedBy: sortMode) { current in
            let currentByID = Dictionary(uniqueKeysWithValues: current.snips.map { ($0.id, $0) })
            let unchanged = pendingDoneUndo.snips.filter {
                $0.isDone && !$0.isPinned && currentByID[$0.id] == $0
            }
            return unchanged.isEmpty ? nil : .guarded(
                expectation: SnipLibraryExpectation(expectedSnips: unchanged),
                command: .setDone(ids: Set(unchanged.map(\.id)), done: false)
            )
        }
        guard let result, result.didChange else {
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
        let deletion = SnipLibraryCommand.delete(ids: ids)
        let command = expectation.map { SnipLibraryCommand.guarded(expectation: $0, command: deletion) }
            ?? deletion
        let deletedSnips: @Sendable (SnipLibrarySnapshot) -> [Snip] = { before in
            before.snips.filter { ids.contains($0.id) }
        }
        await library.holdDeletes(of: ids, for: token)
        let result: SnipLibraryCommandResult
        do {
            result = try await library.performWithResult(
                sortedBy: sortMode, onlyIn: nil, retainingAttachments: await attachmentRetention(),
                decide: { _ in command }
            )
        } catch {
            _ = await library.releaseDeletes(for: token)
            throw error
        }
        let deleted = result.didChange ? deletedSnips(result.before) : []
        if deleted.isEmpty { _ = await library.releaseDeletes(for: token) }
        if result.didChange {
            pendingDoneUndo = nil
            await endDeletion()
            pendingDeletion = deleted.isEmpty ? nil
                : PendingDeletion(token: token, store: result.store, snips: deleted)
        }
        return result
    }

    /// A failed restore keeps the token so the caller can retry.
    public func restoreDeletion(
        token: UUID,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate? {
        guard let pendingDeletion, pendingDeletion.token == token else { return nil }
        let result = try await undo(in: pendingDeletion.store, sortedBy: sortMode) { _ in
            .undoDelete(snips: pendingDeletion.snips)
        }
        // Sync may have brought the snips back already, which changes nothing but still ends Undo.
        await endDeletion()
        guard let result else { return nil }
        if !result.didChange { await pruneAttachments(onlyIn: pendingDeletion.store, sortedBy: sortMode) }
        return result.update
    }

    /// Nil when the library has moved to another store, where the original change was never made.
    private func undo(
        in store: SnipLibraryStore?,
        sortedBy sortMode: SnipSortMode,
        decide: @escaping SnipLibraryDecision
    ) async throws -> SnipLibraryCommandResult? {
        do {
            return try await performWithResult(sortedBy: sortMode, onlyIn: store, decide: decide)
        } catch is SnipLibraryStoreReplaced {
            return nil
        }
    }

    /// Returns whether iCloud was still waiting for the delete, so the caller can start a sync.
    @discardableResult
    public func discardDeletion(token: UUID, sortedBy sortMode: SnipSortMode) async -> Bool {
        guard let pendingDeletion, pendingDeletion.token == token else { return false }
        let wasWaiting = await endDeletion()
        await pruneAttachments(onlyIn: pendingDeletion.store, sortedBy: sortMode)
        return wasWaiting
    }

    /// Lets the delete reach iCloud when the app no longer offers its Undo. The deleted snips stay
    /// here until the next change. Returns whether iCloud was still waiting for it.
    public func stopHoldingDeletion(token: UUID) async -> Bool {
        await library.releaseDeletes(for: token)
    }

    /// Every way a deletion's Undo ends goes through here, so its delete can't stay held.
    @discardableResult
    private func endDeletion() async -> Bool {
        guard let token = pendingDeletion?.token else { return false }
        pendingDeletion = nil
        return await library.releaseDeletes(for: token)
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
        // Without a deletion to end, cleanup can wait for the next change.
        if pendingDeletion != nil { await endUndoWindow(sortedBy: sortMode) }
        pendingDoneUndo = nil
        return SavedSnipsSessionState(
            library: Self.sorted(saved, by: sortMode), recovery: await refreshRecovery())
    }

    private static func sorted(_ saved: SnipLibrarySnapshot, by sortMode: SnipSortMode) -> SnipLibrarySnapshot {
        let snipsByList = Dictionary(grouping: saved.snips, by: \.listID)
        return SnipLibrarySnapshot(
            snips: saved.lists.flatMap { Snip.sorted(snipsByList[$0.id] ?? [], by: sortMode) },
            lists: saved.lists,
            attachmentURLs: saved.attachmentURLs
        )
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

    /// Succeeds once the import is saved, even if the library can't be read again.
    public func applyPendingImport(
        id: UUID,
        sortedBy sortMode: SnipSortMode
    ) async throws -> (SnipImportResult, SnipRecoverySnapshot)? {
        guard let preview = pendingImport(id: id) else { return nil }
        importPreview = .none
        let applied = try await library.applyImport(preview.value)
        await endUndoWindow(sortedBy: sortMode)
        let result = SnipImportResult(
            snapshot: (try? await library.checkedSnapshot(sortedBy: sortMode))
                ?? Self.sorted(applied.snapshot, by: sortMode),
            addedSnipCount: applied.addedSnipCount,
            recoveredSnipCount: applied.recoveredSnipCount
        )
        return (result, await refreshRecovery())
    }

    @discardableResult
    private func endUndoWindow(sortedBy sortMode: SnipSortMode) async -> Bool {
        let store = pendingDeletion?.store
        pendingDoneUndo = nil
        let deleteWasWaiting = await endDeletion()
        await pruneAttachments(onlyIn: store, sortedBy: sortMode)
        return deleteWasWaiting
    }

    private func pruneAttachments(onlyIn store: SnipLibraryStore?, sortedBy sortMode: SnipSortMode) async {
        guard let inUse = await attachmentsInUse() else { return }
        _ = try? await library.performWithResult(
            sortedBy: sortMode, onlyIn: store, retainingAttachments: nil,
            decide: { _ in .pruneAttachments(retaining: inUse) }
        )
    }

    /// The library removes unused files in the same step as a change, so what's in use is asked first.
    /// Someone can start using a file until the app shows that change, so the change keeps every file
    /// its snips had. Undo needs those too. A later change removes the ones still unused.
    private func attachmentRetention() async -> SnipAttachmentRetention? {
        guard let inUse = await attachmentsInUse() else { return nil }
        return { before in
            inUse.union(before.snips.flatMap(\.attachments).flatMap { [$0.id, $0.folderID ?? $0.id] })
        }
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
