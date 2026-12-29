import Foundation
import SnipSnapCore

extension SwiftDataSyncModePersistence {
  /// Ends a change whose new store is already active, and queues the old store for deletion. If
  /// the new store can't be shown to hold the library, the old store and the change both stay.
  func finishPendingSwap() throws {
    guard let transition = manifest.transition, transition.phase == .swapped else { return }
    do {
      try requireMergedCandidate(of: transition)
    } catch {
      try? recordAttention(.storageFailure)
      throw error
    }
    var next = manifest
    next.transition = nil
    next.stores[try storeIndex(id: transition.sourceStoreID)].lifecycle = .deleting
    // The durable swap already selects the candidate. Let retirement cleanup
    // persist this bookkeeping as roots are removed.
    manifest = next
  }

  func requireMergedCandidate(of transition: SyncModeTransition) throws {
    guard let candidate = store(id: transition.candidateStoreID),
      let source = store(id: transition.sourceStoreID)
    else { throw SyncModePersistenceError.missingStore }
    try Self.requireMergedLibrary(
      at: storeFileURL(candidate), from: storeFileURL(source), transitionID: transition.id
    )
  }

  /// Throws unless the candidate reads correctly and holds what the change merged into it. Opening
  /// is not enough: a store that lost its last writes, or was made again, opens but is empty.
  static func requireMergedLibrary(
    at candidateURL: URL, from sourceURL: URL, transitionID: UUID
  ) throws {
    let candidate = try SwiftDataSnipLibrary.savedLibrary(at: candidateURL)
    let attachmentRoot = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: candidateURL)
    for attachment in candidate.snips.flatMap(\.attachments)
    where !attachment.relativePath.hasPrefix("CloudDownloads/") {
      let file = try CloudAttachmentCacheFiles.validatedChild(
        relativePath: attachment.relativePath, root: attachmentRoot
      )
      guard FileManager.default.fileExists(atPath: file.path) else {
        throw SnipLibraryError.invalidStore
      }
    }
    // The merge saves the change's ID together with the library.
    if candidate.seenRequestIDs.contains(transitionID) { return }

    // Earlier builds didn't save it. A store keeps the request ID of every snip it ever held, so
    // snips deleted since the swap still count.
    guard FileManager.default.fileExists(atPath: sourceURL.path) else { return }
    let source = try SwiftDataSnipLibrary.savedLibrary(at: sourceURL)
    let holdsSource = source.snips.isEmpty
      ? Set(source.lists.map(\.id)).isSubset(of: candidate.lists.map(\.id))
      : candidate.seenRequestIDs.isSuperset(of: source.snips.map(\.requestID))
    guard holdsSource else { throw SnipLibraryError.invalidStore }
  }
}
