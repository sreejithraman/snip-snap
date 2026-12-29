import Foundation
import SnipSnapCore

/// The files that undoing a deletion needs, written beside the store because each running copy of the
/// Mac app cleans up files without seeing another copy's Undo. Every read and write holds the store
/// lock; ending an Undo only removes its record. Missing fields count as empty and unknown ones are
/// ignored, so a later version can add more.
struct PendingUndoRecord: Codable {
  /// A crash leaves its record behind. Undo has no time limit of its own, so this is generous.
  static let lifetime: TimeInterval = 24 * 60 * 60

  var created: Date?
  var attachmentIDs: [UUID]?

  /// If this fails, the deletion still goes ahead.
  static func write(for deleted: [Snip], to url: URL) {
    #if os(macOS)
      let ids = Set(deleted.flatMap(\.attachments).flatMap { [$0.id, $0.folderID ?? $0.id] })
      guard !ids.isEmpty,
        let data = try? JSONEncoder().encode(PendingUndoRecord(created: Date(), attachmentIDs: Array(ids)))
      else { return }
      try? FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? data.write(to: url, options: .atomic)
    #endif
  }

  /// Nil while a record can't be read, since it could name any file. Removes expired records.
  static func attachmentIDs(besideStoreAt storeURL: URL, now: Date = Date()) -> Set<UUID>? {
    let folder = SnipLibraryStore(url: storeURL).undoRecordURL(for: UUID()).deletingLastPathComponent()
    let files: [URL]
    do {
      files = try FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    } catch CocoaError.fileReadNoSuchFile {
      return []
    } catch {
      return nil
    }
    var ids: Set<UUID> = []
    var isComplete = true
    for file in files {
      let record = (try? Data(contentsOf: file)).flatMap {
        try? JSONDecoder().decode(PendingUndoRecord.self, from: $0)
      }
      // Without either date, the file is gone: its Undo has just ended.
      guard let written = record?.created ?? modificationDate(of: file) else { continue }
      // A date in the future comes from a clock that was wrong.
      guard abs(written.timeIntervalSince(now)) < lifetime else {
        try? FileManager.default.removeItem(at: file)
        continue
      }
      if let record { ids.formUnion(record.attachmentIDs ?? []) } else { isComplete = false }
    }
    return isComplete ? ids : nil
  }

  private static func modificationDate(of file: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
  }
}
