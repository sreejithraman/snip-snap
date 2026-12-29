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
  private let publicationByAttachment: [UUID: CloudAttachmentPublication]
  private var filesOnKeptSnips: Set<UUID> = []
  /// Files Undo kept on their snip (ADR 0023) that iCloud deleted, or may have. They upload
  /// again under the same record ID, so a record iCloud still holds is updated, not duplicated.
  private var uploadingAgain: Set<UUID> = []

  init(
    dataZone: CloudZoneID,
    payloadZone: CloudZoneID?,
    attachmentOperationIDs _: Set<CloudRecordID>,
    outboundOperations: [CloudRecordID: CloudOutboundOperation],
    sentItemResults: [CloudRecordID: CloudSendItemResult],
    storage: CloudAttachmentStorageSnapshot,
    snipHasUnsentEdit: @escaping (UUID) -> Bool
  ) {
    self.snipHasUnsentEdit = snipHasUnsentEdit
    self.dataZone = dataZone
    self.payloadZone = payloadZone
    self.outboundOperations = outboundOperations
    self.sentItemResults = sentItemResults
    publicationByAttachment = Dictionary(
      storage.publications.map { ($0.metadata.attachmentID, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    publicationByMetadataIdentity = Dictionary(
      storage.publications.map { ($0.metadataIdentity, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    publicationByPayloadIdentity = Dictionary(
      storage.publications.map { ($0.metadata.payloadIdentity, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    cleanupByIdentity = Dictionary(
      storage.cleanups.map { ($0.identity, $0) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  /// Decides which files upload again. Each file follows its own result. One without a result
  /// uploads again when iCloud deleted its snip, because its own deletion can still arrive.
  /// Call before `reduce`, which then skips those files.
  mutating func keepFiles(
    on snips: [Snip], restored: Set<UUID>, accepted: Set<UUID>, results: [CloudFetchItemResult]
  ) -> [CloudAttachmentTransition] {
    var held: Set<CloudRecordID> = []
    var deleted: Set<CloudRecordID> = []
    for result in results {
      switch result {
      case .record(let snapshot): held.insert(snapshot.id)
      case .deleted(let id): deleted.insert(id)
      case .failed: break
      }
    }
    for case .unknownItem(let id) in sentItemResults.values { deleted.insert(id) }
    filesOnKeptSnips = Set(snips.filter { snip in
      // Another device deleted a snip iCloud held, so its files go or are recovered with it.
      restored.contains(snip.id) || !accepted.contains(snip.id)
        || !deleted.contains(.snip(snip.id, in: dataZone))
    }.flatMap { $0.attachments.map(\.id) })
    var transitions: [CloudAttachmentTransition] = []
    for snip in snips where restored.contains(snip.id) {
      let snipWasDeleted = deleted.contains(.snip(snip.id, in: dataZone))
      for file in snip.attachments.compactMap({ publicationByAttachment[$0.id] }) {
        let id = CloudAttachmentRecordCodec.recordID(file.metadataIdentity)
        guard let shadowData = file.metadataShadowData,
          deleted.contains(id) || snipWasDeleted && !held.contains(id)
        else { continue }
        uploadingAgain.insert(file.metadata.attachmentID)
        transitions.append(.metadataConflict(
          attachmentID: file.metadata.attachmentID,
          expectedRevision: file.revision,
          shadowData: shadowData,
          systemFields: (try? CloudRecordShadow(data: shadowData))?.systemFields ?? Data(),
          uploadsAgain: true
        ))
      }
    }
    return transitions
  }

  /// Whether no deletion sent before Undo can still arrive for these files.
  func showsFilesInCloud(of snip: Snip) -> Bool {
    snip.attachments.allSatisfy { attachment in
      guard let file = publicationByAttachment[attachment.id], file.metadataShadowData != nil,
        !uploadingAgain.contains(attachment.id), file.lastFailure?.retriesAutomatically != false
      else { return true }
      switch sentItemResults[CloudAttachmentRecordCodec.recordID(file.metadataIdentity)] {
      case .saved, .conflict: return true
      case .failed(_, let failure): return !failure.isRetryable
      case .deleted, .unknownItem: return false
      // A send without this file has it waiting for its new payload, or held by a failed read.
      case nil: return !outboundOperations.isEmpty && file.payloadAccepted
      }
    }
  }

  private func isUploadingAgain(_ id: CloudRecordID?) -> Bool {
    guard let identity = id.map(CloudFullSyncPersistence.storageIdentity),
      let file = publicationByMetadataIdentity[identity] ?? publicationByPayloadIdentity[identity]
    else { return false }
    return uploadingAgain.contains(file.metadata.attachmentID)
  }

  func reduce(_ result: CloudFetchItemResult) throws -> Result {
    if isUploadingAgain(result.id) { return .handled(nil) }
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
      // With no accepted record, this file waits to upload. The deletion is an older one, such as
      // the one Undo answered.
      if local.metadataShadowData == nil, filesOnKeptSnips.contains(local.metadata.attachmentID) {
        return .handled(nil)
      }
      if operation == nil {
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

  /// If the peer deleted the whole snip, an unsent edit or file brings it back with its attachments.
  private func snipMayComeBack(_ snipID: UUID) -> Bool {
    switch sentItemResults[.snip(snipID, in: dataZone)] {
    case .saved, .conflict: false
    default: snipHasUnsentEdit(snipID)
    }
  }

  /// Removing a sibling shifts positions, which isn't an edit to keep over a peer's removal.
  private func hasNoFileEdit(_ local: CloudAttachmentPublication, since shadow: CloudRecordShadow?) -> Bool {
    guard let payloadZone,
      let record = try? shadow.map({ try CloudKitRecordMapper.snapshot($0.record()) }),
      let base = try? CloudAttachmentRecordCodec.metadata(from: record, metadataZone: dataZone, payloadZone: payloadZone),
      local.metadata.namesSamePayload(as: base),
      local.metadata.fileName == base.fileName, local.metadata.contentType == base.contentType
    else { return false }
    // The file can change before sync next reads it into the stored metadata.
    return local.localSourceURL.map { (try? AttachmentFileIO.digest(at: $0)) == base.sha256 } ?? true
  }

  private func metadataUnknown(_ local: CloudAttachmentPublication) -> CloudAttachmentTransition {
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
