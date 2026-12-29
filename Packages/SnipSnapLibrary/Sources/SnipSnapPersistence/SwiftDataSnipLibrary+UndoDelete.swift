import Foundation
import SnipSnapCore
import SwiftData

/// A deleted snip's files wait in the attachment root until Undo ends, where one retention rule
/// covers them all. iCloud may be deleting the originals, so Undo brings the files back as new ones.
extension SwiftDataSnipLibrary {
  /// Copies the downloaded files of removed snips to where added files already are, and returns
  /// the folders it made. A failed copy doesn't stop the deletion.
  func keepRemovedDownloads(
    from before: SnipLibraryState, to after: SnipLibraryState, context: ModelContext
  ) -> [URL] {
    let remaining = Set(after.snips.map(\.id))
    let used = Set(after.snips.flatMap(\.attachments).map(\.id))
    let downloads = before.snips.filter { !remaining.contains($0.id) }.flatMap(\.attachments)
      .filter { !used.contains($0.id) && $0.relativePath.hasPrefix("CloudDownloads/") }
    guard !downloads.isEmpty,
      let publications = try? context.fetch(FetchDescriptor<StoredCloudAttachmentPublication>())
    else { return [] }
    let digests = Dictionary(
      publications.map { ($0.attachmentID, $0.sha256) }, uniquingKeysWith: { first, _ in first })
    var folders: [URL] = []
    var paths: [UUID: String] = [:]
    for file in downloads where paths[file.id] == nil {
      let path = Self.keptPath(of: file)
      guard let digest = digests[file.id],
        let source = try? attachmentURL(relativePath: file.relativePath),
        let kept = try? attachmentURL(relativePath: path)
      else { continue }
      if (try? AttachmentFileIO.digest(at: kept)) == digest {
        paths[file.id] = path
        continue
      }
      let folder = kept.deletingLastPathComponent()
      guard !FileManager.default.fileExists(atPath: folder.path) else { continue }
      if (try? copyAttachmentFile(from: source, to: kept))?.digest == digest {
        folders.append(folder)
        paths[file.id] = path
      } else {
        removeAttachmentDirectories([folder])
      }
    }
    pointRecoveryReviews(at: paths, context: context)
    return folders
  }

  /// Gives each file of a deleted snip a new identity and its own copy of the bytes, unless
  /// nothing can be deleting the original or its bytes aren't here. A failed copy keeps the
  /// original, so it never stops the snip from coming back.
  func renewingFiles(
    of deleted: [Snip], in state: SnipLibraryState, context: ModelContext, createdFolders: inout [URL]
  ) throws -> [Snip] {
    // Without sync, nothing else can delete a file.
    guard try context.fetchCount(FetchDescriptor<StoredCloudFullEnrollment>()) > 0 else { return deleted }
    let present = Set(state.snips.map(\.id))
    let used = Set(state.snips.flatMap(\.attachments).map(\.id))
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
    let restored = deleted.map { snip -> Snip in
      guard !present.contains(snip.id) else { return snip }
      let snipUntouched = accepted.contains(snip.id) && !queued.contains(snip.id)
      var snip = snip
      snip.attachments = snip.attachments.map { file in
        let published = publications[file.id] ?? []
        let fileUntouched = !published.isEmpty && published.allSatisfy(\.lifecycle.isLocallyPresent)
        guard !used.contains(file.id), !(snipUntouched && fileUntouched),
          let bytes = localBytes(of: file)
        else {
          keptPaths[file.id] = file.relativePath
          return file
        }
        let id = UUID()
        let path = "\(id.uuidString)/\(bytes.url.lastPathComponent)"
        guard let destination = try? attachmentURL(relativePath: path),
          let copy = try? copyAttachmentFile(from: bytes.url, to: destination)
        else {
          removeAttachmentDirectories([attachmentRootURL.appendingPathComponent(id.uuidString)])
          var file = file
          file.relativePath = bytes.path
          keptPaths[file.id] = bytes.path
          return file
        }
        createdFolders.append(destination.deletingLastPathComponent())
        return SnipAttachment(
          id: id, fileName: file.fileName, relativePath: path,
          contentType: file.contentType, byteCount: copy.byteCount)
      }
      return snip
    }
    pointRecoveryReviews(at: keptPaths, context: context)
    return restored
  }

  private static func keptPath(of file: SnipAttachment) -> String {
    "\(file.id.uuidString)/\(CloudAttachmentCacheFiles.safeFileName(file.fileName))"
  }

  private func localBytes(of file: SnipAttachment) -> (url: URL, path: String)? {
    for path in [Self.keptPath(of: file), file.relativePath] {
      if let url = try? attachmentURL(relativePath: path), FileManager.default.fileExists(atPath: url.path) {
        return (url, path)
      }
    }
    return nil
  }

  private func copyAttachmentFile(from source: URL, to destination: URL) throws -> AttachmentFileIO.CopiedFile {
    let folder = destination.deletingLastPathComponent()
    try DurableFile.createDirectory(folder)
    let copy = try AttachmentFileIO.copyRegularFile(from: source, to: destination)
    try DurableFile.syncFile(destination)
    try DurableFile.syncDirectory(folder)
    return copy
  }

  /// An open version choice can name the same file, and must find it wherever it is now.
  private func pointRecoveryReviews(at paths: [UUID: String], context: ModelContext) {
    guard !paths.isEmpty,
      let events = try? context.fetch(FetchDescriptor<StoredCloudRecoveryEvent>())
    else { return }
    try? Self.updateRecoveryAttachmentPaths(events: events, paths: paths)
  }
}
