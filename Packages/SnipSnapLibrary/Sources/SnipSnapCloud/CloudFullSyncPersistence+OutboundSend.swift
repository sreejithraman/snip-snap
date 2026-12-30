import Foundation
import SnipSnapCore
import SnipSnapPersistence

extension CloudFullSyncPersistence {
  package func outboundAdmission() async throws -> CloudRecordOutboundAdmission {
    let stored = try await library.cloudFullStorageSnapshot(namespaceKey: namespaceKey)
    let recovery = try await library.cloudFullRecoveryEvents(namespaceKey: namespaceKey)
    let archived = corruptShadowRecovery(in: stored)
    var archivedIDs = archived.blockedRecordIDs
    if !archivedIDs.isEmpty {
      let attachments = try await library.cloudAttachmentStorageSnapshot(namespaceKey: namespaceKey)
      archivedIDs.formUnion(Self.fileRecordIDs(of: archived.blockedReferences, in: attachments))
    }
    return CloudRecordOutboundAdmission(blockedRecordIDs: try Self.failedFetchRecordIDs(recovery).union(archivedIDs),
      blocksAll: stored.namespaceState.phase == .blocked || recovery.contains { $0.kind == .destructiveReset })
  }

  /// The files of a held snip wait with it. Deleting them would leave a snip that comes back
  /// without its files.
  private static func fileRecordIDs(
    of references: Set<CloudEntityReference>,
    in attachments: CloudAttachmentStorageSnapshot
  ) -> Set<CloudRecordID> {
    Set(attachments.publications.filter {
      references.contains(CloudEntityReference(kind: .snip, domainID: $0.metadata.snipID))
    }.map { recordID($0.metadataIdentity) })
  }

  package func clearRetryableRecoveryEvents(
    kind: CloudFullRecoveryKind
  ) async throws -> Bool {
    guard kind == .retryableFetch || kind == .retryableSend else { return false }
    let recovery = try await library.cloudFullRecoveryEvents(namespaceKey: namespaceKey)
      .filter { $0.kind == kind && !Self.hasFailedFetchRecords($0) }
    guard !recovery.isEmpty else { return false }
    let keys = Set(recovery.map {
      "full-recovery-\($0.batchID.uuidString.lowercased())"
    })
    try await library.clearCloudFullRecoveryEvents(namespaceKey: namespaceKey, keys: keys)
    return true
  }

  package func isSyncSettled() async throws -> Bool {
    let plan = try await mutate { try await self.planWithinMutation() }
    guard plan.batch.operations.isEmpty, plan.batch.zonesToSave.isEmpty, !plan.holdsDeletes else { return false }
    // A plan with no work left the accepted rows as it read them, and only the coordinator, which
    // is waiting for this check, commits new ones. The user can still settle a review meanwhile.
    guard plan.stored.namespaceState.phase == .active else { return false }
    return try await unresolvedSyncIssue(in: plan.stored) == nil
  }

  package func unresolvedSyncIssue() async throws -> SyncedContentSyncIssue? {
    try await unresolvedSyncIssue(
      in: library.cloudFullStorageSnapshot(namespaceKey: namespaceKey))
  }

  private func unresolvedSyncIssue(
    in stored: CloudFullStorageSnapshot
  ) async throws -> SyncedContentSyncIssue? {
    let recovery = try await library.cloudFullRecoveryEvents(namespaceKey: namespaceKey)
    let attachments = try await library.cloudAttachmentStorageSnapshot(namespaceKey: namespaceKey)
    var issues = recovery.compactMap(Self.storedSyncIssue(for:))
    // A conflict with a recovery review waits for the user in Needs Attention (ADR 0014).
    // Only a conflict the user cannot review is a sync issue.
    let hasUnreviewableConflict = try await library.hasConflictWithoutReview(namespaceKey: namespaceKey)
    if stored.namespaceState.phase == .blocked
      || hasUnreviewableConflict
      || corruptShadowRecovery(in: stored).needsAttention
    {
      issues.append(.appDataIssue)
    }
    issues += attachments.publications.compactMap(\.lastFailure).map(Self.syncIssue(for:))
    issues += attachments.cleanups.compactMap(\.lastFailure).map(Self.syncIssue(for:))
    return CloudSyncIssueError.preferredIssue(from: issues)
  }

  @discardableResult
  package func prepareManualRetry() async throws -> Bool {
    try await mutate { try await self.prepareManualRetryWithinMutation() }
  }

  private func prepareManualRetryWithinMutation() async throws -> Bool {
    let stored = try await library.cloudFullStorageSnapshot(namespaceKey: namespaceKey)
    let recovery = try await library.cloudFullRecoveryEvents(namespaceKey: namespaceKey)
    let keys = Set(recovery.compactMap { event -> String? in
      guard event.kind == .terminalFetch || event.kind == .terminalSend,
        !Self.hasFailedFetchRecords(event)
      else { return nil }
      guard let issues = Self.storedSyncIssues(for: event),
        issues.allSatisfy(\.canRetry)
      else { return nil }
      return "full-recovery-\(event.batchID.uuidString.lowercased())"
    })
    if !keys.isEmpty {
      try await library.clearCloudFullRecoveryEvents(namespaceKey: namespaceKey, keys: keys)
    }
    try await library.clearManuallyRetryableCloudAttachmentFailures(namespaceKey: namespaceKey)
    // An incremental empty fetch cannot establish an active namespace. Retry the
    // full inventory before allowing newly created local content to enroll.
    return stored.namespaceState.phase == .remoteChecked
      || !stored.deferredEntities.isEmpty
      || corruptShadowRecovery(in: stored).needsRecovery
      || recovery.contains(where: Self.hasFailedFetchRecords)
  }

  private static func syncIssue(for failure: CloudAttachmentFailure) -> SyncedContentSyncIssue {
    switch failure {
    case .retryable: .someChangesPending
    case .quotaExceeded: .iCloudStorageFull
    case .updateRequired: .updateRequired
    case .accessDenied: .accessDenied
    case .attachmentMissing: .attachmentMissing
    case .rejected, .invalidRecord: .appDataIssue
    case .zoneMissing: .appDataIssue
    case .localStorage: .attachmentUnavailable
    }
  }

  package func pendingChanges() async throws -> CloudOutboundBatch {
    try await mutate { try await self.planWithinMutation().batch }
  }

  /// The outbound work, and the accepted rows it was planned from. `holdsDeletes` is true when a
  /// delete was left out because its Undo is still open.
  private func planWithinMutation() async throws -> (
    batch: CloudOutboundBatch, stored: CloudFullStorageSnapshot, holdsDeletes: Bool
  ) {
    // The durable local rows and request ledger, compared with the durable accepted shadows,
    // are the change-history seam. Share imports use this same path; keep one sync driver and
    // do not add a second Share-only queue or cursor.
    let stored = try await library.cloudFullStorageSnapshot(namespaceKey: namespaceKey)
    guard stored.namespaceState.phase != .blocked else {
      snipMatches = [:]
      diagnostics.record(.syncSnapshot(scope: .records, environment: CloudSyncDiagnostics.environment,
        phase: .blocked, reason: .namespaceBlocked))
      return (CloudOutboundBatch(operations: [], zonesToSave: []), stored, false)
    }
    let local: SnipLibrarySnapshot
    if let payloadZone {
      local = try await library.reconcileCloudAttachments(
        namespaceKey: namespaceKey,
        metadataZoneName: dataZone.name,
        metadataOwnerName: dataZone.ownerName,
        payloadZoneName: payloadZone.name,
        payloadOwnerName: payloadZone.ownerName
      )
    } else {
      local = try await library.checkedSnapshot(sortedBy: .manual)
    }
    var attachments = try await library.cloudAttachmentStorageSnapshot(namespaceKey: namespaceKey)
    let unsupportedAttachments = CloudAttachmentTransferCoordinator.unsupportedFiles(
      in: attachments,
      policy: attachmentPolicy
    )
    if !unsupportedAttachments.isEmpty {
      try await library.quarantineCloudAttachmentOperations(
        namespaceKey: namespaceKey,
        publicationIDs: Set(unsupportedAttachments.map(\.attachmentID)),
        cleanupIdentities: []
      )
      attachments = try await library.cloudAttachmentStorageSnapshot(namespaceKey: namespaceKey)
    }
    let acceptedValues = stored.readyEntities + stored.deferredEntities
    let snips = Dictionary(uniqueKeysWithValues: local.snips.map { ($0.id, $0) })
    let lists = Dictionary(uniqueKeysWithValues: local.lists.map { ($0.id, $0) })
    // Undo brought these back after their deletion was queued. The deletion may already have
    // reached iCloud, so it stays stored until a save proves the record is still there.
    let restoredDeletes = Set(stored.pendingDeletes.map(\.reference).filter {
      $0.kind == .snip && snips[$0.domainID] != nil
    })
    let priorMatches = snipMatches
    var proofs: [UUID: CloudSnipMatchProof] = [:]
    var matches: [UUID: CloudSnipMatchProof] = [:]
    var acceptedSnips: [UUID: CloudTypedSnipRecord] = [:]
    var acceptedLists: [UUID: CloudTypedListRecord] = [:]
    var corruptAccepted: [CloudAcceptedEntity] = []
    for value in acceptedValues {
      do {
        switch value.reference.kind {
        case .snip:
          let id = value.reference.domainID
          if let snip = snips[id] {
            let proof = CloudSnipMatchProof(
              accepted: value, local: Self.snipFields(snip, accepted: nil))
            if priorMatches[id] == proof, !restoredDeletes.contains(value.reference) {
              matches[id] = proof
              continue
            }
            proofs[id] = proof
          }
          let record = try Self.snipRecord(value)
          _ = try Self.snipFields(record)
          acceptedSnips[id] = record
        case .list:
          let record = try Self.listRecord(value)
          _ = try Self.listFields(record)
          acceptedLists[value.reference.domainID] = record
        }
      } catch {
        corruptAccepted.append(value)
      }
    }
    if !corruptAccepted.isEmpty {
      try await library.quarantineCorruptCloudEntities(
        namespaceKey: namespaceKey,
        values: corruptAccepted
      )
      throw CloudSyncIssueError(.appDataIssue)
    }
    let accepted = try Dictionary(uniqueStoredRows:
      acceptedValues.map { ($0.reference, $0) }
    )
    let conflicted = Set(stored.conflicts.map(\.reference))
    // Delete conflicts stored by earlier builds have no review, so they don't decode here.
    let reviewedSnips = Set(stored.conflicts.filter {
      $0.reference.kind == .snip && $0.format == .snipMergeV1
        && (try? JSONDecoder().decode(CloudSnipConflictPayload.self, from: $0.payload)) != nil
    }.map(\.reference))
    let archivedReferences = corruptShadowRecovery(in: stored).blockedReferences
    var eligible = stored.enrolledEntities
    if stored.namespaceState.phase == .active {
      eligible.formUnion(local.lists.map {
        CloudEntityReference(kind: .list, domainID: $0.id)
      })
      eligible.formUnion(local.snips.map {
        CloudEntityReference(kind: .snip, domainID: $0.id)
      })
    }
    let recovery = try await library.cloudFullRecoveryEvents(namespaceKey: namespaceKey)
    let failedFetchIDs = try Self.failedFetchRecordIDs(recovery)
    let locallyDeletedAccepted: Set<CloudEntityReference> = Set(
      (stored.readyEntities + stored.deferredEntities).compactMap {
        entity -> CloudEntityReference? in
        guard entity.reference.kind == .snip,
          snips[entity.reference.domainID] == nil,
          entity.wasMaterializedBeforeDeferral
        else { return nil }
        return entity.reference
      }
    )
    eligible.formUnion(locallyDeletedAccepted)
    let deletedListPlacements = try recovery.filter { $0.kind == .deletedListPlacement }
      .reduce(into: [UUID: Set<UUID>]()) { result, recovery in
        for (deletedListID, snipIDs) in try Self.deletedListPlacements(in: recovery) {
          for snipID in snipIDs { result[snipID, default: []].insert(deletedListID) }
        }
    }
    eligible.subtract(Set(stored.deferredEntities.compactMap { entity in
      if locallyDeletedAccepted.contains(entity.reference) { return nil }
      guard entity.reference.kind == .snip,
        let deferredListID = entity.dependencyListID,
        deletedListPlacements[entity.reference.domainID]?.contains(deferredListID) == true,
        let currentListID = snips[entity.reference.domainID]?.listID,
        currentListID != deferredListID,
        currentListID == SnipList.inbox.id || stored.enrolledEntities.contains(
          CloudEntityReference(kind: .list, domainID: currentListID)
        )
      else { return entity.reference }
      return nil
    }))
    let newlyDeleted = eligible.compactMap { reference -> CloudPendingDelete? in
      guard !archivedReferences.contains(reference), !conflicted.contains(reference),
        let base = accepted[reference] else { return nil }
      let isMissing = switch reference.kind {
      case .snip: snips[reference.domainID] == nil
      case .list: lists[reference.domainID] == nil
      }
      return isMissing
        ? CloudPendingDelete(reference: reference, identity: base.identity)
        : nil
    }
    try await library.stageCloudPendingDeletes(namespaceKey: namespaceKey, values: newlyDeleted)
    var pendingDeletes = try Dictionary(uniqueStoredRows:
      stored.pendingDeletes.map { ($0.reference, $0) }
    )
    for value in newlyDeleted {
      if let current = pendingDeletes[value.reference], current != value {
        throw CloudTransportError.invalidRecord
      }
      pendingDeletes[value.reference] = value
    }
    for reference in restoredDeletes { pendingDeletes[reference] = nil }
    eligible.formUnion(pendingDeletes.keys)
    var operations: [CloudOutboundOperation] = []
    var hasEligiblePayloadSave = false
    var holdsDeletes = false
    for reference in eligible.sorted(by: Self.referenceOrder) {
      if archivedReferences.contains(reference) { continue }
      if pendingDeletes[reference] != nil {
        // Undo can leave a deletion queued beside a review. It waits for the user (ADR 0014).
        if reviewedSnips.contains(reference) { continue }
        guard let base = accepted[reference] else { throw CloudTransportError.invalidRecord }
        operations.append(.delete(Self.recordID(base.identity), base: try Self.shadow(base)))
        continue
      }
      if conflicted.contains(reference) { continue }
      let base = accepted[reference]
      switch reference.kind {
      case .snip:
        if let snip = snips[reference.domainID] {
          if matches[reference.domainID] != nil { continue }
          if let typed = acceptedSnips[reference.domainID] {
            if !restoredDeletes.contains(reference), try Self.sameSnipFields(
              Self.snipFields(typed),
              Self.snipFields(snip, accepted: typed)
            ) {
              matches[reference.domainID] = proofs[reference.domainID]
              continue
            }
            operations.append(.save(try CloudFullRecordCodec.snipDraft(snip, accepted: typed)))
          } else {
            operations.append(.save(try CloudFullRecordCodec.snipDraft(snip, in: dataZone)))
          }
        } else if let base {
          operations.append(.delete(Self.recordID(base.identity), base: try Self.shadow(base)))
        }
      case .list:
        if let list = lists[reference.domainID] {
          if let typed = acceptedLists[reference.domainID] {
            if try Self.sameListFields(
              Self.listFields(typed),
              Self.listFields(list, updatedAt: .distantPast)
            ) {
              continue
            }
            operations.append(
              .save(try CloudFullRecordCodec.listDraft(list, updatedAt: now(), accepted: typed))
            )
          } else {
            operations.append(
              .save(try CloudFullRecordCodec.listDraft(list, updatedAt: now(), in: dataZone))
            )
          }
        } else if let base {
          operations.append(.delete(Self.recordID(base.identity), base: try Self.shadow(base)))
        }
      }
    }
    snipMatches = matches
    if let payloadZone {
      let attachmentPlan = Self.attachmentOperations(
        attachments,
        dataZone: dataZone,
        payloadZone: payloadZone
      )
      if !attachmentPlan.invalidPublicationIDs.isEmpty
        || !attachmentPlan.invalidCleanupIdentities.isEmpty
      {
        try await library.quarantineCloudAttachmentOperations(
          namespaceKey: namespaceKey,
          publicationIDs: attachmentPlan.invalidPublicationIDs,
          cleanupIdentities: attachmentPlan.invalidCleanupIdentities
        )
      }
      let heldFileIDs = Self.fileRecordIDs(of: archivedReferences, in: attachments)
      operations.append(contentsOf: attachmentPlan.operations.filter { !heldFileIDs.contains($0.id) })
      hasEligiblePayloadSave = attachmentPlan.operations.contains { operation in
        guard !failedFetchIDs.contains(operation.id) else { return false }
        guard case .save(let draft) = operation else { return false }
        return draft.recordType == CloudAttachmentRecordCodec.payloadRecordType
      }
    }
    // Includes what this plan is about to leave out.
    let unsent = Set(operations.map(\.id))
    // Undo needs iCloud's copy of a file that isn't here. The delete stays queued, so if Undo
    // ends or the app quits, a later plan sends it. Other work isn't affected.
    let heldSnips = await library.snipsWithHeldDeletes().filter { snips[$0] == nil }
    if !heldSnips.isEmpty {
      let heldIDs = Set(heldSnips.compactMap { id in
        accepted[CloudEntityReference(kind: .snip, domainID: id)].map { Self.recordID($0.identity) }
      }).union(attachments.publications.filter { heldSnips.contains($0.metadata.snipID) }
        .map { CloudAttachmentRecordCodec.recordID($0.metadataIdentity) })
      let planned = operations.count
      operations.removeAll { operation in
        guard case .delete(let id, _) = operation else { return false }
        return heldIDs.contains(id)
      }
      holdsDeletes = operations.count != planned
    }
    var zonesToSave: Set<CloudZoneID> = stored.namespaceState.zoneCreationPending
      ? [dataZone] : []
    if let payloadZone, hasEligiblePayloadSave {
      zonesToSave.insert(payloadZone)
    }
    let batch = CloudOutboundBatch(
      operations: operations.filter { !failedFetchIDs.contains($0.id) }
        .sorted { Self.operationOrder($0) < Self.operationOrder($1) },
      zonesToSave: zonesToSave
    )
    // These leave unsent changes out of `operations`, so they keep every full-storage error.
    if stored.namespaceState.phase == .active, stored.deferredEntities.isEmpty, stored.conflicts.isEmpty,
      archivedReferences.isEmpty, zonesToSave.isEmpty
    {
      let finished = recovery.filter { Self.isFullStorageError($0, withNoneOf: unsent) }
      if !finished.isEmpty {
        try await library.clearCloudFullRecoveryEvents(
          namespaceKey: namespaceKey, keys: Set(finished.map(Self.recoveryKey)))
      }
    }
    let phase: AppDiagnosticSyncPhase = switch stored.namespaceState.phase {
    case .notEnrolled: .uninitialized
    case .remoteChecked: .remoteChecked
    case .remoteCheckedMissingZone: .remoteCheckedMissingZone
    case .seeding: .seeding
    case .active: .active
    case .blocked: .blocked
    }
    diagnostics.record(.syncSnapshot(scope: .records, environment: CloudSyncDiagnostics.environment,
      phase: phase, reason: failedFetchIDs.isEmpty ? nil : .recordBlocked,
      pendingUploads: batch.operations.count, pendingDownloads: stored.deferredEntities.count,
      blockedRecords: failedFetchIDs.count))
    return (batch, stored, holdsDeletes)
  }

  /// Whether iCloud refused a send only because storage was full, and none of its refused records
  /// still need sending. A file that didn't fit keeps its own error.
  private static func isFullStorageError(
    _ event: CloudFullRecoveryInput, withNoneOf unsent: Set<CloudRecordID>
  ) -> Bool {
    guard event.kind == .terminalSend, let issues = storedSyncIssues(for: event),
      issues.allSatisfy({ $0 == .iCloudStorageFull || $0.retriesAutomatically }),
      let raw = try? JSONDecoder().decode(RawStagedBatch.self, from: event.resultData),
      case .sent(let sent) = raw.batch
    else { return false }
    return sent.items.allSatisfy { item in
      if case .failed(let id, _) = item { !unsent.contains(id) } else { true }
    }
  }

  private struct AttachmentOperationPlan {
    var operations: [CloudOutboundOperation] = []
    var invalidPublicationIDs: Set<UUID> = []
    var invalidCleanupIdentities: Set<CloudTextStorageIdentity> = []
  }

  private static func attachmentOperations(
    _ snapshot: CloudAttachmentStorageSnapshot,
    dataZone: CloudZoneID,
    payloadZone: CloudZoneID
  ) -> AttachmentOperationPlan {
    let publications = snapshot.publications.sorted {
      $0.metadata.attachmentID.uuidString < $1.metadata.attachmentID.uuidString
    }
    let publicationByID = Dictionary(
      publications.map { ($0.metadata.attachmentID, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    var plan = AttachmentOperationPlan()
    for publication in publications where publication.isLocallyPresent
      && !publication.payloadAccepted
      && !isTerminalAttachmentFailure(publication.lastFailure)
    {
      do {
        guard publication.metadata.payloadIdentity.zoneName == payloadZone.name,
          publication.metadata.payloadIdentity.ownerName == payloadZone.ownerName
        else { throw CloudAttachmentStorageError.invalidMetadata }
        plan.operations.append(.save(try CloudAttachmentRecordCodec.payloadDraft(publication)))
      } catch {
        plan.invalidPublicationIDs.insert(publication.metadata.attachmentID)
      }
    }
    for publication in publications where publication.isLocallyPresent
      && publication.payloadAccepted
      && !publication.metadataAccepted
      && !isTerminalAttachmentFailure(publication.lastFailure)
    {
      do {
        guard publication.metadataIdentity.zoneName == dataZone.name,
          publication.metadataIdentity.ownerName == dataZone.ownerName,
          publication.metadata.payloadIdentity.zoneName == payloadZone.name,
          publication.metadata.payloadIdentity.ownerName == payloadZone.ownerName
        else { throw CloudAttachmentStorageError.invalidMetadata }
        plan.operations.append(.save(try CloudAttachmentRecordCodec.metadataDraft(publication)))
      } catch {
        plan.invalidPublicationIDs.insert(publication.metadata.attachmentID)
      }
    }
    for publication in publications where !publication.isLocallyPresent
      && !isTerminalAttachmentFailure(publication.lastFailure)
    {
      do {
        let base = try publication.metadataShadowData.map(CloudRecordShadow.init(data:))
        plan.operations.append(.delete(
          CloudAttachmentRecordCodec.recordID(publication.metadataIdentity),
          base: base
        ))
      } catch {
        plan.invalidPublicationIDs.insert(publication.metadata.attachmentID)
      }
    }
    let namedPayloads = Set(publications.map(\.metadata.payloadIdentity))
      .union(publications.compactMap(\.priorPayloadIdentity))
    for cleanup in snapshot.cleanups where !isTerminalAttachmentFailure(cleanup.lastFailure) {
      guard !namedPayloads.contains(cleanup.identity) else { continue }
      if let blockedByAttachmentID = cleanup.blockedByAttachmentID,
        let replacement = publicationByID[blockedByAttachmentID],
        !replacement.metadataAccepted
      {
        continue
      }
      do {
        guard cleanup.identity.zoneName == payloadZone.name,
          cleanup.identity.ownerName == payloadZone.ownerName
        else { throw CloudAttachmentStorageError.invalidMetadata }
        let base = try cleanup.shadowData.map(CloudRecordShadow.init(data:))
        plan.operations.append(
          .delete(CloudAttachmentRecordCodec.recordID(cleanup.identity), base: base)
        )
      } catch {
        plan.invalidCleanupIdentities.insert(cleanup.identity)
      }
    }
    return plan
  }

  static func plannedAttachmentOperationIDs(
    _ snapshot: CloudAttachmentStorageSnapshot,
    dataZone: CloudZoneID,
    payloadZone: CloudZoneID
  ) -> Set<CloudRecordID> {
    Set(attachmentOperations(snapshot, dataZone: dataZone, payloadZone: payloadZone)
      .operations.map(\.id))
  }

  private static func isTerminalAttachmentFailure(
    _ failure: CloudAttachmentFailure?
  ) -> Bool {
    failure.map { !$0.retriesAutomatically } ?? false
  }
  static func uniqueOperations(
    _ operations: [CloudOutboundOperation]
  ) throws -> [CloudRecordID: CloudOutboundOperation] {
    var result: [CloudRecordID: CloudOutboundOperation] = [:]
    for operation in operations {
      guard result.updateValue(operation, forKey: operation.id) == nil else {
        throw CloudTransportError.invalidRecord
      }
    }
    return result
  }

  static func outboundBinding(
    _ operation: CloudOutboundOperation
  ) throws -> CloudFullOutboundBinding {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return CloudFullOutboundBinding(
      identity: storageIdentity(operation.id),
      action: {
        switch operation {
        case .save: .save
        case .delete: .delete
        }
      }(),
      operationData: try encoder.encode(operation)
    )
  }

  static func malformedSentRecovery(
    sent: CloudSentBatch,
    outbound: CloudOutboundBatch,
    namespaceKey: CloudSyncNamespaceKey
  ) throws -> CloudFullRecoveryInput {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let operations = outbound.operations.sorted {
      identityOrder(storageIdentity($0.id)) < identityOrder(storageIdentity($1.id))
    }
    let results = sent.items.sorted {
      identityOrder(storageIdentity($0.id)) < identityOrder(storageIdentity($1.id))
    }
    return CloudFullRecoveryInput(
      namespaceKey: namespaceKey.rawValue,
      batchID: sent.id,
      kind: .malformedSentBatch,
      outboundData: try encoder.encode(operations),
      resultData: try encoder.encode(results)
    )
  }

  static func identityOrder(_ identity: CloudTextStorageIdentity) -> String {
    "\(identity.ownerName)|\(identity.zoneName)|\(identity.recordName)"
  }
  private static func referenceOrder(
    _ lhs: CloudEntityReference,
    _ rhs: CloudEntityReference
  ) -> Bool {
    (lhs.kind.rawValue, lhs.domainID.uuidString) < (rhs.kind.rawValue, rhs.domainID.uuidString)
  }

  private static func operationOrder(_ value: CloudOutboundOperation) -> String {
    let kind = switch value {
    case .save(let draft): draft.recordType
    case .delete(let id, _): id.name.hasPrefix("l-") ? "List" : "Snip"
    }
    return "\(kind)|\(value.id.name)"
  }
}
