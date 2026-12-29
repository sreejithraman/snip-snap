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
    var paths: [UUID: String] = [:]
    for file in downloads where paths[file.id] == nil {
      guard let row = published[file.id],
        let source = try? attachmentURL(relativePath: file.relativePath),
        let copy = try? copyCloudAttachmentToDurableStorage(
          attachmentID: file.id, fileName: file.fileName, source: source,
          expectedByteCount: row.byteCount, expectedSHA256: row.sha256,
          storedAttachments: before.rows.attachments)
      else { continue }
      paths[file.id] = copy.relativePath
      if case .created(_, let rollback) = copy { created.append(rollback) }
    }
    pointRecoveryReviews(at: paths, context: context)
    return created
  }

  /// Gives each file of a deleted snip a new identity and its own copy of the bytes, unless
  /// nothing can be deleting the original or its bytes aren't here. A failed copy keeps the
  /// original, so it never stops the snip from coming back.
  /// A snip that is already back gets only the files it came back without.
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

    var keptPaths: [UUID: String] = [:]
    var created: [URL] = []
    func renew(_ file: SnipAttachment) -> SnipAttachment? {
      guard let bytes = localBytes(of: file, livePath: livePaths[file.id]) else { return nil }
      if let copy = try? prepareAttachments([bytes.url], currentSnips: []), var renewed = copy.attachments.first {
        created += copy.createdDirectories
        renewed.fileName = file.fileName
        renewed.contentType = file.contentType
        return renewed
      }
      var file = file
      file.relativePath = bytes.path
      return file
    }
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
          return renew(file)
        }
        return restored
      }
      let snipUntouched = accepted.contains(snip.id) && !queued.contains(snip.id)
      restored.attachments = snip.attachments.map { file in
        let published = publications[file.id] ?? []
        let fileUntouched = !published.isEmpty
          && published.allSatisfy { $0.lifecycle.isLocallyPresent && $0.snipID == snip.id }
        var result = snipUntouched && fileUntouched ? file : renew(file) ?? file
        if result.id == file.id {
          result.relativePath = livePaths[file.id] ?? result.relativePath
          keptPaths[file.id] = result.relativePath
        }
        return result
      }
      return restored
    }
    createdFolders += created
    pointRecoveryReviews(at: keptPaths, context: context)
    return restored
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

  /// An open version choice can name the same file, and must find it wherever it is now.
  private func pointRecoveryReviews(at paths: [UUID: String], context: ModelContext) {
    guard !paths.isEmpty,
      let events = try? context.fetch(FetchDescriptor<StoredCloudRecoveryEvent>())
    else { return }
    try? Self.updateRecoveryAttachmentPaths(events: events, paths: paths)
  }
}
