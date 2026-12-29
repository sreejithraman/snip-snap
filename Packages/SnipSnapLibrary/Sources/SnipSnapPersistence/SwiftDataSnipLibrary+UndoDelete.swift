import Foundation
import SnipSnapCore
import SwiftData

/// A deleted snip's files wait in the attachment root until Undo ends, where one retention rule
/// covers them all. iCloud may be deleting the originals, so Undo brings the files back as new ones.
extension SwiftDataSnipLibrary {
  /// Copies the downloaded files of removed snips to where added files already are, and returns
  /// what it created. A failed copy doesn't stop the deletion.
  func keepRemovedDownloads(
    from before: LoadedStore, to after: SnipLibraryState, context: ModelContext
  ) -> [URL] {
    let remaining = Set(after.snips.map(\.id))
    let used = Set(after.snips.flatMap(\.attachments).map(\.id))
    let downloads = before.state.snips.filter { !remaining.contains($0.id) }.flatMap(\.attachments)
      .filter { !used.contains($0.id) && $0.relativePath.hasPrefix("CloudDownloads/") }
    guard !downloads.isEmpty,
      let publications = try? context.fetch(FetchDescriptor<StoredCloudAttachmentPublication>())
    else { return [] }
    let published = Dictionary(
      publications.map { ($0.attachmentID, $0) }, uniquingKeysWith: { first, _ in first })
    var created: [URL] = []
    for file in downloads {
      guard let row = published[file.id],
        let source = try? attachmentURL(relativePath: file.relativePath),
        let copy = try? copyCloudAttachmentToDurableStorage(
          attachmentID: file.id, fileName: file.fileName, source: source,
          expectedByteCount: row.byteCount, expectedSHA256: row.sha256,
          storedAttachments: before.rows.attachments)
      else { continue }
      if case .created(_, let rollback) = copy { created.append(rollback) }
    }
    return created
  }

  /// Gives each file of a deleted snip a new identity and its own copy of the bytes, unless
  /// nothing can be deleting the original or its bytes aren't here. A failed copy keeps the
  /// original, so it never stops the snip from coming back.
  /// A snip that is already back gets only the files it came back without.
  /// An open version choice shares its file with the snip, so it follows the snip's new file.
  func renewingFiles(
    of deleted: [Snip], in snips: [Snip], context: ModelContext, createdFolders: inout [URL]
  ) throws -> [Snip] {
    // Without sync, nothing else can delete a file.
    guard try context.fetchCount(FetchDescriptor<StoredCloudFullEnrollment>()) > 0 else { return deleted }
    let present = Dictionary(snips.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let livePaths = Dictionary(
      snips.flatMap(\.attachments).map { ($0.id, $0.relativePath) }, uniquingKeysWith: { first, _ in first })
    let publications = Dictionary(
      grouping: try context.fetch(FetchDescriptor<StoredCloudAttachmentPublication>()), by: \.attachmentID)
    let snipKind = CloudEntityKind.snip.rawValue
    let queued = Set(try context.fetch(FetchDescriptor<StoredCloudPendingDelete>(
      predicate: #Predicate { $0.kind == snipKind }
    )).map(\.domainID))
    let deletedIDs = deleted.map(\.id)
    let accepted = Set(try context.fetch(FetchDescriptor<StoredCloudEntityRecord>(
      predicate: #Predicate { $0.kind == snipKind && deletedIDs.contains($0.domainID) }
    )).map(\.domainID))

    var replacements: [UUID: SnipAttachment] = [:]
    let restored = deleted.map { snip -> Snip in
      var restored = snip
      if let current = present[snip.id] {
        restored.attachments = snip.attachments.compactMap { file in
          // A file that sync still tracks, or that returned under another ID, needs no copy.
          guard livePaths[file.id] == nil, publications[file.id] == nil,
            !current.attachments.contains(where: {
              $0.fileName == file.fileName && $0.byteCount == file.byteCount
            })
          else { return nil }
          let renewed = renew(file, livePath: nil, createdFolders: &createdFolders)
          replacements[file.id] = renewed
          return renewed
        }
        return restored
      }
      let snipUntouched = accepted.contains(snip.id) && !queued.contains(snip.id)
      restored.attachments = snip.attachments.map { file in
        let published = publications[file.id] ?? []
        let fileUntouched = !published.isEmpty
          && published.allSatisfy { $0.lifecycle.isLocallyPresent && $0.snipID == snip.id }
        let livePath = livePaths[file.id]
        if !(snipUntouched && fileUntouched),
          let renewed = renew(file, livePath: livePath, createdFolders: &createdFolders)
        {
          if livePath == nil { replacements[file.id] = renewed }
          return renewed
        }
        var file = file
        file.relativePath = livePath ?? file.relativePath
        return file
      }
      return restored
    }
    if !replacements.isEmpty {
      try Self.updateRecoveryAttachments(
        events: try context.fetch(FetchDescriptor<StoredCloudRecoveryEvent>())
      ) { file in file = replacements[file.id] ?? file }
    }
    return restored
  }

  /// Nil when the bytes aren't here. The same ID, where the bytes are now, when they can't be copied.
  private func renew(
    _ file: SnipAttachment, livePath: String?, createdFolders: inout [URL]
  ) -> SnipAttachment? {
    guard let bytes = localBytes(of: file, livePath: livePath) else { return nil }
    guard let copy = try? prepareAttachments([bytes.url], currentSnips: []),
      var renewed = copy.attachments.first
    else {
      var file = file
      file.relativePath = bytes.path
      return file
    }
    createdFolders += copy.createdDirectories
    renewed.fileName = file.fileName
    renewed.contentType = file.contentType
    return renewed
  }

  /// Where the file's bytes are now: a snip that still uses it, its own path, or its copy kept for Undo.
  private func localBytes(of file: SnipAttachment, livePath: String?) -> (url: URL, path: String)? {
    let isDownload = file.relativePath.hasPrefix("CloudDownloads/")
    let keptPath = "\(file.id.uuidString)/\(CloudAttachmentCacheFiles.safeFileName(file.fileName))"
    for path in [livePath, file.relativePath, keptPath].compactMap({ $0 }) {
      guard let url = try? attachmentURL(relativePath: path),
        let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
        !isDownload || Int64(size) == file.byteCount
      else { continue }
      return (url, path)
    }
    return nil
  }
}
