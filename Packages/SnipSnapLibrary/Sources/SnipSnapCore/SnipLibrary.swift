import Foundation
import Synchronization

public enum SyncedAttachmentUse: Equatable, Sendable {
    case preview
    case open
    case copy
    case export
}

public enum SyncedAttachmentTransferState: Equatable, Sendable {
    case waiting
    case syncing
    case failed
    case available
}

public struct SyncedAttachmentCacheSnapshot: Equatable, Sendable {
    public let states: [UUID: SyncedAttachmentTransferState]
    public let revision: String

    public init(states: [UUID: SyncedAttachmentTransferState], revision: String) {
        self.states = states
        self.revision = revision
    }
}

/// Asks one library to sync. This device's library and each additional account sync differently.
public protocol LibrarySyncing: AnyObject, Sendable {
    /// The user's Try Again: waits for a full pass.
    func retry() async
    /// Returns without waiting for the network.
    func scheduleAfterLocalChange() async
}

/// Verified, on-demand attachment files for one synced library.
public protocol SyncedAttachmentHandling: Sendable {
    func isCloudSyncActive() async throws -> Bool
    func syncedAttachmentStates() async throws -> [UUID: SyncedAttachmentTransferState]
    func prepareSyncedAttachment(_ id: UUID, for use: SyncedAttachmentUse) async throws -> URL
    func downloadedAttachmentCache(in scope: SnipRecoveryScope) async throws -> SyncedAttachmentCacheSnapshot
    func clearDownloadedFiles(ifRevision revision: String, in scope: SnipRecoveryScope) async throws -> Bool
}

public extension SyncedAttachmentHandling {
    func downloadedAttachmentCache(in scope: SnipRecoveryScope) async throws -> SyncedAttachmentCacheSnapshot {
        throw SnipLibraryError.transferUnsupported
    }

    func clearDownloadedFiles(ifRevision revision: String, in scope: SnipRecoveryScope) async throws -> Bool {
        throw SnipLibraryError.transferUnsupported
    }
}

public enum SnipLibraryError: Error, Equatable, LocalizedError, Sendable {
    case emptyContent
    case snipNotFound
    case invalidStore
    case storeUnavailable
    case requiresMultipleSnips
    case snipChanged
    case duplicateList
    case invalidList
    case invalidCommand
    case attachmentCopyFailed
    case modeTransitionInProgress
    case readOnlyRecovery
    case transferUnsupported
    case transferConflict(SnipLibraryTransferConflict)
    case recoveryNotFound
    case recoveryChanged
    case invalidRecoveryChoice
    case importChanged

    public var errorDescription: String? {
        switch self {
        case .emptyContent:
            String(localized: "Add text or an attachment to save a snip.", bundle: .main)
        case .snipNotFound:
            String(localized: "That snip no longer exists.", bundle: .main)
        case .invalidStore:
            String(localized: "Snip Snap couldn’t open your saved snips.", bundle: .main)
        case .storeUnavailable:
            String(localized: "Snip Snap can’t save changes right now. Try again soon.", bundle: .main)
        case .requiresMultipleSnips:
            String(localized: "Select at least two snips to merge.", bundle: .main)
        case .snipChanged:
            String(localized: "This snip changed in another window. Copy your edits, reopen it, and try again.", bundle: .main)
        case .duplicateList:
            String(localized: "A list with that name already exists. Choose another name.", bundle: .main)
        case .invalidList:
            String(localized: "That list is not available.", bundle: .main)
        case .invalidCommand:
            String(localized: "These changes can’t be made together.", bundle: .main)
        case .attachmentCopyFailed:
            String(localized: "Couldn’t copy an attachment. Try again.", bundle: .main)
        case .modeTransitionInProgress:
            String(localized: "Can’t change your snips right now. Try again in a moment. If it still fails, contact support.", bundle: .main)
        case .readOnlyRecovery:
            String(localized: "You can’t edit this recovery copy.", bundle: .main)
        case .transferUnsupported:
            String(localized: "This library can’t change where it stores your snips.", bundle: .main)
        case .transferConflict:
            String(localized: "Snip Snap found items it can’t copy safely.", bundle: .main)
        case .recoveryNotFound:
            String(localized: "That recovered version is no longer available.", bundle: .main)
        case .recoveryChanged:
            String(localized: "That recovered version changed. Reopen it and try again.", bundle: .main)
        case .invalidRecoveryChoice:
            String(localized: "That choice doesn’t apply to this recovered version.", bundle: .main)
        case .importChanged:
            String(localized: "The backup or saved snips changed. Review the import again.", bundle: .main)
        }
    }
}

public enum SnipAddOutcome: Equatable, Sendable {
    case added(UUID)
    case duplicate
}

public struct SnipLibrarySnapshot: Equatable, Sendable {
    public let snips: [Snip]
    public let lists: [SnipList]
    public let attachmentURLs: [UUID: URL]

    public init(
        snips: [Snip],
        lists: [SnipList],
        attachmentURLs: [UUID: URL] = [:]
    ) {
        self.snips = snips
        self.lists = lists
        self.attachmentURLs = attachmentURLs
    }
}

public struct SnipLibraryArchive: Sendable {
    public let snips: [Snip]
    public let lists: [SnipList]
    public let seenRequestIDs: Set<UUID>
    public let attachmentURLs: [UUID: URL]

    public init(
        snips: [Snip],
        lists: [SnipList],
        seenRequestIDs: Set<UUID>,
        attachmentURLs: [UUID: URL]
    ) {
        self.snips = snips
        self.lists = lists
        self.seenRequestIDs = seenRequestIDs
        self.attachmentURLs = attachmentURLs
    }
}

public enum SnipAttachmentEdit: Equatable, Sendable {
    case existing(attachmentID: UUID)
    case added(sourceURL: URL)
    case replacement(attachmentID: UUID, sourceURL: URL)
}

public struct SnipLibraryExpectation: Sendable {
    public let expectedSnips: [Snip]
    /// Guards identity, text, ordered attachments, pin and Done state while allowing metadata refreshes.
    public let expectedCompletionSnips: [Snip]
    public let expectedLists: [SnipList]
    public let requiredListIDs: Set<UUID>
    public let expectedListMemberships: [UUID: Set<UUID>]

    public init(
        expectedSnips: [Snip] = [],
        expectedCompletionSnips: [Snip] = [],
        expectedLists: [SnipList] = [],
        requiredListIDs: Set<UUID> = [],
        expectedListMemberships: [UUID: Set<UUID>] = [:]
    ) {
        self.expectedSnips = expectedSnips
        self.expectedCompletionSnips = expectedCompletionSnips
        self.expectedLists = expectedLists
        self.requiredListIDs = requiredListIDs
        self.expectedListMemberships = expectedListMemberships
    }
}

public enum SnipListNamePolicy: Equatable, Sendable {
    case exact
    case available
}

public indirect enum SnipLibraryCommand: Sendable {
    case add(
        content: String,
        origin: SnipOrigin,
        source: SnipSource?,
        listID: UUID,
        attachmentURLs: [URL],
        requestID: UUID,
        now: Date
    )
    case createList(
        name: String, systemImage: String, color: SnipListColorPreset? = nil,
        namePolicy: SnipListNamePolicy = .exact
    )
    case updateList(id: UUID, name: String, systemImage: String, color: SnipListColorChange = .keep)
    case deleteList(id: UUID)
    case moveList(id: UUID, before: UUID?)
    case update(
        id: UUID,
        content: String,
        attachmentURLs: [URL]?,
        expectedUpdatedAt: Date?,
        now: Date
    )
    case editAttachments(
        snipID: UUID,
        content: String,
        edits: [SnipAttachmentEdit],
        expectedUpdatedAt: Date?,
        now: Date
    )
    case delete(ids: Set<UUID>)
    case restore(snips: [Snip])
    /// Restores deleted snips. Their files can come back with new IDs, since sync may be deleting the old ones.
    case undoDelete(snips: [Snip])
    case merge(ids: Set<UUID>, now: Date)
    case setPinned(ids: Set<UUID>, pinned: Bool)
    case togglePinned(id: UUID)
    case setDone(ids: Set<UUID>, done: Bool)
    case moveChronologically(ids: [UUID], to: UUID)
    case place(ids: [UUID], in: UUID, before: UUID?, basedOn: SnipSortMode)
    case pruneAttachments(retaining: Set<UUID>)
    case batch([SnipLibraryCommand])
    case guarded(expectation: SnipLibraryExpectation, command: SnipLibraryCommand)
}

public enum SnipLibraryOutcome: Equatable, Sendable {
    case none
    case add(SnipAddOutcome)
    case listCreated(SnipList)
    case merged(Snip)
}

public struct SnipLibraryUpdate: Equatable, Sendable {
    public let snapshot: SnipLibrarySnapshot
    public let outcome: SnipLibraryOutcome

    public init(snapshot: SnipLibrarySnapshot, outcome: SnipLibraryOutcome) {
        self.snapshot = snapshot
        self.outcome = outcome
    }
}

public enum SnipLibraryTransferConflict: Equatable, Sendable {
    case attachmentIdentity(UUID)
}

public struct SnipLibraryTransferSnapshot: Equatable, Sendable {
    public let revision: UInt64
    public let snips: [Snip]
    public let lists: [SnipList]
    public let attachmentData: [UUID: Data]
    package let attachmentFileURLs: [UUID: URL]
    package let attachmentFileDigests: [UUID: Data]
    package let opaqueSyncStateDigest: Data
    package let opaqueSyncStatePayload: Data
    // Device-local request history merges monotonically into local metadata. Content,
    // target, and plan digests omit it to preserve persisted sync formats and allow
    // concurrent request-history additions without invalidating an import preview.
    package let additionalSeenRequestIDs: Set<UUID>

    public init(
        revision: UInt64,
        snips: [Snip],
        lists: [SnipList],
        attachmentData: [UUID: Data]
    ) {
        let state = SnipLibraryState(snips: snips, lists: lists, seenRequestIDs: [])
        self.revision = revision
        self.snips = state.snips
        self.lists = state.lists
        self.attachmentData = attachmentData
        attachmentFileURLs = [:]
        attachmentFileDigests = [:]
        opaqueSyncStateDigest = Data()
        opaqueSyncStatePayload = Data()
        additionalSeenRequestIDs = []
    }

    package init(
        revision: UInt64,
        snips: [Snip],
        lists: [SnipList],
        attachmentData: [UUID: Data],
        attachmentFileURLs: [UUID: URL] = [:],
        attachmentFileDigests: [UUID: Data] = [:],
        opaqueSyncStateDigest: Data = Data(),
        opaqueSyncStatePayload: Data = Data(),
        additionalSeenRequestIDs: Set<UUID> = []
    ) {
        let state = SnipLibraryState(snips: snips, lists: lists, seenRequestIDs: [])
        self.revision = revision
        self.snips = state.snips
        self.lists = state.lists
        self.attachmentData = attachmentData
        self.attachmentFileURLs = attachmentFileURLs
        self.attachmentFileDigests = attachmentFileDigests
        self.opaqueSyncStateDigest = opaqueSyncStateDigest
        self.opaqueSyncStatePayload = opaqueSyncStatePayload
        self.additionalSeenRequestIDs = additionalSeenRequestIDs
    }

    package func replacingOpaqueSyncStatePayload(_ payload: Data) -> Self {
        Self(
            revision: revision,
            snips: snips,
            lists: lists,
            attachmentData: attachmentData,
            attachmentFileURLs: attachmentFileURLs,
            attachmentFileDigests: attachmentFileDigests,
            opaqueSyncStateDigest: opaqueSyncStateDigest,
            opaqueSyncStatePayload: payload,
            additionalSeenRequestIDs: additionalSeenRequestIDs
        )
    }
}

package final class SnipImportStagingLease: @unchecked Sendable {
    package let rootURL: URL
    private let cleanup: @Sendable () throws -> Void
    private let lock = NSLock()
    private var isReleased = false

    package init(
        rootURL: URL,
        cleanup: @escaping @Sendable () throws -> Void
    ) {
        self.rootURL = rootURL
        self.cleanup = cleanup
    }

    package func release() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isReleased else { return }
        try cleanup()
        isReleased = true
    }

    deinit {
        try? release()
    }
}

public struct SnipLibraryTransferResult: Codable, Equatable, Sendable {
    public let approvedSnipIDs: Set<UUID>
    public let recoveredSourceSnipIDs: Set<UUID>

    public init(approvedSnipIDs: Set<UUID>, recoveredSourceSnipIDs: Set<UUID>) {
        self.approvedSnipIDs = approvedSnipIDs
        self.recoveredSourceSnipIDs = recoveredSourceSnipIDs
    }
}

public struct SnipImportPreview: Equatable, Sendable {
    public let totalSnipCount: Int
    public let addedSnipCount: Int
    public let recoveredSnipCount: Int
    public let addedListCount: Int
    public let addedAttachmentCount: Int
    package let transitionID: UUID
    package let source: SnipLibraryTransferSnapshot
    package let targetDigest: Data
    package let stagingLease: SnipImportStagingLease?

    package var stagedAttachmentURLs: [UUID: URL] { source.attachmentFileURLs }
    package var stagingRootURL: URL? { stagingLease?.rootURL }

    package init(
        totalSnipCount: Int,
        addedSnipCount: Int,
        recoveredSnipCount: Int,
        addedListCount: Int,
        addedAttachmentCount: Int,
        transitionID: UUID,
        source: SnipLibraryTransferSnapshot,
        targetDigest: Data,
        stagingLease: SnipImportStagingLease? = nil
    ) {
        self.totalSnipCount = totalSnipCount
        self.addedSnipCount = addedSnipCount
        self.recoveredSnipCount = recoveredSnipCount
        self.addedListCount = addedListCount
        self.addedAttachmentCount = addedAttachmentCount
        self.transitionID = transitionID
        self.source = source
        self.targetDigest = targetDigest
        self.stagingLease = stagingLease
    }

    package func withStagingLease(_ lease: SnipImportStagingLease) -> Self {
        Self(
            totalSnipCount: totalSnipCount,
            addedSnipCount: addedSnipCount,
            recoveredSnipCount: recoveredSnipCount,
            addedListCount: addedListCount,
            addedAttachmentCount: addedAttachmentCount,
            transitionID: transitionID,
            source: source,
            targetDigest: targetDigest,
            stagingLease: lease
        )
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.totalSnipCount == rhs.totalSnipCount
            && lhs.addedSnipCount == rhs.addedSnipCount
            && lhs.recoveredSnipCount == rhs.recoveredSnipCount
            && lhs.addedListCount == rhs.addedListCount
            && lhs.addedAttachmentCount == rhs.addedAttachmentCount
            && lhs.transitionID == rhs.transitionID
            && lhs.source == rhs.source
            && lhs.targetDigest == rhs.targetDigest
    }
}

public struct SnipImportResult: Equatable, Sendable {
    public let snapshot: SnipLibrarySnapshot
    public let addedSnipCount: Int
    public let recoveredSnipCount: Int

    public init(
        snapshot: SnipLibrarySnapshot,
        addedSnipCount: Int,
        recoveredSnipCount: Int
    ) {
        self.snapshot = snapshot
        self.addedSnipCount = addedSnipCount
        self.recoveredSnipCount = recoveredSnipCount
    }
}

public protocol SnipLibrary: Sendable {
    func snapshot(sortedBy sortMode: SnipSortMode) async -> SnipLibrarySnapshot

    /// Returns a snapshot or reports that the store could not be read.
    func checkedSnapshot(sortedBy sortMode: SnipSortMode) async throws -> SnipLibrarySnapshot

    /// A checked snapshot and the recovery scope of the store it came from. `scope` is the answer for
    /// a library that never changes stores.
    func scopedSnapshot(
        sortedBy sortMode: SnipSortMode, assuming scope: SnipRecoveryScope?
    ) async throws -> ScopedSnipLibraryRead

    func perform(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate

    /// Applies the command `decide` picks for the current library and reports what it changed.
    /// Deciding nil changes nothing. After a change, attachment files that no snip uses are
    /// removed, except the ones `retainingAttachments` names; nil removes none.
    /// `undo` tells other running copies of the app which deleted files Undo needs.
    /// Throws `SnipLibraryStoreReplaced`, changing nothing, if `store` is no longer the one in use.
    func performWithResult(
        sortedBy sortMode: SnipSortMode,
        onlyIn store: SnipLibraryStore?,
        undo: SnipUndoWindow?,
        retainingAttachments: SnipAttachmentRetention?,
        decide: @escaping SnipLibraryDecision
    ) async throws -> SnipLibraryCommandResult

    func transferSnapshot(revision: UInt64) async throws -> SnipLibraryTransferSnapshot

    func previewTransferSnapshot(revision: UInt64) async throws -> SnipLibraryTransferSnapshot

    func mergeTransferSnapshot(
        _ source: SnipLibraryTransferSnapshot,
        transitionID: UUID,
        expectedTargetDigest: Data?
    ) async throws -> SnipLibraryTransferResult

    func previewImport(
        _ source: SnipLibraryTransferSnapshot,
        transitionID: UUID
    ) async throws -> SnipImportPreview

    func applyImport(_ preview: SnipImportPreview) async throws -> SnipImportResult

    func recoverySnapshot(in scope: SnipRecoveryScope) async throws -> SnipRecoverySnapshot

    @discardableResult
    func resolveRecovery(
        _ id: UUID,
        in scope: SnipRecoveryScope,
        choice: SnipRecoveryChoice
    ) async throws -> SnipLibrarySnapshot

    @discardableResult
    func resolveRecovery(
        _ id: UUID,
        in scope: SnipRecoveryScope,
        choice: SnipRecoveryChoice,
        expectation: SnipRecoveryExpectation?
    ) async throws -> SnipLibrarySnapshot

    func archive() async throws -> SnipLibraryArchive
}

/// A library's contents and the recovery scope of the store they came from.
public struct ScopedSnipLibraryRead: Sendable {
    public let snapshot: SnipLibrarySnapshot
    public let recoveryScope: SnipRecoveryScope?

    public init(snapshot: SnipLibrarySnapshot, recoveryScope: SnipRecoveryScope?) {
        self.snapshot = snapshot
        self.recoveryScope = recoveryScope
    }
}

/// A library nothing has read yet. Its store can be replaced before the first read, so only that
/// read can say which recovery scope the contents belong to.
public struct UnreadSnipLibrary: Sendable {
    public let library: any SnipLibrary
    public let read: @Sendable (SnipSortMode) async throws -> ScopedSnipLibraryRead

    public init(
        library: any SnipLibrary,
        read: @escaping @Sendable (SnipSortMode) async throws -> ScopedSnipLibraryRead
    ) {
        self.library = library
        self.read = read
    }

    /// For a library whose store is never replaced.
    public init(library: any SnipLibrary, recoveryScope: SnipRecoveryScope?) {
        self.init(library: library) { sortMode in
            try await library.scopedSnapshot(sortedBy: sortMode, assuming: recoveryScope)
        }
    }
}

/// The files a library's contents are kept in. A library can move to another store while in use.
public struct SnipLibraryStore: Hashable, Sendable {
    private let url: URL

    package init(url: URL) { self.url = url }
}

/// How a saved change affects Undo for deletions.
public struct SnipUndoWindow: Sendable {
    /// Keeps the files of the snips the change removes. The result carries the hold.
    public let holdsRemovedFiles: Bool
    /// Released once the change is saved.
    public let ends: SnipUndoHold?

    public init(holdsRemovedFiles: Bool = false, ends: SnipUndoHold?) {
        self.holdsRemovedFiles = holdsRemovedFiles
        self.ends = ends
    }
}

/// Makes every running copy of the app keep a deletion's files until this is released or the app
/// ends in any way.
public final class SnipUndoHold: Sendable {
    private let onRelease: Mutex<(@Sendable () -> Void)?>

    package init(onRelease: @escaping @Sendable () -> Void) {
        self.onRelease = Mutex(onRelease)
    }

    package func release() {
        let action = onRelease.withLock { action in
            defer { action = nil }
            return action
        }
        action?()
    }

    deinit { release() }
}

/// The library no longer uses the store a command was meant for.
public struct SnipLibraryStoreReplaced: Error {
    package init() {}
}

/// Picks a command from the library it will change.
public typealias SnipLibraryDecision = @Sendable (SnipLibrarySnapshot) throws -> SnipLibraryCommand?

/// Names the attachments to keep, given the library before the change.
public typealias SnipAttachmentRetention = @Sendable (SnipLibrarySnapshot) -> Set<UUID>

public extension SnipLibrary {
    func scopedSnapshot(
        sortedBy sortMode: SnipSortMode, assuming scope: SnipRecoveryScope?
    ) async throws -> ScopedSnipLibraryRead {
        ScopedSnipLibraryRead(snapshot: try await checkedSnapshot(sortedBy: sortMode), recoveryScope: scope)
    }

    /// For a library that no other process opens and that never changes stores, so `store` and `undo`
    /// are ignored.
    func performWithResult(
        sortedBy sortMode: SnipSortMode,
        onlyIn store: SnipLibraryStore?,
        undo: SnipUndoWindow?,
        retainingAttachments: SnipAttachmentRetention?,
        decide: @escaping SnipLibraryDecision
    ) async throws -> SnipLibraryCommandResult {
        let before = try await checkedSnapshot(sortedBy: sortMode)
        guard let command = try decide(before) else {
            return SnipLibraryCommandResult(before: before)
        }
        let update = try await perform(command, sortedBy: sortMode)
        let result = SnipLibraryCommandResult(before: before, update: update)
        if result.didChange, let retainingAttachments {
            _ = try? await perform(
                .pruneAttachments(retaining: retainingAttachments(before)), sortedBy: sortMode
            )
        }
        return result
    }

    func transferSnapshot(revision: UInt64) async throws -> SnipLibraryTransferSnapshot {
        throw SnipLibraryError.transferUnsupported
    }

    func previewTransferSnapshot(revision: UInt64) async throws -> SnipLibraryTransferSnapshot {
        try await transferSnapshot(revision: revision)
    }

    func mergeTransferSnapshot(
        _ source: SnipLibraryTransferSnapshot,
        transitionID: UUID,
        expectedTargetDigest: Data?
    ) async throws -> SnipLibraryTransferResult {
        _ = (source, transitionID, expectedTargetDigest)
        throw SnipLibraryError.transferUnsupported
    }

    func mergeTransferSnapshot(
        _ source: SnipLibraryTransferSnapshot,
        transitionID: UUID
    ) async throws -> SnipLibraryTransferResult {
        try await mergeTransferSnapshot(
            source,
            transitionID: transitionID,
            expectedTargetDigest: nil
        )
    }

    func previewImport(
        _ source: SnipLibraryTransferSnapshot,
        transitionID: UUID
    ) async throws -> SnipImportPreview {
        _ = (source, transitionID)
        throw SnipLibraryError.transferUnsupported
    }

    func applyImport(_ preview: SnipImportPreview) async throws -> SnipImportResult {
        _ = preview
        throw SnipLibraryError.transferUnsupported
    }

    func recoverySnapshot(in scope: SnipRecoveryScope) async throws -> SnipRecoverySnapshot {
        _ = scope
        return .empty
    }

    @discardableResult
    func resolveRecovery(
        _ id: UUID,
        in scope: SnipRecoveryScope,
        choice: SnipRecoveryChoice
    ) async throws -> SnipLibrarySnapshot {
        _ = (id, scope, choice)
        throw SnipLibraryError.recoveryNotFound
    }

    @discardableResult
    func resolveRecovery(
        _ id: UUID,
        in scope: SnipRecoveryScope,
        choice: SnipRecoveryChoice,
        expectation: SnipRecoveryExpectation?
    ) async throws -> SnipLibrarySnapshot {
        // Adapters that cannot check a guard atomically must reject it.
        guard expectation == nil else { throw SnipLibraryError.invalidCommand }
        return try await resolveRecovery(id, in: scope, choice: choice)
    }

    func archive() async throws -> SnipLibraryArchive {
        let snapshot = await snapshot(sortedBy: .manual)
        return SnipLibraryArchive(
            snips: snapshot.snips,
            lists: snapshot.lists,
            seenRequestIDs: Set(snapshot.snips.map(\.requestID)),
            attachmentURLs: snapshot.attachmentURLs
        )
    }
}
