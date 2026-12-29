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
        try? FileManager.default.removeItem(at: url)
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
    guard
      let files = try? FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    else { return changedInTheLastDay(folder) ? nil : [] }
    var ids: Set<UUID> = []
    var isComplete = true
    for file in files {
      let descriptor = open(file.path, O_RDONLY | O_CLOEXEC)
      guard descriptor >= 0 else {
        if changedInTheLastDay(file) { isComplete = false }
        continue
      }
      defer { close(descriptor) }
      if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
        try? FileManager.default.removeItem(at: file)
        continue
      }
      guard errno == EWOULDBLOCK else {
        if changedInTheLastDay(file) { isComplete = false }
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

  /// Something that can't be opened doesn't show whether it's held, so it only counts while it's new.
  /// False when it doesn't exist.
  private static func changedInTheLastDay(_ url: URL) -> Bool {
    guard
      let changed = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    else { return false }
    return abs(changed.timeIntervalSinceNow) < 24 * 60 * 60
  }
}
