import Darwin
import Foundation
import SnipSnapCore

/// The files that undoing a deletion needs, written beside the store because each running copy of the
/// Mac app cleans up files without seeing another copy's Undo. A record counts while the app that
/// wrote it holds its file lock, which the system drops however that app ends. Records are written
/// and read under the store lock, so no cleanup sees one before it's complete and locked. Missing
/// fields count as empty and unknown ones are ignored, so a later version can add more.
struct PendingUndoRecord: Codable {
  var attachmentIDs: [UUID]?

  /// Nil when there is nothing to keep or the record can't be written. The deletion still goes ahead.
  static func hold(filesOf deleted: [Snip], besideStoreAt storeURL: URL) -> SnipUndoHold? {
    // Only the Mac app can run twice, and iOS ends a suspended app that holds a file lock.
    #if os(macOS)
      let ids = Set(deleted.flatMap(\.attachments).flatMap { [$0.id, $0.folderID ?? $0.id] })
      guard !ids.isEmpty,
        let data = try? JSONEncoder().encode(PendingUndoRecord(attachmentIDs: Array(ids)))
      else { return nil }
      let folder = folder(besideStoreAt: storeURL)
      try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let url = folder.appendingPathComponent("\(UUID().uuidString).json")
      let descriptor = open(url.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
      guard descriptor >= 0 else { return nil }
      let hold = SnipUndoHold {
        unlink(url.path)
        close(descriptor)
      }
      guard flock(descriptor, LOCK_EX | LOCK_NB) == 0,
        (try? FileHandle(fileDescriptor: descriptor).write(contentsOf: data)) != nil
      else { return nil }
      return hold
    #else
      return nil
    #endif
  }

  /// Nil while a held record can't be read, since it could name any file. Removes abandoned records.
  static func heldAttachmentIDs(besideStoreAt storeURL: URL) -> Set<UUID>? {
    let folder = folder(besideStoreAt: storeURL)
    let opened = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard opened >= 0 else { return mayBeHeld(folder, failure: errno) ? nil : [] }
    close(opened)
    guard
      let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    else { return nil }
    var ids: Set<UUID> = []
    var isComplete = true
    for file in files
    where file.pathExtension == "json" && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
      let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard descriptor >= 0 else {
        if mayBeHeld(file, failure: errno) { isComplete = false }
        continue
      }
      defer { close(descriptor) }
      if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
        unlink(file.path)
        continue
      }
      let failure = errno
      guard failure == EWOULDBLOCK else {
        if mayBeHeld(file, failure: failure) { isComplete = false }
        continue
      }
      let record = (try? FileHandle(fileDescriptor: descriptor).readToEnd()).flatMap {
        try? JSONDecoder().decode(PendingUndoRecord.self, from: $0)
      }
      if let record { ids.formUnion(record.attachmentIDs ?? []) } else { isComplete = false }
    }
    return isComplete ? ids : nil
  }

  private static func folder(besideStoreAt storeURL: URL) -> URL {
    storeURL.deletingLastPathComponent().appendingPathComponent("PendingUndo", isDirectory: true)
  }

  /// Whether something that couldn't be opened or locked could still be held. A failure that can pass,
  /// such as too many open files, says nothing. One that won't pass counts for a day after the last
  /// change, so it can't stop cleanup for good.
  private static func mayBeHeld(_ url: URL, failure: Int32) -> Bool {
    switch failure {
    case ENOENT: return false
    case EACCES, EPERM, ENOTDIR, ELOOP, ENOTSUP, EOPNOTSUPP:
      let changed = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
      return changed.map { abs($0.timeIntervalSinceNow) < 24 * 60 * 60 } ?? true
    default: return true
    }
  }
}
