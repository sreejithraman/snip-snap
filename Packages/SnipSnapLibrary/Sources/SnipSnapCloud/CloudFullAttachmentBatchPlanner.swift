import Foundation
import SnipSnapCore
import SnipSnapPersistence

struct CloudFullAttachmentBatchPlanner {
  enum Result {
    case unhandled
    case handled(CloudAttachmentTransition?)
  }

  private let dataZone: CloudZoneID
  private let payloadZone: CloudZoneID?
  private let outboundOperations: [CloudRecordID: CloudOutboundOperation]
  private let sentItemResults: [CloudRecordID: CloudSendItemResult]
  private let publicationByMetadataIdentity: [CloudTextStorageIdentity: CloudAttachmentPublication]
  private let publicationByPayloadIdentity: [CloudTextStorageIdentity: CloudAttachmentPublication]
  private let cleanupByIdentity: [CloudTextStorageIdentity: CloudAttachmentCleanup]
  private let snipHasUnsentEdit: (UUID) -> Bool
  private let snipWasRemovedHere: (UUID) -> Bool
  private let snipsUsingFile: (UUID) -> [UUID]
  private let downloads: [UUID: URL]

  init(
    dataZone: CloudZoneID,
    payloadZone: CloudZoneID?,
    attachmentOperationIDs _: Set<CloudRecordID>,
    outboundOperations: [CloudRecordID: CloudOutboundOperation],
    sentItemResults: [CloudRecordID: CloudSendItemResult],
    storage: CloudAttachmentStorageSnapshot,
    snipHasUnsentEdit: @escaping (UUID) -> Bool,
    snipWasRemovedHere: @escaping (UUID) -> Bool,
    snipsUsingFile: @escaping (UUID) -> [UUID]
  ) {
    self.snipsUsingFile = snipsUsingFile
    self.snipWasRemovedHere = snipWasRemovedHere
    self.snipHasUnsentEdit = snipHasUnsentEdit
    self.dataZone = dataZone
    self.payloadZone = payloadZone
    self.outboundOperations = outboundOperations
    self.sentItemResults = sentItemResults
    publicationByMetadataIdentity = Dictionary(
      storage.publications.map { ($0.metadataIdentity, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    publicationByPayloadIdentity = Dictionary(
      storage.publications.map { ($0.metadata.payloadIdentity, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    downloads = Dictionary(
      storage.cacheEntries.map { ($0.attachmentID, $0.fileURL) }, uniquingKeysWith: { first, _ in first })
    cleanupByIdentity = Dictionary(
      storage.cleanups.map { ($0.identity, $0) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  func reduce(_ result: CloudFetchItemResult) throws -> Result {
    switch result {
    case .record(let snapshot):
      return try reduceRecord(snapshot)
    case .deleted(let id):
      return reduceDeletion(id)
    case .failed(let id, let failure):
      return reduceFailure(id: id, failure: failure)
    }
  }

  private func reduceRecord(_ snapshot: CloudRecordSnapshot) throws -> Result {
    let identity = CloudFullSyncPersistence.storageIdentity(snapshot.id)
    let operation = outboundOperations[snapshot.id]
    if snapshot.recordType == CloudAttachmentRecordCodec.metadataRecordType {
      guard let payloadZone else { throw CloudAttachmentStorageError.invalidMetadata }
      let metadata = try CloudAttachmentRecordCodec.metadata(
        from: snapshot,
        metadataZone: dataZone,
        payloadZone: payloadZone
      )
      let remoteAcceptance = CloudAttachmentTransition.remoteMetadataAccepted(
        metadata: metadata,
        metadataIdentity: identity,
        shadowData: snapshot.shadow.data,
        systemFields: snapshot.shadow.systemFields
      )
      guard let operation else { return .handled(remoteAcceptance) }
      guard let local = publicationByMetadataIdentity[identity] else { return .handled(nil) }
      if case .delete = operation {
        if !local.isLocallyPresent {
          // A merge on another device moved the file. The store decides whether this deletion
          // still applies to it there, and if so sends it again from this version.
          if case .conflict? = sentItemResults[snapshot.id], metadata.snipID != local.metadata.snipID {
            return .handled(remoteAcceptance)
          }
          // The snip can come back in this batch, and its file then needs all of iCloud's metadata.
          // If it doesn't, the delete is sent again from this version.
          if case .conflict? = sentItemResults[.snip(local.metadata.snipID, in: dataZone)] {
            return .handled(remoteAcceptance)
          }
          return .handled(.metadataDeleteConflict(
            attachmentID: local.metadata.attachmentID,
            expectedRevision: local.revision,
            shadowData: snapshot.shadow.data,
            systemFields: snapshot.shadow.systemFields,
            payloadIdentity: metadata.payloadIdentity
          ))
        }
        if local.metadataAccepted { return .handled(remoteAcceptance) }
      } else if case .saved? = sentItemResults[snapshot.id],
        metadata == local.metadata, local.payloadAccepted
      {
        return .handled(.metadataAccepted(
          attachmentID: local.metadata.attachmentID,
          expectedRevision: local.revision,
          shadowData: snapshot.shadow.data,
          systemFields: snapshot.shadow.systemFields
        ))
      } else if case .save(let draft) = operation, case .conflict? = sentItemResults[snapshot.id],
        peerMovedFile(local, from: draft.base, to: metadata)
      {
        return .handled(remoteAcceptance)
      }
      return .handled(.metadataConflict(
        attachmentID: local.metadata.attachmentID,
        expectedRevision: local.revision,
        shadowData: snapshot.shadow.data,
        systemFields: snapshot.shadow.systemFields
      ))
    }

    guard snapshot.recordType == CloudAttachmentRecordCodec.payloadRecordType else {
      return .unhandled
    }
    if case .delete? = operation {
      guard case .conflict? = sentItemResults[snapshot.id],
        let cleanup = cleanupByIdentity[identity]
      else { return .handled(nil) }
      return .handled(.cleanupConflict(
        identity: cleanup.identity,
        expectedRevision: cleanup.revision,
        shadowData: snapshot.shadow.data
      ))
    }
    guard let local = publicationByPayloadIdentity[identity] else {
      return operation == nil ? .unhandled : .handled(nil)
    }
    if local.payloadAccepted || (operation != nil && !local.isLocallyPresent) {
      return .handled(nil)
    }
    guard let payloadZone, snapshot.id.zone == payloadZone else {
      throw CloudAttachmentStorageError.invalidMetadata
    }
    if case .conflict? = sentItemResults[snapshot.id] {
      return .handled(payloadCollision(local, payloadZone: payloadZone))
    }
    return .handled(.payloadAccepted(
      attachmentID: local.metadata.attachmentID,
      expectedRevision: local.revision,
      shadowData: snapshot.shadow.data,
      systemFields: snapshot.shadow.systemFields
    ))
  }

  private func reduceDeletion(_ id: CloudRecordID) -> Result {
    let identity = CloudFullSyncPersistence.storageIdentity(id)
    let operation = outboundOperations[id]
    if let local = publicationByMetadataIdentity[identity] {
      if operation == nil {
        if mergedHere(local) { return .handled(metadataUnknown(local)) }
        return .handled(.remoteMetadataDeleted(metadataIdentity: identity))
      }
      if case .delete? = operation {
        if !local.isLocallyPresent {
          return .handled(.metadataDeleteAccepted(
            attachmentID: local.metadata.attachmentID,
            expectedRevision: local.revision
          ))
        }
        if local.localSourceURL != nil { return .handled(metadataUnknown(local)) }
        return .handled(.remoteMetadataDeleted(metadataIdentity: identity))
      }
      return .handled(nil)
    }
    if let cleanup = cleanupByIdentity[identity] {
      if case .save? = operation { return .handled(nil) }
      return .handled(.cleanupAccepted(
        identity: identity,
        expectedRevision: cleanup.revision
      ))
    }
    return .unhandled
  }

  private func reduceFailure(
    id: CloudRecordID?,
    failure: CloudOperationFailure
  ) -> Result {
    guard let id, let operation = outboundOperations[id] else { return .handled(nil) }
    let identity = CloudFullSyncPersistence.storageIdentity(id)
    if case .delete = operation, let cleanup = cleanupByIdentity[identity] {
      return .handled(.cleanupFailed(
        identity: cleanup.identity,
        expectedRevision: cleanup.revision,
        failure: Self.attachmentFailure(failure)
      ))
    }
    if let local = publicationByMetadataIdentity[identity] {
      switch operation {
      case .save(let draft):
        if case .unknownItem? = sentItemResults[id] {
          if !local.isLocallyPresent {
            return .handled(.metadataDeleteAccepted(
              attachmentID: local.metadata.attachmentID,
              expectedRevision: local.revision
            ))
          }
          if !snipMayComeBack(local.metadata.snipID), hasNoFileEdit(local, since: draft.base) {
            return .handled(.remoteMetadataDeleted(metadataIdentity: identity, expectedRevision: local.revision))
          }
          return .handled(metadataUnknown(local))
        }
        guard local.isLocallyPresent, local.payloadAccepted, !local.metadataAccepted,
          let payloadZone,
          let sent = try? CloudAttachmentRecordCodec.metadata(
            from: draft, metadataZone: dataZone, payloadZone: payloadZone
          ), sent == local.metadata
        else {
          return .handled(nil)
        }
      case .delete:
        guard !local.isLocallyPresent else { return .handled(nil) }
      }
      return .handled(.operationFailed(
        attachmentID: local.metadata.attachmentID,
        expectedRevision: local.revision,
        failure: Self.attachmentFailure(failure)
      ))
    }
    guard case .save = operation,
      let local = publicationByPayloadIdentity[identity],
      local.isLocallyPresent, !local.payloadAccepted
    else { return .handled(nil) }
    if case .unknownItem? = sentItemResults[id], let payloadZone {
      return .handled(payloadCollision(local, payloadZone: payloadZone))
    }
    return .handled(.operationFailed(
      attachmentID: local.metadata.attachmentID,
      expectedRevision: local.revision,
      failure: Self.attachmentFailure(failure)
    ))
  }

  /// A merge on another device moved the file to a new snip. Saving this device's older place for
  /// it would take it back out.
  private func peerMovedFile(
    _ local: CloudAttachmentPublication, from shadow: CloudRecordShadow?, to server: CloudAttachmentMetadataValue
  ) -> Bool {
    guard local.isLocallyPresent, local.payloadAccepted, let base = metadata(of: shadow) else { return false }
    return server.snipID != base.snipID && server.snipID != local.metadata.snipID
      && !snipWasRemovedHere(server.snipID)
      && server.payloadIdentity == local.metadata.payloadIdentity && server.sha256 == local.metadata.sha256
  }

  /// A merge here moved the file out of the snip that iCloud has it in, so a deletion there doesn't
  /// cover it. The snip's own deletion can arrive later, so this can't tell a removed file.
  private func mergedHere(_ local: CloudAttachmentPublication) -> Bool {
    guard local.isLocallyPresent, local.payloadAccepted || local.localSourceURL != nil,
      let base = metadata(of: try? local.metadataShadowData.map(CloudRecordShadow.init(data:)))
    else { return false }
    let snipIDs = snipsUsingFile(local.metadata.attachmentID)
    return !snipIDs.isEmpty && !snipIDs.contains(base.snipID)
  }

  private func metadata(of shadow: CloudRecordShadow?) -> CloudAttachmentMetadataValue? {
    guard let payloadZone,
      let record = try? shadow.map({ try CloudKitRecordMapper.snapshot($0.record()) })
    else { return nil }
    return try? CloudAttachmentRecordCodec.metadata(from: record, metadataZone: dataZone, payloadZone: payloadZone)
  }

  /// If the peer deleted the whole snip, an unsent edit or file brings it back with its attachments.
  private func snipMayComeBack(_ snipID: UUID) -> Bool {
    switch sentItemResults[.snip(snipID, in: dataZone)] {
    case .saved, .conflict: false
    default: snipHasUnsentEdit(snipID)
    }
  }

  /// Removing a sibling shifts positions, which isn't an edit to keep over a peer's removal.
  private func hasNoFileEdit(_ local: CloudAttachmentPublication, since shadow: CloudRecordShadow?) -> Bool {
    guard let base = metadata(of: shadow),
      local.metadata.namesSamePayload(as: base),
      local.metadata.fileName == base.fileName, local.metadata.contentType == base.contentType
    else { return false }
    // The file can change before sync next reads it into the stored metadata.
    return local.localSourceURL.map { (try? AttachmentFileIO.digest(at: $0)) == base.sha256 } ?? true
  }

  private func metadataUnknown(_ local: CloudAttachmentPublication) -> CloudAttachmentTransition {
    // A download can be the last copy. If it's here but can't be read, only this file waits, for Try Again.
    if local.localSourceURL == nil, let download = downloads[local.metadata.attachmentID] {
      do {
        _ = try AttachmentFileIO.isIntact(download, sha256: local.metadata.sha256)
      } catch {
        return .operationFailed(
          attachmentID: local.metadata.attachmentID, expectedRevision: local.revision, failure: .localStorage)
      }
    }
    let replacementAttachmentID = UUID()
    return .metadataUnknown(
      attachmentID: local.metadata.attachmentID,
      expectedRevision: local.revision,
      replacementAttachmentID: replacementAttachmentID,
      replacementMetadataIdentity: CloudTextStorageIdentity(
        zoneName: dataZone.name,
        ownerName: dataZone.ownerName,
        recordName: "a-\(replacementAttachmentID.uuidString.lowercased())"
      )
    )
  }

  private func payloadCollision(
    _ local: CloudAttachmentPublication,
    payloadZone: CloudZoneID
  ) -> CloudAttachmentTransition {
    .payloadCollision(
      attachmentID: local.metadata.attachmentID,
      expectedRevision: local.revision,
      replacementIdentity: CloudTextStorageIdentity(
        zoneName: payloadZone.name,
        ownerName: payloadZone.ownerName,
        recordName: UUID().uuidString.lowercased()
      )
    )
  }

  private static func attachmentFailure(
    _ failure: CloudOperationFailure
  ) -> CloudAttachmentFailure {
    switch failure {
    case .networkUnavailable, .iCloudUnavailable, .rateLimited,
         .authenticationRequired, .accountTemporarilyUnavailable,
         .attachmentUnavailable, .changeTokenExpired, .retryable:
      .retryable
    case .quotaExceeded: .quotaExceeded
    case .updateRequired: .updateRequired
    case .accessDenied: .accessDenied
    case .rejected: .rejected
    case .attachmentMissing: .attachmentMissing
    case .invalidRecord: .invalidRecord
    case .zoneMissing: .zoneMissing
    }
  }
}
