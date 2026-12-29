import CryptoKit
import Foundation
import SnipSnapCore
import SwiftData


extension SwiftDataSnipLibrary {
static func entity(from record: StoredCloudEntityRecord) throws -> CloudAcceptedEntity {
    guard let reference = record.reference else { throw SnipLibraryError.invalidStore }
    let deferredMutation = try record.deferredMutationData.map {
      try JSONDecoder().decode(CloudDeferredLocalMutation.self, from: $0)
    }
    return CloudAcceptedEntity(
      reference: reference,
      identity: record.identity,
      schemaVersion: record.schemaVersion,
      acceptedData: record.acceptedData,
      presenceData: record.presenceData,
      shadowData: record.shadowData,
      systemFields: record.systemFields,
      dependencyListID: record.dependencyListID,
      isDeferred: record.isDeferred,
      wasMaterializedBeforeDeferral: deferredMutation?.wasMaterializedBeforeDeferral ?? false,
      hasUnresolvedLegacyAbsence: deferredMutation?.hasUnresolvedLegacyAbsence ?? false,
      graphRepair: deferredMutation?.graphRepair,
      deferredLocalMutation: record.isDeferred ? deferredMutation : nil,
      localRevision: record.localRevision
    )
  }

  static func insertConflictIfNeeded(
    _ value: CloudConflictInput,
    rows: CloudFullBatchRows
  ) throws {
    let id = StoredCloudFullConflict.key(namespaceKey: rows.namespaceKey, conflictKey: value.key)
    if let current = try rows.conflicts.first(id) {
      guard current.kind == value.reference.kind.rawValue,
        current.domainID == value.reference.domainID,
        current.format == value.format.rawValue,
        current.payload == value.payload
      else { throw CloudFullStorageError.invalidConflictReplay }
    } else {
      rows.insertConflict(
        StoredCloudFullConflict(
          namespaceKey: rows.namespaceKey,
          key: value.key,
          reference: value.reference,
          format: value.format,
          payload: value.payload
        )
      )
    }
    if let recovery = value.recovery {
      try insertRecoveryReviewIfNeeded(recovery, conflictKey: value.key, rows: rows)
    }
  }

  /// Earlier 0.6.1 betas stored a delete conflict, with no review, when a remote edit met an
  /// unsent local deletion. Once a commit restores or removes that record, nothing is left to
  /// settle, so the row goes in the same save.
  static func retireDeleteConflicts(
    for reference: CloudEntityReference,
    rows: CloudFullBatchRows
  ) throws {
    try rows.removeDeleteConflicts(domainKey: StoredCloudEntityRecord.domainKey(
      namespaceKey: rows.namespaceKey, reference: reference
    ))
  }

  /// A delete conflict whose record has neither an accepted shadow nor a local row records
  /// nothing left to restore or send: an older build already applied the server deletion.
  static func retireOrphanedDeleteConflicts(
    acceptedDomainKeys: Set<String>,
    rows: CloudFullBatchRows
  ) throws {
    for (domainKey, conflicts) in try rows.deleteConflicts()
    where !acceptedDomainKeys.contains(domainKey) {
      guard let conflict = conflicts.first else { continue }
      let hasLocalRow = try conflict.kind == CloudEntityKind.snip.rawValue
        ? rows.snips.first(conflict.domainID) != nil
        : rows.lists.first(conflict.domainID) != nil
      if !hasLocalRow { try rows.removeDeleteConflicts(domainKey: domainKey) }
    }
  }

  /// A remote edit can restore a snip this device deleted before CloudKit saw the delete
  /// (ADR 0014). These are the attachments the deletion took from it: ones waiting for a metadata
  /// delete, and, in a snip that was here before, ones added here whose deletion sync hadn't
  /// planned. Those still name their local file, but have no record.
  static func attachmentsReturning(
    withSnips snipIDs: Set<UUID>,
    deletedHere: Set<UUID>,
    rows: CloudFullBatchRows
  ) throws -> Set<UUID> {
    var attachmentIDs: Set<UUID> = []
    for snipID in snipIDs {
      for row in try rows.publicationsBySnip.all(snipID) {
        let returns = if row.lifecycle.isLocallyPresent {
          try deletedHere.contains(snipID) && row.lifecycle.localSourceRelativePath != nil
            && rows.attachments.records.first(row.attachmentID) == nil
        } else {
          row.lifecycle.hasPublishedMetadata
        }
        if returns { attachmentIDs.insert(row.attachmentID) }
      }
    }
    return attachmentIDs
  }

  /// Files of a snip deleted here that a merge on another device has moved to another snip. The
  /// deletion doesn't cover them there. A file removed before its snip was deleted stays removed.
  func attachmentsMovedFromDeletedSnips(
    _ transitions: [CloudAttachmentTransition], namespaceKey: String, context: ModelContext
  ) throws -> Set<UUID> {
    let parents = Dictionary(transitions.compactMap { transition -> (UUID, UUID)? in
      guard case .remoteMetadataAccepted(let file, _, _, _) = transition else { return nil }
      return (file.attachmentID, file.snipID)
    }, uniquingKeysWith: { _, last in last })
    guard !parents.isEmpty else { return [] }
    let moved = try Self.cloudAttachmentPublications(namespaceKey: namespaceKey, context: context)
      .filter { row in parents[row.attachmentID].map { $0 != row.snipID } ?? false }
    guard !moved.isEmpty else { return [] }
    let snipIDs = Set(try context.fetch(FetchDescriptor<StoredSnipRecord>()).map(\.id))
    let storedIDs = Set(try context.fetch(FetchDescriptor<StoredAttachmentRecord>()).map(\.id))
    return Set(moved.filter { row in
      guard !snipIDs.contains(row.snipID) else { return false }
      return row.lifecycle.isLocallyPresent
        ? row.lifecycle.localSourceRelativePath != nil && !storedIDs.contains(row.attachmentID)
        : row.lifecycle.hasPublishedMetadata && !row.lifecycle.wasRemovedFromKeptSnip
    }.map(\.attachmentID))
  }

  /// Runs after the batch's attachment changes, which can settle a deletion or remove the
  /// attachment. Restoring one withdraws its queued metadata delete before any payload cleanup is
  /// owed. An attachment added here gets its record back, so it links to its snip once that is
  /// here. Without its local file, the staged upload replaces it, or CloudKit's copy is used.
  func restoreAttachments(
    _ attachmentIDs: Set<UUID>,
    namespaceKey: String,
    context: ModelContext
  ) throws {
    guard !attachmentIDs.isEmpty else { return }
    let uploadRoot = try cloudAttachmentUploadRoot(namespaceKey: namespaceKey)
    let stored = try context.fetch(FetchDescriptor<StoredAttachmentRecord>()).map {
      SnipAttachment(id: $0.id, fileName: $0.fileName, relativePath: $0.relativePath,
        contentType: $0.contentType, byteCount: $0.byteCount)
    }
    for row in try Self.cloudAttachmentPublications(namespaceKey: namespaceKey, context: context)
    where attachmentIDs.contains(row.attachmentID) {
      _ = row.lifecycle.restoreLocalPresence()
      guard var source = row.lifecycle.localSourceRelativePath else { continue }
      let file = try Self.validatedChild(relativePath: source, root: attachmentRootURL)
      if (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile != true {
        guard let upload = row.lifecycle.queuedUploadRelativePath,
          let copy = try? copyCloudAttachmentToDurableStorage(
            attachmentID: row.attachmentID, fileName: row.fileName,
            source: Self.validatedChild(relativePath: upload, root: uploadRoot),
            expectedByteCount: row.byteCount, expectedSHA256: row.sha256, storedAttachments: stored)
        else {
          row.lifecycle.forgetLocalSource()
          continue
        }
        source = copy.relativePath
        row.lifecycle.setLocalSource(source)
      }
      guard !stored.contains(where: { $0.id == row.attachmentID }) else { continue }
      context.insert(StoredAttachmentRecord(SnipAttachment(
        id: row.attachmentID,
        fileName: row.fileName,
        relativePath: source,
        contentType: row.contentType,
        byteCount: row.byteCount
      )))
    }
  }

  static func quarantines(
    namespaceKey: String,
    context: ModelContext
  ) throws -> [CloudStoredQuarantine] {
    try context.fetch(FetchDescriptor<StoredCloudMappingQuarantine>())
      .filter { $0.namespaceKey == namespaceKey }
      .map { record in
        guard let kind = CloudEntityKind(rawValue: record.kind),
          let format = CloudConflictFormat(rawValue: record.format)
        else {
          throw SnipLibraryError.invalidStore
        }
        let prefix = "\(namespaceKey)|quarantine|"
        guard record.id.hasPrefix(prefix) else { throw SnipLibraryError.invalidStore }
        return CloudStoredQuarantine(
          key: String(record.id.dropFirst(prefix.count)),
          reference: CloudEntityReference(kind: kind, domainID: record.domainID),
          identity: CloudTextStorageIdentity(
            zoneName: record.zoneName,
            ownerName: record.ownerName,
            recordName: record.recordName
          ),
          format: format,
          payload: record.payload
        )
      }.sorted { $0.key < $1.key }
  }

  static func insertQuarantineIfNeeded(
    _ value: CloudQuarantineInput,
    rows: CloudFullBatchRows
  ) throws {
    let id = StoredCloudMappingQuarantine.key(namespaceKey: rows.namespaceKey, key: value.key)
    if let current = try rows.quarantines.first(id) {
      guard current.kind == value.reference.kind.rawValue,
        current.domainID == value.reference.domainID,
        current.zoneName == value.identity.zoneName,
        current.ownerName == value.identity.ownerName,
        current.recordName == value.identity.recordName,
        current.format == value.format.rawValue,
        current.payload == value.payload
      else { throw CloudFullStorageError.invalidConflictReplay }
      return
    }
    rows.quarantines.insert(StoredCloudMappingQuarantine(namespaceKey: rows.namespaceKey, value: value))
  }

  static func fullEnrollmentState(
    from data: Data?
  ) throws -> CloudFullEnrollmentState {
    guard let data else {
      return CloudFullEnrollmentState(namespaceState: .notEnrolled, references: [])
    }
    if let value = try? JSONDecoder().decode(CloudFullEnrollmentState.self, from: data) {
      guard value.storageVersion == 1, value.namespaceState.storageVersion == 1 else {
        throw SnipLibraryError.invalidStore
      }
      return value
    }
    let references = try JSONDecoder().decode(Set<CloudEntityReference>.self, from: data)
    return CloudFullEnrollmentState(
      namespaceState: .legacy(hasReferences: !references.isEmpty),
      references: references
    )
  }

  static func fullRecoveryEventKey(_ batchID: UUID) -> String {
    "full-recovery-\(batchID.uuidString.lowercased())"
  }

  /// The event a batch's recovery input is stored as. Events are keyed by batch ID, and one batch
  /// can both fail to read a record and move a deleted list's snips to Inbox, so the move is stored
  /// under an ID derived from the batch's. Staged batches keep the batch's own ID, because every
  /// version requires it there, and every version can read the stored event because its key and
  /// contents still agree.
  static func storedFullRecovery(_ input: CloudFullRecoveryInput) -> CloudFullRecoveryInput {
    guard input.kind == .deletedListPlacement else { return input }
    return CloudFullRecoveryInput(
      namespaceKey: input.namespaceKey,
      batchID: SnipLibraryTransferPlanner.derivedUUID(
        transitionID: input.batchID, sourceID: deletedListPlacementSalt),
      kind: input.kind,
      outboundData: input.outboundData,
      resultData: input.resultData
    )
  }

  private static let deletedListPlacementSalt =
    UUID(uuidString: "55555555-5555-5555-8555-555555555555")!

  static func insertFullRecoveryIfNeeded(
    _ input: CloudFullRecoveryInput,
    rows: CloudFullBatchRows
  ) throws {
    guard input.namespaceKey == rows.namespaceKey else { throw CloudFullStorageError.invalidBatchReplay }
    let eventKey = fullRecoveryEventKey(input.batchID)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = try CloudWirePayloadEnvelope(
      format: .fullRecordV1,
      payload: encoder.encode(input)
    ).encoded()
    let stored = try rows.recoveryEvents.all(eventKey)
    guard stored.isEmpty else {
      guard stored.allSatisfy({ $0.payload == payload }) else { throw CloudFullStorageError.invalidBatchReplay }
      return
    }
    rows.recoveryEvents.insert(
      StoredCloudRecoveryEvent(
        namespaceKey: input.namespaceKey,
        eventKey: eventKey,
        payload: payload
      )
    )
  }

  /// Applies the changes to one failed fetch. A damaged store can hold several copies of its
  /// event. Sync plans one change for each, so they must all agree and leave no copy out.
  static func applyFullRecoveryChanges(
    _ changes: [CloudFullRecoveryChange],
    rows: CloudFullBatchRows
  ) throws {
    guard let change = changes.first, changes.allSatisfy({ $0 == change }) else {
      throw CloudFullStorageError.invalidBatchReplay
    }
    let namespaceKey = rows.namespaceKey
    let expected = change.expected
    guard expected.namespaceKey == namespaceKey, expected.storageVersion == 1,
      expected.kind == .retryableFetch || expected.kind == .terminalFetch
    else { throw CloudFullStorageError.invalidBatchReplay }
    if let replacement = change.replacement {
      guard replacement.namespaceKey == namespaceKey,
        replacement.batchID == expected.batchID, replacement.storageVersion == 1,
        replacement.kind == .retryableFetch || replacement.kind == .terminalFetch
      else { throw CloudFullStorageError.invalidBatchReplay }
    }
    let stored = try rows.recoveryEvents.all(fullRecoveryEventKey(expected.batchID))
    guard stored.count == changes.count, try stored.allSatisfy({ event in
      guard let envelope = CloudWirePayloadEnvelope.decode(event.payload),
        envelope.format == .fullRecordV1
      else { return false }
      return try JSONDecoder().decode(CloudFullRecoveryInput.self, from: envelope.payload) == expected
    }) else { throw CloudFullStorageError.invalidBatchReplay }
    guard let replacement = change.replacement else {
      for event in stored { rows.recoveryEvents.delete(event) }
      return
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = try CloudWirePayloadEnvelope(
      format: .fullRecordV1, payload: encoder.encode(replacement)
    ).encoded()
    for event in stored { event.payload = payload }
  }

  static func fullBatchData(_ value: CloudFullBatchCommit) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = try encoder.encode(value)
    return try CloudWirePayloadEnvelope(format: .fullRecordV1, payload: payload).encoded()
  }

  static func batchReceiptDigest(
    _ value: CloudFullBatchCommit,
    encoded: Data
  ) -> Data {
    Data(SHA256.hash(data: value.rawBatchData ?? encoded))
  }

  static func validateLocalMutation(
    _ mutation: CloudFullLocalMutation,
    precondition: CloudLocalPrecondition,
    for accepted: CloudAcceptedEntityInput,
    rows: CloudFullBatchRows
  ) throws {
    let reference = accepted.reference
    let mutationMatchesReference = switch mutation {
    case .none:
      switch precondition {
      case .none, .exactSnip, .exactList, .requireMissing: true
      }
    case .upsertSnip(let value):
      reference.kind == .snip && reference.domainID == value.snipID
    case .upsertList(let value):
      reference.kind == .list && reference.domainID == value.id
    case .removeSnip(let id):
      reference.kind == .snip && reference.domainID == id
    case .removeList(let id):
      reference.kind == .list && reference.domainID == id && id != SnipList.inbox.id
    case .recoverDeletedSnip(let original, let recovered, let attachmentIDs):
      reference.kind == .snip
        && reference.domainID == original.snipID
        && recovered.snipID != original.snipID
        && recovered.requestID != original.requestID
        && recovered.listID == SnipList.inbox.id
        && Set(attachmentIDs).count == attachmentIDs.count
    case .removeListAndMoveSnips(let list, let snips):
      reference.kind == .list
        && reference.domainID == list.listID
        && list.listID != SnipList.inbox.id
        && snips.allSatisfy { $0.listID == list.listID }
        && Set(snips.map(\.snipID)).count == snips.count
    }
    guard mutationMatchesReference else { throw CloudFullStorageError.invalidLocalMutation }
    switch (mutation, precondition) {
    case (.none, .none):
      return
    case (.none, .requireMissing):
      let exists = switch reference.kind {
      case .snip: try rows.snips.first(reference.domainID) != nil
      case .list: try rows.lists.first(reference.domainID) != nil
      }
      guard !exists else { throw CloudFullStorageError.staleLocalEntity }
    case (.none, .exactSnip(let expected)):
      guard let record = try rows.snips.first(expected.snipID),
        try matches(record, expected: expected, rows: rows)
      else { throw CloudFullStorageError.staleLocalEntity }
    case (.none, .exactList(let expected)):
      guard let record = try rows.lists.first(expected.listID),
        try matches(record, expected: expected, rows: rows)
      else { throw CloudFullStorageError.staleLocalEntity }
    case (.upsertSnip(let value), .requireMissing):
      guard try rows.snips.first(value.snipID) == nil else {
        throw CloudFullStorageError.staleLocalEntity
      }
    case (.upsertSnip(let value), .exactSnip(let expected)):
      guard value.snipID == expected.snipID,
        let record = try rows.snips.first(value.snipID),
        try matches(record, expected: expected, rows: rows)
      else { throw CloudFullStorageError.staleLocalEntity }
    case (.upsertList(let value), .requireMissing):
      guard try rows.lists.first(value.id) == nil else {
        throw CloudFullStorageError.staleLocalEntity
      }
    case (.upsertList(let value), .exactList(let expected)):
      guard value.id == expected.listID,
        let record = try rows.lists.first(value.id),
        try matches(record, expected: expected, rows: rows)
      else { throw CloudFullStorageError.staleLocalEntity }
    case (.removeSnip(let id), .exactSnip(let expected)):
      // Attachment-only edits bump the timestamp without changing the synced snip fields.
      guard id == expected.snipID,
        let record = try rows.snips.first(id),
        record.updatedAt == expected.updatedAt,
        try matches(record, expected: expected, rows: rows)
      else { throw CloudFullStorageError.staleLocalEntity }
    case (.removeList(let id), .exactList(let expected)):
      guard id == expected.listID,
        let record = try rows.lists.first(id),
        try matches(record, expected: expected, rows: rows)
      else { throw CloudFullStorageError.staleLocalEntity }
    case (
      .recoverDeletedSnip(let original, let recovered, let attachmentIDs),
      .exactSnip(let expected)
    ):
      let originalID = original.snipID
      let references = try rows.context.fetch(FetchDescriptor(
        predicate: #Predicate<StoredSnipAttachmentReference> { $0.snipID == originalID }
      ))
      guard original == expected,
        let record = try rows.snips.first(original.snipID),
        try rows.snips.first(recovered.snipID) == nil,
        try matches(record, expected: original, rows: rows),
        Set(references.map(\.attachmentID)) == Set(attachmentIDs)
      else { throw CloudFullStorageError.staleLocalEntity }
    case (.removeListAndMoveSnips(let expected, let movedSnips), .exactList(let precondition)):
      let listID = expected.listID
      let listSnips = try rows.context.fetch(FetchDescriptor(
        predicate: #Predicate<StoredSnipRecord> { $0.listID == listID }
      ))
      let listSnipsByID = try Dictionary(uniqueStoredRows: listSnips.map { ($0.id, $0) })
      guard expected == precondition,
        let record = try rows.lists.first(expected.listID),
        try matches(record, expected: expected, rows: rows),
        Set(listSnipsByID.keys) == Set(movedSnips.map(\.snipID)),
        try movedSnips.allSatisfy({ expectedSnip in
          guard let snip = listSnipsByID[expectedSnip.snipID] else {
            return false
          }
          return try matches(snip, expected: expectedSnip, rows: rows)
        })
      else { throw CloudFullStorageError.staleLocalEntity }
    default:
      throw CloudFullStorageError.invalidLocalMutation
    }
  }

  static func matches(
    _ record: StoredSnipRecord,
    expected: CloudLocalSnipMutation,
    rows: CloudFullBatchRows
  ) throws -> Bool {
    let metadataID = StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: record.id)
    guard let orderData = try rows.metadata.first(metadataID)?.orderKeyData else {
      return false
    }
    let orderKey = try SnipOrderKey(data: orderData)
    let pinnedAt = try rows.pins.first(record.id)?.pinnedAt
    let doneAt = try rows.doneDates.first(record.id)?.doneAt
    let source = StoredSnipRecord.persistedSource(
      origin: expected.origin,
      source: expected.source
    )
    return record.id == expected.snipID
      && record.requestID == expected.requestID
      && record.createdAt == expected.createdAt
      && record.content == expected.content
      && record.origin == expected.origin.rawValue
      && record.sourceApplicationName == source.applicationName
      && record.sourceWindowTitle == source.windowTitle
      && record.sourceURL == source.url
      && record.listID == expected.listID
      && record.isDone == expected.isDone
      && pinnedAt == expected.pinnedAt
      && doneAt == expected.doneAt
      && orderKey == expected.orderKey
  }

  static func matches(
    _ record: StoredListRecord,
    expected: CloudLocalListMutation,
    rows: CloudFullBatchRows
  ) throws -> Bool {
    let metadataID = StoredLibraryMetadataRecord.identifier(kind: .list, domainID: record.id)
    guard let value = try rows.metadata.first(metadataID) else { return false }
    let orderKey = try SnipOrderKey(data: value.orderKeyData)
    return record.id == expected.listID
      && (value.desiredName ?? record.name) == expected.desiredName
      && record.systemImage == expected.systemImage
      && record.color == expected.color
      && orderKey == expected.orderKey
  }

  static func applyLocalMutation(
    _ mutation: CloudFullLocalMutation,
    rows: CloudFullBatchRows
  ) throws {
    switch mutation {
    case .none:
      return
    case .upsertSnip(let value):
      try rows.setPinnedAt(value.pinnedAt, snipID: value.snipID)
      try rows.setDoneAt(value.doneAt, snipID: value.snipID)
      if let record = try rows.snips.first(value.snipID) {
        record.requestID = value.requestID
        record.createdAt = value.createdAt
        record.updatedAt = value.updatedAt
        record.content = value.content
        record.origin = value.origin.rawValue
        let source = StoredSnipRecord.persistedSource(origin: value.origin, source: value.source)
        record.sourceApplicationName = source.applicationName
        record.sourceWindowTitle = source.windowTitle
        record.sourceURL = source.url
        record.listID = value.listID
        record.isDone = value.pinnedAt == nil && value.isDone
      } else {
        rows.snips.insert(
          StoredSnipRecord(
            Snip(
              id: value.snipID,
              requestID: value.requestID,
              createdAt: value.createdAt,
              updatedAt: value.updatedAt,
              content: value.content,
              origin: value.origin,
              source: value.source,
              listID: value.listID,
              isDone: value.isDone,
              doneAt: value.doneAt,
              pinnedAt: value.pinnedAt,
              manualSortKey: value.orderKey
            )
          )
        )
      }
      if try rows.requests.first(value.requestID) == nil {
        rows.requests.insert(StoredRequestRecord(id: value.requestID))
      }
      try upsertMetadata(
        kind: .snip,
        domainID: value.snipID,
        orderKey: value.orderKey,
        desiredName: nil,
        rows: rows
      )
    case .upsertList(let value):
      if let record = try rows.lists.first(value.id) {
        record.name = value.resolvedName
        record.systemImage = value.systemImage
        record.color = value.color
      } else {
        rows.lists.insert(StoredListRecord(value))
      }
      try upsertMetadata(
        kind: .list,
        domainID: value.id,
        orderKey: value.sortKey,
        desiredName: value.desiredName,
        rows: rows
      )
    case .removeSnip(let id):
      try rows.setPinnedAt(nil, snipID: id)
      try rows.setDoneAt(nil, snipID: id)
      let removed = try rows.attachments.linksBySnip.all(id)
      for reference in removed {
        rows.attachments.linksByAttachment.forget(reference)
        rows.attachments.linksBySnip.delete(reference)
      }
      // Attachment metadata can arrive in a later fetch than its parent tombstone.
      // Keep detached durable records available for a later remote reparent.
      for attachmentID in Set(removed.map(\.attachmentID)) {
        guard try rows.attachments.linksByAttachment.first(attachmentID) == nil else { continue }
        for attachment in try rows.attachments.records.all(attachmentID)
          where attachment.relativePath.hasPrefix("CloudDownloads/")
        {
          rows.attachments.records.delete(attachment)
        }
      }
      try rows.snips.deleteAll(id)
      try removeMetadata(kind: .snip, domainID: id, rows: rows)
    case .removeList(let id):
      try rows.lists.deleteAll(id)
      try removeMetadata(kind: .list, domainID: id, rows: rows)
    case .recoverDeletedSnip(let original, let recovered, _):
      let originalID = original.snipID
      try rows.snips.deleteAll(originalID)
      try rows.setPinnedAt(nil, snipID: original.snipID)
      try rows.setPinnedAt(recovered.pinnedAt, snipID: recovered.snipID)
      try rows.setDoneAt(nil, snipID: original.snipID)
      try rows.setDoneAt(recovered.doneAt, snipID: recovered.snipID)
      rows.snips.insert(StoredSnipRecord(Snip(
        id: recovered.snipID,
        requestID: recovered.requestID,
        createdAt: recovered.createdAt,
        updatedAt: recovered.updatedAt,
        content: recovered.content,
        origin: recovered.origin,
        source: recovered.source,
        listID: recovered.listID,
        isDone: recovered.isDone,
        doneAt: recovered.doneAt,
        pinnedAt: recovered.pinnedAt,
        manualSortKey: recovered.orderKey
      )))
      for reference in try rows.context.fetch(FetchDescriptor(
        predicate: #Predicate<StoredSnipAttachmentReference> { $0.snipID == originalID }
      )) {
        reference.snipID = recovered.snipID
        reference.id = StoredSnipAttachmentReference.identifier(
          snipID: recovered.snipID,
          attachmentID: reference.attachmentID
        )
      }
      if try rows.requests.first(recovered.requestID) == nil {
        rows.requests.insert(StoredRequestRecord(id: recovered.requestID))
      }
      try removeMetadata(kind: .snip, domainID: original.snipID, rows: rows)
      try upsertMetadata(
        kind: .snip,
        domainID: recovered.snipID,
        orderKey: recovered.orderKey,
        desiredName: nil,
        rows: rows
      )
    case .removeListAndMoveSnips(let list, _):
      let listID = list.listID
      for record in try rows.context.fetch(FetchDescriptor(
        predicate: #Predicate<StoredSnipRecord> { $0.listID == listID }
      )) {
        record.listID = SnipList.inbox.id
      }
      try rows.lists.deleteAll(listID)
      try removeMetadata(kind: .list, domainID: list.listID, rows: rows)
    }
  }

  static func upsertMetadata(
    kind: StoredLibraryMetadataKind,
    domainID: UUID,
    orderKey: SnipOrderKey,
    desiredName: String?,
    rows: CloudFullBatchRows
  ) throws {
    let id = StoredLibraryMetadataRecord.identifier(kind: kind, domainID: domainID)
    if let current = try rows.metadata.first(id) {
      current.update(orderKey: orderKey, desiredName: desiredName)
    } else {
      rows.metadata.insert(
        StoredLibraryMetadataRecord(
          kind: kind,
          domainID: domainID,
          orderKey: orderKey,
          desiredName: desiredName
        )
      )
    }
  }

  static func removeMetadata(
    kind: StoredLibraryMetadataKind,
    domainID: UUID,
    rows: CloudFullBatchRows
  ) throws {
    try rows.metadata.deleteAll(StoredLibraryMetadataRecord.identifier(kind: kind, domainID: domainID))
  }

  static func resolveStoredListNames(context: ModelContext) throws {
    let records = try context.fetch(FetchDescriptor<StoredListRecord>())
    let metadata = try context.fetch(FetchDescriptor<StoredLibraryMetadataRecord>())
    let byID = try Dictionary(uniqueStoredRows: metadata.map { ($0.id, $0) })
    let lists = try records.map { record -> SnipList in
      let value = byID[StoredLibraryMetadataRecord.identifier(kind: .list, domainID: record.id)]
      return SnipList(
        id: record.id,
        desiredName: value?.desiredName ?? record.name,
        resolvedName: record.name,
        systemImage: record.systemImage,
        color: record.color,
        sortKey: try value.map { try SnipOrderKey(data: $0.orderKeyData) }
          ?? .legacy(Int64(record.position))
      )
    }
    let resolved = SnipListNameAllocator.resolving(lists)
    for list in resolved {
      records.first(where: { $0.id == list.id })?.name = list.resolvedName
    }
  }
}
