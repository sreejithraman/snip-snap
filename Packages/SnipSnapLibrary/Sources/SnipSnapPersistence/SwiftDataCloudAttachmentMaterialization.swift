import Foundation
import SnipSnapCore
import SwiftData

extension SwiftDataSnipLibrary {
  func materializeCloudAttachments(
    namespaceKey: String,
    refreshedAttachmentIDs: Set<UUID>,
    newSnipIDs: Set<UUID> = [],
    context: ModelContext
  ) throws {
    // Existing snips can hold edits that outbound planning has yet to see.
    guard !refreshedAttachmentIDs.isEmpty || !newSnipIDs.isEmpty else { return }
    let publications = try Self.cloudAttachmentPublications(
      namespaceKey: namespaceKey,
      context: context
    )
      .filter {
        // A snip that comes back can have an attachment change that was never sent.
        newSnipIDs.contains($0.snipID)
          ? $0.lifecycle.isLocallyPresent && $0.lifecycle.isPayloadRecoverableFromCloudKit
            && $0.lifecycle.localSourceRelativePath == nil
          : $0.lifecycle.materializesFromCloud && refreshedAttachmentIDs.contains($0.attachmentID)
      }
    guard !publications.isEmpty else { return }
    let snipIDs = Array(Set(publications.map(\.snipID)))
    let attachmentIDs = Array(Set(publications.map(\.attachmentID)))
    let referenceIDs = publications.map {
      StoredSnipAttachmentReference.identifier(
        snipID: $0.snipID,
        attachmentID: $0.attachmentID
      )
    }
    let storedSnipIDs = Set(try context.fetch(FetchDescriptor<StoredSnipRecord>(
      predicate: #Predicate<StoredSnipRecord> { snipIDs.contains($0.id) }
    )).map(\.id))
    var attachments = try Dictionary(uniqueStoredRows:
      try context.fetch(FetchDescriptor<StoredAttachmentRecord>(
        predicate: #Predicate<StoredAttachmentRecord> { attachmentIDs.contains($0.id) }
      )).map { ($0.id, $0) }
    )
    var references = try Dictionary(uniqueStoredRows:
      try context.fetch(FetchDescriptor<StoredSnipAttachmentReference>(
        predicate: #Predicate<StoredSnipAttachmentReference> { referenceIDs.contains($0.id) }
      )).map { ($0.id, $0) }
    )
    // A merge here can have moved a file out of a snip that comes back.
    let usedElsewhere = Dictionary(grouping:
      try context.fetch(FetchDescriptor<StoredSnipAttachmentReference>(
        predicate: #Predicate<StoredSnipAttachmentReference> { attachmentIDs.contains($0.attachmentID) }
      )), by: \.attachmentID)
    let cacheEntries = try Dictionary(uniqueStoredRows:
      try Self.cloudAttachmentCacheEntries(namespaceKey: namespaceKey, context: context)
        .map { ($0.attachmentID, $0) }
    )
    let namespaceDigest = CloudAttachmentCacheFiles.namespaceDigest(namespaceKey)
    for publication in publications {
      guard storedSnipIDs.contains(publication.snipID) else { continue }
      if !refreshedAttachmentIDs.contains(publication.attachmentID),
        usedElsewhere[publication.attachmentID]?.contains(where: { $0.snipID != publication.snipID }) == true
      { continue }
      let relativePath: String
      if let cache = cacheEntries[publication.attachmentID],
        cache.payloadIdentity == publication.payloadIdentity
      {
        relativePath = "CloudDownloads/\(namespaceDigest)/\(cache.relativePath)"
      } else {
        relativePath = CloudAttachmentCacheFiles.cacheRelativePath(
          namespaceKey: namespaceKey,
          attachmentID: publication.attachmentID,
          fileName: publication.fileName
        )
      }
      let attachment = SnipAttachment(
        id: publication.attachmentID,
        fileName: publication.fileName,
        relativePath: relativePath,
        contentType: publication.contentType,
        byteCount: publication.byteCount
      )
      if let stored = attachments[publication.attachmentID] {
        stored.update(from: attachment)
      } else {
        let stored = StoredAttachmentRecord(attachment)
        context.insert(stored)
        attachments[publication.attachmentID] = stored
      }
      let referenceID = StoredSnipAttachmentReference.identifier(
        snipID: publication.snipID,
        attachmentID: publication.attachmentID
      )
      if let reference = references[referenceID] {
        reference.update(position: publication.position)
      } else {
        let reference = StoredSnipAttachmentReference(
          snipID: publication.snipID,
          attachmentID: publication.attachmentID,
          position: publication.position
        )
        context.insert(reference)
        references[referenceID] = reference
      }
    }
  }

  func invalidatedCloudAttachmentCacheFiles(
    namespaceKey: String,
    transitions: [CloudAttachmentTransition],
    context: ModelContext
  ) throws -> [URL] {
    let publications = try Self.cloudAttachmentPublications(
      namespaceKey: namespaceKey,
      context: context
    )
    let publicationByAttachment = try Dictionary(
      uniqueStoredRows: publications.map { ($0.attachmentID, $0) }
    )
    let publicationByMetadataIdentity = Dictionary(
      publications.map { ($0.metadataIdentity, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    var attachmentIDs: Set<UUID> = []
    for transition in transitions {
      switch transition {
      case .remoteMetadataAccepted(let metadata, _, _, _):
        if let current = publicationByAttachment[metadata.attachmentID],
          current.payloadIdentity != metadata.payloadIdentity
          || current.byteCount != metadata.byteCount || current.sha256 != metadata.sha256
        {
          attachmentIDs.insert(metadata.attachmentID)
        }
      case .metadataDeleteAccepted(let attachmentID, _):
        attachmentIDs.insert(attachmentID)
      case .metadataUnknown(let attachmentID, _, _, _):
        attachmentIDs.insert(attachmentID)
      case .remoteMetadataDeleted(let metadataIdentity, _):
        if let current = publicationByMetadataIdentity[metadataIdentity] {
          attachmentIDs.insert(current.attachmentID)
        }
      default:
        break
      }
    }
    return try Self.cloudAttachmentCacheEntries(
      namespaceKey: namespaceKey,
      context: context
    )
      .filter { attachmentIDs.contains($0.attachmentID) }
      .compactMap {
        try? cloudAttachmentCacheFileURL(
          relativePath: $0.relativePath,
          namespaceKey: namespaceKey
        )
      }
  }
}
