import Foundation
import SnipSnapCore
import SwiftData

/// A deleted snip's files wait in the attachment root until Undo ends, where one retention rule
/// covers them all. iCloud may be deleting the originals, so Undo brings the files back as new ones.
extension SwiftDataSnipLibrary {
  /// Copies the downloaded files of removed snips to where added files already are. Returns what it
  /// created, and the snips with a file that only iCloud has. A failed copy doesn't stop the deletion.
  func keepRemovedDownloads(
    from before: LoadedStore, to after: SnipLibraryState, context: ModelContext
  ) -> (created: [URL], snipsMissingFiles: Set<UUID>) {
    let remaining = Set(after.snips.map(\.id))
    let used = Set(after.snips.flatMap(\.attachments).map(\.id))
    let files = before.state.snips.filter { !remaining.contains($0.id) }
      .flatMap { snip in snip.attachments.map { (snipID: snip.id, file: $0) } }
      .filter { !used.contains($0.file.id) }
    guard !files.isEmpty,
      let publications = try? context.fetch(FetchDescriptor<StoredCloudAttachmentPublication>())
    else { return ([], []) }
    let published = Dictionary(
      publications.map { ($0.attachmentID, $0) }, uniquingKeysWith: { first, _ in first })
    var created: [URL] = []
    var snipsMissingFiles: Set<UUID> = []
    for (snipID, file) in files {
      guard let row = published[file.id] else { continue }
      guard file.relativePath.hasPrefix("CloudDownloads/") else {
        if row.lifecycle.isPayloadAccepted,
          (try? attachmentURL(relativePath: file.relativePath).checkResourceIsReachable()) != true
        {
          snipsMissingFiles.insert(snipID)
        }
        continue
      }
      guard let source = try? attachmentURL(relativePath: file.relativePath),
        let copy = try? copyCloudAttachmentToDurableStorage(
          attachmentID: file.id, fileName: file.fileName, source: source,
          expectedByteCount: row.byteCount, expectedSHA256: row.sha256,
          storedAttachments: before.rows.attachments)
      else {
        if row.lifecycle.isPayloadAccepted { snipsMissingFiles.insert(snipID) }
        continue
      }
      if case .created(_, let rollback) = copy { created.append(rollback) }
    }
    return (created, snipsMissingFiles)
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
    guard let container else { throw SnipLibraryError.storeUnavailable }
    try requireUUIDs(
      in: [StoredCloudPendingDelete.self, StoredCloudEntityRecord.self], container: container)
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

    let arrivedFiles = try filesWaitingForAList(
      of: deleted, publications: publications.values.flatMap(\.self), context: context)

    var replacements: [UUID: SnipAttachment] = [:]
    let restored = deleted.map { snip -> Snip in
      var restored = snip
      if let current = present[snip.id] {
        let originals = Set(snip.attachments.map(\.id))
        let newDigests = Set(current.attachments.filter { !originals.contains($0.id) }
          .compactMap { publications[$0.id]?.first?.sha256 })
        restored.attachments = snip.attachments.compactMap { file in
          let published = publications[file.id] ?? []
          // The file is still in a snip, or sync moved it to one.
          guard livePaths[file.id] == nil, published.allSatisfy({ $0.snipID == snip.id }) else { return nil }
          // Nothing is deleting it yet, so it stays even if its bytes are only in iCloud.
          if !published.isEmpty, published.allSatisfy(\.lifecycle.isLocallyPresent) { return file }
          guard let bytes = localBytes(of: file, livePath: nil, digest: published.first?.sha256)
          else { return nil }
          // It came back under another ID.
          if !newDigests.isEmpty, let digest = try? AttachmentFileIO.digest(at: bytes.url),
            newDigests.contains(digest)
          { return nil }
          let renewed = renew(file, from: bytes, createdFolders: &createdFolders)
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
          let bytes = localBytes(of: file, livePath: livePath, digest: published.first?.sha256)
        {
          let renewed = renew(file, from: bytes, createdFolders: &createdFolders)
          if livePath == nil { replacements[file.id] = renewed }
          return renewed
        }
        var file = file
        file.relativePath = livePath ?? file.relativePath
        return file
      }
      restored.attachments += arrivedFiles[snip.id] ?? []
      return restored
    }
    if !replacements.isEmpty {
      try Self.updateRecoveryAttachments(
        events: try context.fetch(FetchDescriptor<StoredCloudRecoveryEvent>())
      ) { file in file = replacements[file.id] ?? file }
    }
    return restored
  }

  /// Files another device added to a deleted snip that is coming back but still waits for its list.
  /// Undo brings the snip back first, so it has to include them.
  private func filesWaitingForAList(
    of deleted: [Snip], publications: [StoredCloudAttachmentPublication], context: ModelContext
  ) throws -> [UUID: [SnipAttachment]] {
    var waiting: [String: Set<UUID>] = [:]
    for key in Set(publications.map(\.namespaceKey)) {
      waiting[key] = try Self.cloudSnipsAwaitingRestore(namespaceKey: key, context: context)
    }
    let known = Set(deleted.flatMap(\.attachments).map(\.id))
    let arrived = publications.filter {
      waiting[$0.namespaceKey]?.contains($0.snipID) == true && $0.lifecycle.materializesFromCloud
        && !known.contains($0.attachmentID)
    }.sorted { $0.position < $1.position }
    return Dictionary(grouping: arrived, by: \.snipID).mapValues { files in
      files.map { file in
        SnipAttachment(
          id: file.attachmentID, fileName: file.fileName,
          relativePath: CloudAttachmentCacheFiles.cacheRelativePath(
            namespaceKey: file.namespaceKey, attachmentID: file.attachmentID, fileName: file.fileName),
          contentType: file.contentType, byteCount: file.byteCount)
      }
    }
  }

  /// Keeps the same ID, where the bytes are now, when they can't be copied.
  private func renew(
    _ file: SnipAttachment, from bytes: (url: URL, path: String), createdFolders: inout [URL]
  ) -> SnipAttachment {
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

  /// Where the file's bytes are now: a snip that still uses it, its copy kept for Undo, or its own path.
  /// A damaged download doesn't count, since iCloud can still have the original.
  private func localBytes(
    of file: SnipAttachment, livePath: String?, digest: Data?
  ) -> (url: URL, path: String)? {
    let isDownload = file.relativePath.hasPrefix("CloudDownloads/")
    let keptPath = Self.durableCopyPath(attachmentID: file.id, fileName: file.fileName)
    for path in [livePath, isDownload ? keptPath : nil, file.relativePath].compactMap({ $0 }) {
      guard let url = try? attachmentURL(relativePath: path),
        let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
      else { continue }
      if isDownload {
        guard Int64(size) == file.byteCount else { continue }
        if let digest {
          guard (try? AttachmentFileIO.digest(at: url)) == digest else { continue }
        } else if path.hasPrefix("CloudDownloads/") {
          continue
        }
      }
      return (url, path)
    }
    return nil
  }
}
