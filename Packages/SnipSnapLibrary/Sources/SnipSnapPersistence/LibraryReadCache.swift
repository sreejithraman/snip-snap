import Darwin
import Foundation
import Synchronization

/// Which contents a store's files hold. Any write to either file, a checkpoint, or another file at
/// the same path gives a different revision.
struct StoreFileRevision: Equatable, Sendable {
  struct File: Equatable, Sendable {
    enum Status {
      case found(File), missing, unknown

      init(_ path: String) {
        var info = stat()
        if stat(path, &info) == 0 {
          self = .found(File(info))
        } else {
          self = errno == ENOENT ? .missing : .unknown
        }
      }
    }

    let device: Int32
    let inode: UInt64
    let size: Int64
    let modified: [Int]
    let changed: [Int]

    private init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
      changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }

    func isSameFile(as other: File) -> Bool { device == other.device && inode == other.inode }

    /// Some disks keep times in whole seconds or milliseconds. Two saves can share such a time.
    var hasFineTimes: Bool { modified[1] % 1_000_000 != 0 }
  }

  let main: File
  /// The write-ahead log, or nil while it is missing or empty. Opening a store makes an empty one.
  let log: File?

  /// Nil when the files can't show which contents they hold, so a read must not be reused.
  init?(storeURL: URL) {
    guard case .found(let main) = File.Status(storeURL.path), main.hasFineTimes else { return nil }
    self.main = main
    switch File.Status(storeURL.path + "-wal") {
    case .missing: log = nil
    case .found(let file) where file.size == 0: log = nil
    case .found(let file) where file.hasFineTimes: log = file
    case .found, .unknown: return nil
    }
  }
}

/// The last library read, for as long as its store files stay exactly as they were.
///
/// Sync mode opens a new library for each action, so those libraries share one cache.
package final class LibraryReadCache: Sendable {
  private struct Entry: Sendable {
    let loaded: SwiftDataSnipLibrary.LoadedStore
    let isPrepared: Bool
  }

  private let entry = Mutex<Entry?>(nil)
  private let intactRows = Mutex<StoreFileRevision?>(nil)

  package init() {}

  func read(at revision: StoreFileRevision?, preparedOnly: Bool) -> SwiftDataSnipLibrary.LoadedStore? {
    guard let revision, let entry = entry.withLock({ $0 }), entry.loaded.revision == revision,
      entry.isPrepared || !preparedOnly
    else { return nil }
    return entry.loaded
  }

  /// Keeps a read made under the store lock. A read with no revision is not kept.
  func keep(_ loaded: SwiftDataSnipLibrary.LoadedStore, isPrepared: Bool) {
    guard loaded.revision != nil else { return }
    entry.withLock { $0 = Entry(loaded: loaded, isPrepared: isPrepared) }
  }

  /// Whether these exact files were checked and every row has its own ID.
  func hasIntactRows(at revision: StoreFileRevision?) -> Bool {
    revision != nil && intactRows.withLock { $0 } == revision
  }

  func keepIntactRows(at revision: StoreFileRevision?) {
    intactRows.withLock { $0 = revision }
  }
}

/// One open library's use of a cache.
struct LibraryReadReuse {
  let cache: LibraryReadCache
  private let storeURL: URL
  /// The file this library opened. An open library keeps reading that file after another one
  /// replaces it, so its reads must not be kept for, or answered from, the replacement.
  private let openedFile: StoreFileRevision.File?

  /// Make this under the store lock that opened the store.
  init(cache: LibraryReadCache, storeURL: URL) {
    self.cache = cache
    self.storeURL = storeURL
    switch StoreFileRevision.File.Status(storeURL.path) {
    case .found(let file): openedFile = file
    case .missing, .unknown: openedFile = nil
    }
  }

  /// Take this under the store lock, before the read it describes.
  func revision() -> StoreFileRevision? {
    guard let openedFile, let revision = StoreFileRevision(storeURL: storeURL),
      revision.main.isSameFile(as: openedFile)
    else { return nil }
    return revision
  }
}
