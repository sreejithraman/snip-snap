import Foundation
import SnipSnapCore

extension SwiftDataSyncModePersistence.Manifest {
  /// Ends a change whose candidate is active. Only a source shown to be in the candidate is queued
  /// for deletion. Throws, changing nothing, if the candidate is damaged or lost the merge.
  mutating func endSwap(rootURL: URL) throws {
    guard let transition,
      let source = stores.firstIndex(where: { $0.id == transition.sourceStoreID })
    else { throw SyncModePersistenceError.missingStore }
    if try candidateHoldsMerge(of: transition, rootURL: rootURL) {
      stores[source].lifecycle = .deleting
    }
    self.transition = nil
  }

  /// Opening the candidate is not enough: a store that lost its last writes, or was made again,
  /// opens but is empty. False means an earlier build made the change and left no proof of the
  /// merge. The candidate reads correctly, but the source must stay on disk.
  func candidateHoldsMerge(of transition: SyncModeTransition, rootURL: URL) throws -> Bool {
    guard let candidate = stores.first(where: { $0.id == transition.candidateStoreID }) else {
      throw SyncModePersistenceError.missingStore
    }
    let storeURL = rootURL
      .appendingPathComponent(candidate.relativeRoot, isDirectory: true)
      .appendingPathComponent("snips.store", isDirectory: false)
    let library = try SwiftDataSnipLibrary.savedLibrary(at: storeURL)
    let attachmentRoot = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: storeURL)
    // The system may evict downloads, which iCloud still has.
    for attachment in library.snips.flatMap(\.attachments)
    where !attachment.relativePath.hasPrefix("CloudDownloads/") {
      let file = try CloudAttachmentCacheFiles.validatedChild(
        relativePath: attachment.relativePath, root: attachmentRoot
      )
      let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      guard values.isRegularFile == true,
        values.fileSize.map(Int64.init) == attachment.byteCount
      else { throw SnipLibraryError.invalidStore }
    }
    guard transition.savesMergeID else { return false }
    guard library.seenRequestIDs.contains(transition.id) else { throw SnipLibraryError.invalidStore }
    return true
  }
}

extension SwiftDataSyncModePersistence {
  func finishPendingSwap() throws {
    guard manifest.transition?.phase == .swapped else { return }
    var next = manifest
    do {
      try next.endSwap(rootURL: rootURL)
    } catch {
      try? recordAttention(.storageFailure)
      throw error
    }
    // The durable swap already selects the candidate. Let retirement cleanup
    // persist this bookkeeping as roots are removed.
    manifest = next
  }
}
