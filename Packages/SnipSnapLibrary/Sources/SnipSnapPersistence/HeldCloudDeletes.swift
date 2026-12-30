import Foundation
import SnipSnapCore
import Synchronization

/// Deletes that iCloud must not get while their Undo is open, because a file of the snip is only
/// there (ADR 0023). They're kept in memory: a relaunch ends Undo, so the delete can go then.
///
/// Sync mode opens a new library for each action, so those libraries share one of these.
package final class HeldCloudDeletes: Sendable {
  private struct Hold {
    let requested: Set<UUID>
    /// Set when the delete is saved. Until then the snips still exist, so nothing can delete them.
    var saved: (store: SnipLibraryStore, snipIDs: Set<UUID>)?
  }

  private let holds = Mutex<[UUID: Hold]>([:])
  private let paused = Mutex(false)
  private let waitEnded = Mutex(false)

  package init() {}

  func hold(_ snipIDs: Set<UUID>, for undo: UUID) {
    holds.withLock { $0[undo] = Hold(requested: snipIDs) }
  }

  /// Narrows each new hold to the snips that need it. Call this before the delete is saved.
  func save(needed: Set<UUID>, removed: Set<UUID>, in store: SnipLibraryStore) {
    holds.withLock { holds in
      for (undo, hold) in holds where hold.saved == nil && !hold.requested.isDisjoint(with: removed) {
        holds[undo]?.saved = (store, hold.requested.intersection(needed))
      }
    }
  }

  /// Returns whether a delete was waiting.
  func release(_ undo: UUID) -> Bool {
    holds.withLock { holds in
      guard holds.removeValue(forKey: undo)?.saved?.snipIDs.isEmpty == false else { return false }
      waitEnded.withLock { $0 = true }
      return true
    }
  }

  /// Returns whether a wait ended since the last call. The end is noted before a plan can include its deletes.
  func takeEndedWait() -> Bool {
    waitEnded.withLock { ended in
      defer { ended = false }
      return ended
    }
  }

  var isHolding: Bool {
    holds.withLock { $0.values.contains { $0.saved?.snipIDs.isEmpty == false } }
  }

  /// While paused, sync sends the deletes that were waiting.
  func setPaused(_ value: Bool) {
    paused.withLock { $0 = value }
    if value { waitEnded.withLock { $0 = true } }
  }

  func snipIDs(in store: SnipLibraryStore) -> Set<UUID> {
    if paused.withLock({ $0 }) { return [] }
    return holds.withLock { holds in
      holds.values.reduce(into: []) { ids, hold in
        if let saved = hold.saved, saved.store == store { ids.formUnion(saved.snipIDs) }
      }
    }
  }
}
