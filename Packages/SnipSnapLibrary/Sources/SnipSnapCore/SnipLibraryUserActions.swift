import Foundation

public struct SnipLibraryCommandResult: Sendable {
  public let before: SnipLibrarySnapshot
  public let update: SnipLibraryUpdate
  public let didChange: Bool

  public init(before: SnipLibrarySnapshot, update: SnipLibraryUpdate) {
    self.before = before
    self.update = update
    didChange = before != update.snapshot
  }

  /// No command ran.
  public init(before: SnipLibrarySnapshot) {
    self.before = before
    update = SnipLibraryUpdate(snapshot: before, outcome: .none)
    didChange = false
  }
}

public protocol SnipLibraryUserActions: Sendable {
  func performWithResult(
    sortedBy sortMode: SnipSortMode,
    decide: @escaping SnipLibraryDecision
  ) async throws -> SnipLibraryCommandResult

  func deleteWithResult(
    ids: Set<UUID>,
    token: UUID,
    expectation: SnipLibraryExpectation?,
    sortedBy sortMode: SnipSortMode
  ) async throws -> SnipLibraryCommandResult

  func restoreDeletion(
    token: UUID,
    sortedBy sortMode: SnipSortMode
  ) async throws -> SnipLibraryUpdate?

  func discardDeletion(token: UUID, sortedBy sortMode: SnipSortMode) async

  func previewImport(backupURL: URL) async throws -> SnipImportPreview

  func applyImport(
    _ preview: SnipImportPreview,
    sortedBy sortMode: SnipSortMode
  ) async throws -> SnipImportResult

}

public extension SnipLibraryUserActions {
  func performWithResult(
    command: SnipLibraryCommand,
    sortedBy sortMode: SnipSortMode
  ) async throws -> SnipLibraryCommandResult {
    try await performWithResult(sortedBy: sortMode) { _ in command }
  }
}

public typealias SnipBackupImportPreviewer = @Sendable (
  _ backupURL: URL,
  _ target: any SnipLibrary
) async throws -> SnipImportPreview

public typealias SnipLibraryUserActionsFactory = @Sendable (
  _ library: any SnipLibrary
) -> any SnipLibraryUserActions

public actor DirectSnipLibraryUserActions: SnipLibraryUserActions {
  private struct PendingDeletion: Sendable {
    let token: UUID
    let snips: [Snip]
  }

  private let library: any SnipLibrary
  private let previewBackupImport: SnipBackupImportPreviewer
  private var pendingDeletion: PendingDeletion?
  private var mutationInProgress = false
  private var mutationWaiters: [CheckedContinuation<Void, Never>] = []

  public init(
    library: any SnipLibrary,
    previewBackupImport: @escaping SnipBackupImportPreviewer = { _, _ in
      throw SnipLibraryError.transferUnsupported
    }
  ) {
    self.library = library
    self.previewBackupImport = previewBackupImport
  }

  public func performWithResult(
    sortedBy sortMode: SnipSortMode,
    decide: @escaping SnipLibraryDecision
  ) async throws -> SnipLibraryCommandResult {
    await acquireMutation()
    defer { releaseMutation() }
    let result = try await library.performWithResult(
      sortedBy: sortMode, retainingAttachments: { _ in [] }, decide: decide
    )
    if result.didChange { pendingDeletion = nil }
    return result
  }

  public func deleteWithResult(
    ids: Set<UUID>,
    token: UUID,
    expectation: SnipLibraryExpectation? = nil,
    sortedBy sortMode: SnipSortMode
  ) async throws -> SnipLibraryCommandResult {
    await acquireMutation()
    defer { releaseMutation() }
    let deletion = SnipLibraryCommand.delete(ids: ids)
    let command = expectation.map { SnipLibraryCommand.guarded(expectation: $0, command: deletion) }
      ?? deletion
    let deletedSnips: @Sendable (SnipLibrarySnapshot) -> [Snip] = { before in
      before.snips.filter { ids.contains($0.id) }
    }
    let result = try await library.performWithResult(
      sortedBy: sortMode,
      retainingAttachments: { Set(deletedSnips($0).flatMap(\.attachments).map(\.id)) },
      decide: { _ in command }
    )
    if result.didChange {
      let deleted = deletedSnips(result.before)
      pendingDeletion = deleted.isEmpty ? nil : PendingDeletion(token: token, snips: deleted)
    }
    return result
  }

  public func restoreDeletion(
    token: UUID,
    sortedBy sortMode: SnipSortMode
  ) async throws -> SnipLibraryUpdate? {
    await acquireMutation()
    defer { releaseMutation() }
    guard let pendingDeletion, pendingDeletion.token == token else { return nil }
    self.pendingDeletion = nil
    do {
      return try await library.performWithResult(
        sortedBy: sortMode, retainingAttachments: { _ in [] },
        decide: { _ in .restore(snips: pendingDeletion.snips) }
      ).update
    } catch {
      if self.pendingDeletion == nil {
        self.pendingDeletion = pendingDeletion
      }
      throw error
    }
  }

  public func discardDeletion(token: UUID, sortedBy sortMode: SnipSortMode) async {
    await acquireMutation()
    defer { releaseMutation() }
    guard pendingDeletion?.token == token else { return }
    await discardPendingDeletion(sortedBy: sortMode)
  }

  public func previewImport(backupURL: URL) async throws -> SnipImportPreview {
    try await previewBackupImport(backupURL, library)
  }

  public func applyImport(
    _ preview: SnipImportPreview,
    sortedBy sortMode: SnipSortMode
  ) async throws -> SnipImportResult {
    await acquireMutation()
    defer { releaseMutation() }
    let applied = try await library.applyImport(preview)
    await discardPendingDeletion(sortedBy: sortMode)
    return SnipImportResult(
      snapshot: try await library.checkedSnapshot(sortedBy: sortMode),
      addedSnipCount: applied.addedSnipCount,
      recoveredSnipCount: applied.recoveredSnipCount
    )
  }

  private func acquireMutation() async {
    guard mutationInProgress else {
      mutationInProgress = true
      return
    }
    await withCheckedContinuation { mutationWaiters.append($0) }
  }

  private func releaseMutation() {
    guard !mutationWaiters.isEmpty else {
      mutationInProgress = false
      return
    }
    mutationWaiters.removeFirst().resume()
  }

  private func discardPendingDeletion(sortedBy sortMode: SnipSortMode) async {
    pendingDeletion = nil
    _ = try? await library.perform(.pruneAttachments(retaining: []), sortedBy: sortMode)
  }
}
