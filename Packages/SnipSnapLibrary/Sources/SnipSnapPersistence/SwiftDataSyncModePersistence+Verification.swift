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
    let storeURL = try storeURL(of: transition.candidateStoreID, rootURL: rootURL)
    let saved = try SwiftDataSnipLibrary.savedLibrary(at: storeURL)
    let files = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: storeURL)
    guard try saved.state.snips.flatMap(\.attachments).allSatisfy({ try Self.isKept($0, in: files) })
    else { throw SnipLibraryError.invalidStore }
    guard transition.savesMergeID else { return false }
    guard saved.state.seenRequestIDs.contains(transition.id) else {
      throw SnipLibraryError.invalidStore
    }
    // A pending review can name a file that was gone before the change. Only a file that the source
    // still has was lost on the way.
    let sourceFiles = SwiftDataSnipLibrary.attachmentRootURL(
      forStoreURL: try self.storeURL(of: transition.sourceStoreID, rootURL: rootURL))
    for file in saved.pendingReviewFiles where try !Self.isKept(file, in: files) {
      let source = sourceFiles.appendingPathComponent(file.relativePath)
      guard !FileManager.default.fileExists(atPath: source.path) else {
        throw SnipLibraryError.invalidStore
      }
    }
    return true
  }

  private func storeURL(of id: UUID, rootURL: URL) throws -> URL {
    guard let store = stores.first(where: { $0.id == id }) else {
      throw SyncModePersistenceError.missingStore
    }
    return rootURL
      .appendingPathComponent(store.relativeRoot, isDirectory: true)
      .appendingPathComponent("snips.store", isDirectory: false)
  }

  /// Whether the whole file is there. The system may evict downloads, which iCloud still has.
  private static func isKept(_ attachment: SnipAttachment, in root: URL) throws -> Bool {
    guard !attachment.relativePath.hasPrefix("CloudDownloads/") else { return true }
    guard FileManager.default.fileExists(atPath: root.path) else { return false }
    let file = try CloudAttachmentCacheFiles.validatedChild(
      relativePath: attachment.relativePath, root: root
    )
    guard FileManager.default.fileExists(atPath: file.path) else { return false }
    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    return values.isRegularFile == true && values.fileSize.map(Int64.init) == attachment.byteCount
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
