import Foundation
import SnipSnapCore
import Synchronization

extension SwiftDataSyncModePersistence {
  package func activeLibrary() async throws -> any SnipLibrary {
    let initial = try await managedSnapshot(sortedBy: .chronological).snapshot
    return ModeManagedSnipLibrary(persistence: self, lastKnown: initial)
  }

  nonisolated package var hasHeldDeletes: Bool { heldDeletes.isHolding }

  /// For the last sync before a change of library, which ends every Undo.
  nonisolated package func pauseHeldDeletes(_ paused: Bool) { heldDeletes.setPaused(paused) }

  /// The active library, read on first use. A failed first read shows an empty
  /// library and records store-read attention; it never shows another store.
  nonisolated package func lazyActiveLibrary() -> any SnipLibrary {
    ModeManagedSnipLibrary(persistence: self, lastKnown: nil)
  }

  /// The active library for a caller that makes its own first read.
  nonisolated package func unreadActiveLibrary() -> UnreadSnipLibrary {
    let library = ModeManagedSnipLibrary(persistence: self, lastKnown: nil)
    return UnreadSnipLibrary(library: library) {
      try await library.scopedSnapshot(sortedBy: $0, assuming: nil)
    }
  }

  package func activeCloudMutation(storeID: UUID) throws -> SyncModeActiveMutation {
    guard storeID == manifest.activeStoreID, store(id: storeID)?.kind == .iCloudSync,
      manifest.attentionReason != .namespaceChanged
    else {
      throw SyncModePersistenceError.namespaceMismatch
    }
    return SyncModeActiveMutation(persistence: self, storeID: storeID)
  }

  func performActiveCloudMutation<Value: Sendable>(
    storeID: UUID,
    _ operation: @Sendable () async throws -> Value
  ) async throws -> Value {
    try resolveActivationWrite()
    guard storeID == manifest.activeStoreID,
      store(id: storeID)?.kind == .iCloudSync, manifest.attentionReason != .namespaceChanged
    else { throw SyncModePersistenceError.namespaceMismatch }
    guard manifest.transition == nil else { throw SyncModePersistenceError.transitionInProgress }
    guard !activeStoreBusy else { throw SyncModePersistenceError.transitionInProgress }
    activeStoreActivity = .cloudMutation
    defer { activeStoreActivity = nil }
    activeStoreRevision += 1
    return try await operation()
  }

  // Some operations use a different SwiftData actor and suspend. The in-process
  // gate orders writes, and this guard keeps store replacements out of those turns.
  func beginStoreReplacement() throws {
    guard !activeStoreBusy else { throw SyncModePersistenceError.transitionInProgress }
    activeStoreActivity = .replacement
  }

  func finishStoreReplacement() {
    activeStoreActivity = nil
  }

  fileprivate func managedSnapshot(
    sortedBy: SnipSortMode
  ) async throws -> (snapshot: SnipLibrarySnapshot, store: SyncModeStore) {
    try await finishLegacyAccountCopy()
    try await readHook()
    try resolveActivationWrite()
    while true {
      let storeID = manifest.activeStoreID
      let snapshot = try await libraryForOneOperation(storeID: storeID)
        .checkedSnapshot(sortedBy: sortedBy)
      // The active store can be replaced during the read, for example by an account change.
      if storeID == manifest.activeStoreID {
        guard let store = store(id: storeID) else { throw SyncModePersistenceError.missingStore }
        return (snapshot, store)
      }
    }
  }

  fileprivate func managedArchive() async throws -> SnipLibraryArchive {
    try await finishLegacyAccountCopy()
    try await readHook()
    try resolveActivationWrite()
    return try await libraryForOneOperation(storeID: manifest.activeStoreID).archive()
  }

  /// Recovery rows don't show whether the library itself can be read. While a failed read is on
  /// record, this read also checks the library, so it can prove the store recovered.
  fileprivate func managedRecoverySnapshot(
    in scope: SnipRecoveryScope
  ) async throws -> (recovery: SnipRecoverySnapshot, checkedLibrary: Bool) {
    try await finishLegacyAccountCopy()
    try await readHook()
    try resolveActivationWrite()
    let checksLibrary = manifest.attentionReason == .storeReadFailed
    let library = try checksLibrary
      ? libraryForTransition(storeID: manifest.activeStoreID)
      : libraryForOneOperation(storeID: manifest.activeStoreID)
    return (try await library.recoverySnapshot(in: scope), checksLibrary)
  }

  fileprivate func managedPerform(
    _ command: SnipLibraryCommand,
    sortedBy: SnipSortMode
  ) async throws -> SnipLibraryUpdate {
    try await managedWrite(readsOnOpen: false) { library in
      try await library.perform(command, sortedBy: sortedBy)
    }
  }

  fileprivate func managedPerformWithResult(
    sortedBy: SnipSortMode,
    onlyIn store: SnipLibraryStore?,
    retainingAttachments: SnipAttachmentRetention?,
    decision: TrackedDecision
  ) async throws -> SnipLibraryCommandResult {
    try await managedWrite(readsOnOpen: false, mayChangeStore: { decision.choseCommand }) { library in
      try await library.performWithResult(
        sortedBy: sortedBy, onlyIn: store, retainingAttachments: retainingAttachments,
        decide: { try decision.make($0) }
      )
    }
  }

  fileprivate func managedResolveRecovery(
    _ id: UUID,
    in scope: SnipRecoveryScope,
    choice: SnipRecoveryChoice,
    expectation: SnipRecoveryExpectation?
  ) async throws -> SnipLibrarySnapshot {
    try await managedWrite { library in
      try await library.resolveRecovery(id, in: scope, choice: choice, expectation: expectation)
    }
  }

  private func managedWrite<Value: Sendable>(
    readsOnOpen: Bool = true,
    mayChangeStore: @escaping @Sendable () -> Bool = { true },
    _ operation: @escaping @Sendable (SwiftDataSnipLibrary) async throws -> Value
  ) async throws -> Value {
    try await finishLegacyAccountCopy()
    if activeStoreActivity == .cloudMutation {
      diagnostics.record(.writeAdmission(.started, reason: .syncBusy))
    }
    return try await activeStoreTurns.withLease {
      try await self.performManagedWrite(
        readsOnOpen: readsOnOpen, mayChangeStore: mayChangeStore, operation
      )
    }
  }

  private func performManagedWrite<Value: Sendable>(
    readsOnOpen: Bool,
    mayChangeStore: @Sendable () -> Bool,
    _ operation: @Sendable (SwiftDataSnipLibrary) async throws -> Value
  ) async throws -> Value {
    try resolveActivationWrite()
    guard !activeStoreBusy else {
      diagnostics.record(.writeAdmission(.failed, reason: .modeChange))
      throw SnipLibraryError.modeTransitionInProgress
    }
    activeStoreActivity = .libraryWrite
    defer {
      // A busy store can't be swapped or copied, so nothing can use the old revision before this.
      if mayChangeStore() { activeStoreRevision += 1 }
      activeStoreActivity = nil
    }
    try await writeHook(.beforeLibraryWrite)
    try Task.checkCancellation()
    let library = try readsOnOpen
      ? libraryForTransition(storeID: manifest.activeStoreID)
      : libraryForOneOperation(storeID: manifest.activeStoreID)
    return try await operation(library)
  }

  fileprivate func managedPreviewImport(
    _ source: SnipLibraryTransferSnapshot,
    transitionID: UUID
  ) async throws -> SnipImportPreview {
    try await libraryForTransition(storeID: manifest.activeStoreID)
      .previewImport(source, transitionID: transitionID)
  }

  fileprivate func managedPreviewTransferSnapshot(
    revision: UInt64
  ) async throws -> SnipLibraryTransferSnapshot {
    try await libraryForTransition(storeID: manifest.activeStoreID)
      .previewTransferSnapshot(revision: revision)
  }

  fileprivate func managedApplyImport(
    _ preview: SnipImportPreview
  ) async throws -> SnipImportResult {
    try await managedWrite { library in
      try await library.applyImport(preview)
    }
  }

  fileprivate func beginManagedReadAttempt() -> UInt64 {
    nextManagedReadAttempt += 1
    return nextManagedReadAttempt
  }

  fileprivate func recordStoreReadFailure(at attempt: UInt64) {
    guard completeManagedReadAttempt(attempt) else { return }
    activeReadFailed = true
    guard manifest.attentionReason == nil || manifest.attentionReason == .storeReadFailed else {
      return
    }
    try? recordAttention(.storeReadFailed)
  }

  fileprivate func clearRecoveredStoreReadFailure(at attempt: UInt64) throws {
    guard completeManagedReadAttempt(attempt) else { return }
    activeReadFailed = false
    guard manifest.attentionReason == .storeReadFailed else { return }
    var next = manifest
    next.attentionReason = nil
    try commit(next)
  }

  private func completeManagedReadAttempt(_ attempt: UInt64) -> Bool {
    guard attempt > latestCompletedManagedReadAttempt else { return false }
    latestCompletedManagedReadAttempt = attempt
    return true
  }
}

/// A decision that remembers how far it got, for the code around the library that runs it.
private final class TrackedDecision: Sendable {
  private struct Progress {
    var wasAsked = false
    var choseCommand = false
  }

  private let progress = Mutex(Progress())
  private let decide: SnipLibraryDecision

  init(_ decide: @escaping SnipLibraryDecision) { self.decide = decide }

  /// The library was read and passed its checks.
  var wasAsked: Bool { progress.withLock { $0.wasAsked } }
  /// Until this is true, the library has nothing to change.
  var choseCommand: Bool { progress.withLock { $0.choseCommand } }

  func make(_ library: SnipLibrarySnapshot) throws -> SnipLibraryCommand? {
    progress.withLock { $0.wasAsked = true }
    let command = try decide(library)
    if command != nil { progress.withLock { $0.choseCommand = true } }
    return command
  }
}

private actor ModeManagedSnipLibrary: SnipLibrary {
  let persistence: SwiftDataSyncModePersistence
  private var lastKnown: SnipLibrarySnapshot?

  init(persistence: SwiftDataSyncModePersistence, lastKnown: SnipLibrarySnapshot?) {
    self.persistence = persistence
    self.lastKnown = lastKnown
  }

  func snapshot(sortedBy sortMode: SnipSortMode) async -> SnipLibrarySnapshot {
    do {
      return try await checkedSnapshot(sortedBy: sortMode)
    } catch {
      if let lastKnown { return lastKnown }
      return SnipLibrarySnapshot(snips: [], lists: [.inbox])
    }
  }

  func checkedSnapshot(sortedBy sortMode: SnipSortMode) async throws -> SnipLibrarySnapshot {
    try await scopedSnapshot(sortedBy: sortMode, assuming: nil).snapshot
  }

  func scopedSnapshot(
    sortedBy sortMode: SnipSortMode, assuming _: SnipRecoveryScope?
  ) async throws -> ScopedSnipLibraryRead {
    let attempt = await persistence.beginManagedReadAttempt()
    let read: (snapshot: SnipLibrarySnapshot, store: SyncModeStore)
    do {
      read = try await persistence.managedSnapshot(sortedBy: sortMode)
    } catch {
      await persistence.recordStoreReadFailure(at: attempt)
      throw error
    }
    lastKnown = read.snapshot
    try await persistence.clearRecoveredStoreReadFailure(at: attempt)
    return ScopedSnipLibraryRead(snapshot: read.snapshot, recoveryScope: read.store.recoveryScope)
  }

  func archive() async throws -> SnipLibraryArchive {
    let attempt = await persistence.beginManagedReadAttempt()
    let archive: SnipLibraryArchive
    do {
      archive = try await persistence.managedArchive()
    } catch {
      await persistence.recordStoreReadFailure(at: attempt)
      throw error
    }
    let state = SnipLibraryState(
      snips: archive.snips,
      lists: archive.lists,
      seenRequestIDs: archive.seenRequestIDs
    )
    lastKnown = SnipLibrarySnapshot(
      snips: state.allSnips(sortMode: .manual),
      lists: state.allLists(),
      attachmentURLs: archive.attachmentURLs
    )
    try await persistence.clearRecoveredStoreReadFailure(at: attempt)
    return archive
  }

  func perform(
    _ command: SnipLibraryCommand,
    sortedBy sortMode: SnipSortMode
  ) async throws -> SnipLibraryUpdate {
    let update = try await persistence.managedPerform(command, sortedBy: sortMode)
    lastKnown = update.snapshot
    return update
  }

  func holdDeletes(of snipIDs: Set<UUID>, for undo: UUID) {
    persistence.heldDeletes.hold(snipIDs, for: undo)
  }

  func releaseDeletes(for undo: UUID) -> Bool { persistence.heldDeletes.release(undo) }

  func performWithResult(
    sortedBy sortMode: SnipSortMode,
    onlyIn store: SnipLibraryStore?,
    retainingAttachments: SnipAttachmentRetention?,
    decide: @escaping SnipLibraryDecision
  ) async throws -> SnipLibraryCommandResult {
    let attempt = await persistence.beginManagedReadAttempt()
    let decision = TrackedDecision(decide)
    let result: SnipLibraryCommandResult
    do {
      result = try await persistence.managedPerformWithResult(
        sortedBy: sortMode, onlyIn: store, retainingAttachments: retainingAttachments, decision: decision
      )
    } catch {
      if decision.wasAsked {
        try? await persistence.clearRecoveredStoreReadFailure(at: attempt)
      } else if !(error is CancellationError), !(error is SnipLibraryStoreReplaced),
        error as? SnipLibraryError != .modeTransitionInProgress
      {
        // The store may be unreadable. A read settles that and records it.
        _ = try? await checkedSnapshot(sortedBy: sortMode)
      }
      throw error
    }
    lastKnown = result.update.snapshot
    // The change is saved, so failing to update the read health can't fail the command.
    try? await persistence.clearRecoveredStoreReadFailure(at: attempt)
    return result
  }

  func recoverySnapshot(in scope: SnipRecoveryScope) async throws -> SnipRecoverySnapshot {
    let attempt = await persistence.beginManagedReadAttempt()
    let read: (recovery: SnipRecoverySnapshot, checkedLibrary: Bool)
    do {
      read = try await persistence.managedRecoverySnapshot(in: scope)
    } catch {
      await persistence.recordStoreReadFailure(at: attempt)
      throw error
    }
    if read.checkedLibrary { try await persistence.clearRecoveredStoreReadFailure(at: attempt) }
    return read.recovery
  }

  func resolveRecovery(
    _ id: UUID,
    in scope: SnipRecoveryScope,
    choice: SnipRecoveryChoice
  ) async throws -> SnipLibrarySnapshot {
    try await resolveRecovery(id, in: scope, choice: choice, expectation: nil)
  }

  func resolveRecovery(
    _ id: UUID,
    in scope: SnipRecoveryScope,
    choice: SnipRecoveryChoice,
    expectation: SnipRecoveryExpectation?
  ) async throws -> SnipLibrarySnapshot {
    let snapshot = try await persistence.managedResolveRecovery(
      id, in: scope, choice: choice, expectation: expectation)
    lastKnown = snapshot
    return snapshot
  }

  func previewTransferSnapshot(revision: UInt64) async throws -> SnipLibraryTransferSnapshot {
    try await persistence.managedPreviewTransferSnapshot(revision: revision)
  }

  func previewImport(
    _ source: SnipLibraryTransferSnapshot,
    transitionID: UUID
  ) async throws -> SnipImportPreview {
    try await persistence.managedPreviewImport(source, transitionID: transitionID)
  }

  func applyImport(_ preview: SnipImportPreview) async throws -> SnipImportResult {
    let result = try await persistence.managedApplyImport(preview)
    lastKnown = result.snapshot
    return result
  }
}
