import CryptoKit
import Foundation
import SnipSnapCore
import SwiftData


extension SwiftDataSnipLibrary {
  package struct LegacyStagedPayloadReplayProof: Sendable {
    fileprivate let payloadIdentity: CloudTextStorageIdentity

    package init(payloadIdentity: CloudTextStorageIdentity) {
      self.payloadIdentity = payloadIdentity
    }
  }

  package func commitCloudFullBatch(
    _ batch: CloudFullBatchCommit,
    resolveAttachmentMetadata: CloudAttachmentMetadataRebase.Resolve? = nil,
    legacyPayloadReplay: LegacyStagedPayloadReplayProof? = nil,
    afterSave: @Sendable () -> Void = {}
  ) throws -> CloudFullBatchCommitResult {
    guard batch.storageVersion == 1 else { throw CloudFullStorageError.invalidBatchReplay }
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let data = try Self.fullBatchData(batch)
    let digest = Self.batchReceiptDigest(batch, encoded: data)
    let operation = CloudFullReceiptOperation.committedBatch(batch.batchID)
    if try SwiftDataCloudFullOperationReceipts.isReplay(
      operation,
      namespaceKey: batch.namespaceKey,
      digest: digest,
      context: context
    ) {
      return .replayed
    }
    let stagedID = "\(batch.namespaceKey)|\(batch.batchID.uuidString.lowercased())"
    guard let staged = try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredCloudStagedBatch> { $0.id == stagedID }
    )).first
    else { throw CloudFullStorageError.invalidBatchReplay }
    let decodedStaged: CloudFullBatchCommit? = {
      guard let envelope = CloudWirePayloadEnvelope.decode(staged.payload),
        envelope.format == .fullRecordV1
      else { return nil }
      return try? JSONDecoder().decode(CloudFullBatchCommit.self, from: envelope.payload)
    }()
    guard staged.payload == data || decodedStaged == batch else {
      throw CloudFullStorageError.invalidBatchReplay
    }
    let namespaceKey = batch.namespaceKey
    let engine = try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredCloudEngineState> { $0.namespaceKey == namespaceKey }
    )).first
    guard engine?.envelopeData == batch.expectedEngineState else {
      throw CloudFullStorageError.engineStateMismatch
    }
    let enrollmentRow = try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredCloudFullEnrollment> { $0.namespaceKey == namespaceKey }
    )).first
    let currentEnrollment = try Self.fullEnrollmentState(from: enrollmentRow?.referencesData)
    if let expected = batch.expectedNamespaceRevision {
      guard currentEnrollment.namespaceState.revision == expected,
        batch.nextNamespaceState?.revision == expected + 1
      else { throw CloudFullStorageError.namespaceStateMismatch }
    }

    try lock.check()
    let nextNamespaceState = try Self.effectiveNextNamespaceState(
      for: batch, current: currentEnrollment.namespaceState, legacyPayloadReplay: legacyPayloadReplay,
      context: context
    )
    let existing = try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredCloudEntityRecord> { $0.namespaceKey == namespaceKey }
    ))
    var byDomain = try Dictionary(uniqueStoredRows: existing.map { ($0.id, $0) })
    var identityByDomain = try Dictionary(uniqueStoredRows: existing.map { ($0.id, $0.identityID) })
    var domainByIdentity = try Dictionary(uniqueStoredRows: existing.map { ($0.identityID, $0.id) })
    var batchDomains: Set<String> = []
    var batchIdentities: Set<String> = []
    var outboundIdentities: Set<String> = []
    let acceptedAttachmentIDs = Set(batch.attachmentTransitions.compactMap {
      transition -> UUID? in
      guard case .payloadAccepted(let attachmentID, _, _, _) = transition else { return nil }
      return attachmentID
    })
    let uploadRoot = try cloudAttachmentUploadRoot(namespaceKey: batch.namespaceKey)
    let acceptedUploadFiles = try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredCloudAttachmentPublication> { $0.namespaceKey == namespaceKey }
    ))
      .filter {
        acceptedAttachmentIDs.contains($0.attachmentID)
      }
      .compactMap { row in
        try row.uploadRelativePath.map {
          try Self.validatedChild(relativePath: $0, root: uploadRoot)
        }
      }
    let invalidatedCacheFiles = try invalidatedCloudAttachmentCacheFiles(
      namespaceKey: batch.namespaceKey,
      transitions: batch.attachmentTransitions,
      context: context
    )
    for binding in batch.outboundBindings {
      try lock.check()
      let identityKey = StoredCloudEntityRecord.identityKey(
        namespaceKey: batch.namespaceKey,
        identity: binding.identity
      )
      guard !binding.operationData.isEmpty,
        outboundIdentities.insert(identityKey).inserted
      else { throw CloudFullStorageError.invalidBatchReplay }
    }
    for item in batch.items {
      try lock.check()
      let domainKey = StoredCloudEntityRecord.domainKey(
        namespaceKey: batch.namespaceKey,
        reference: item.accepted.reference
      )
      let identityKey = StoredCloudEntityRecord.identityKey(
        namespaceKey: batch.namespaceKey,
        identity: item.accepted.identity
      )
      if item.acceptedAction != .quarantine {
        guard batchDomains.insert(domainKey).inserted else {
          throw CloudFullStorageError.invalidBatchReplay
        }
      }
      guard batchIdentities.insert(identityKey).inserted else {
        throw CloudFullStorageError.invalidBatchReplay
      }
    }
    let settledDeleteKeys = Set(batch.settledDeleteIdentities.map {
      StoredCloudPendingDelete.identityKey(namespaceKey: batch.namespaceKey, identity: $0)
    })
    guard settledDeleteKeys.count == batch.settledDeleteIdentities.count else {
      throw CloudFullStorageError.invalidBatchReplay
    }
    let removedIdentityKeys = Set(batch.items.compactMap { item in
      item.acceptedAction == .remove
        ? StoredCloudPendingDelete.identityKey(
          namespaceKey: batch.namespaceKey,
          identity: item.accepted.identity
        ) : nil
    })
    // A restored record also settles the unacknowledged local deletion it supersedes.
    let restoredIdentityKeys = Set(batch.items.compactMap { item -> String? in
      guard item.acceptedAction == .upsert, item.localPrecondition == .requireMissing else { return nil }
      switch item.localMutation {
      case .upsertSnip, .upsertList:
        return StoredCloudPendingDelete.identityKey(namespaceKey: batch.namespaceKey, identity: item.accepted.identity)
      default:
        return nil
      }
    })
    guard settledDeleteKeys.isSubset(of: removedIdentityKeys.union(restoredIdentityKeys)) else {
      throw CloudFullStorageError.invalidBatchReplay
    }
    let withdrawnDeleteKeys = Set((batch.withdrawnDeleteIdentities ?? []).map {
      StoredCloudPendingDelete.identityKey(namespaceKey: batch.namespaceKey, identity: $0)
    })
    let rows = CloudFullBatchRows(context: context, namespaceKey: namespaceKey)
    // An earlier version planned a batch without withdrawn deletions. If Undo restored a snip whose
    // deletion is queued, that plan can remove the snip or overwrite another device's edit, so it
    // is made again.
    if batch.withdrawnDeleteIdentities == nil, batch.rawBatchData != nil,
      try Self.cloudPendingDeletes(namespaceKey: batch.namespaceKey, context: context).contains(where: {
        try $0.kind == CloudEntityKind.snip.rawValue && rows.snips.first($0.domainID) != nil
      })
    {
      throw CloudFullStorageError.staleLocalEntity
    }
    try rows.load(for: batch)
    var acceptedItems: [CloudFullBatchItem] = []
    var quarantineItems: [CloudQuarantineInput] = []
    for item in batch.items {
      try lock.check()
      try Self.validateLocalMutation(
        item.localMutation,
        precondition: item.localPrecondition,
        for: item.accepted,
        rows: rows
      )
      if let conflict = item.conflict {
        guard conflict.reference == item.accepted.reference,
          (conflict.format == .snipMergeV1 && conflict.reference.kind == .snip)
            || (conflict.format == .listMergeV1 && conflict.reference.kind == .list)
            || conflict.format == .legacyBindingV1
        else { throw CloudFullStorageError.invalidConflictReplay }
      }
      if item.acceptedAction == .quarantine {
        guard item.localMutation == .none,
          item.localPrecondition == .none,
          let quarantine = item.quarantine,
          quarantine.reference == item.accepted.reference,
          quarantine.identity == item.accepted.identity
        else { throw CloudFullStorageError.invalidBatchReplay }
        quarantineItems.append(quarantine)
        continue
      }
      let domainKey = StoredCloudEntityRecord.domainKey(
        namespaceKey: batch.namespaceKey,
        reference: item.accepted.reference
      )
      let identityKey = StoredCloudEntityRecord.identityKey(
        namespaceKey: batch.namespaceKey,
        identity: item.accepted.identity
      )
      let domainCollision = identityByDomain[domainKey].map { $0 != identityKey } ?? false
      let identityCollision = domainByIdentity[identityKey].map { $0 != domainKey } ?? false
      if domainCollision || identityCollision {
        guard item.acceptedAction == .upsert else {
          throw CloudFullStorageError.staleAcceptedEntity
        }
        guard let quarantine = item.quarantine,
          quarantine.reference == item.accepted.reference,
          quarantine.identity == item.accepted.identity,
          item.localMutation == .none,
          item.localPrecondition == .none
        else { throw CloudFullStorageError.invalidBatchReplay }
        quarantineItems.append(quarantine)
        continue
      }
      if let current = byDomain[domainKey] {
        if item.acceptedAction == .remove {
          guard current.identityID == identityKey,
            item.expectedLocalRevision == current.localRevision,
            item.expectedSystemFields == current.systemFields
          else { throw CloudFullStorageError.staleAcceptedEntity }
          acceptedItems.append(item)
          continue
        }
        // Settling a review changes a waiting change but not the accepted record.
        let changesWaitingSnip = current.isDeferred && item.localMutation != .none
        let exactReplay = !changesWaitingSnip
          && current.matches(item.accepted, isDeferred: current.isDeferred)
        if !exactReplay {
          guard item.expectedLocalRevision == current.localRevision,
            item.expectedSystemFields == current.systemFields
          else { throw CloudFullStorageError.staleAcceptedEntity }
        }
      } else {
        // A removal without expectations settles a record whose unreadable base was set aside.
        guard item.expectedLocalRevision == nil,
          item.expectedSystemFields == nil
        else { throw CloudFullStorageError.staleAcceptedEntity }
      }
      acceptedItems.append(item)
      identityByDomain[domainKey] = identityKey
      domainByIdentity[identityKey] = domainKey
    }

    var knownLists: Set<UUID> = [SnipList.inbox.id]
    knownLists.formUnion(existing.compactMap {
      $0.kind == CloudEntityKind.list.rawValue && !$0.isDeferred ? $0.domainID : nil
    })
    knownLists.subtract(acceptedItems.compactMap {
      $0.acceptedAction == .remove && $0.accepted.reference.kind == .list
        ? $0.accepted.reference.domainID : nil
    })
    knownLists.formUnion(acceptedItems.compactMap {
      $0.acceptedAction == .upsert && $0.accepted.reference.kind == .list
        ? $0.accepted.reference.domainID : nil
    })
    knownLists.subtract(batch.graphRepairs.map(\.missingListID))
    let submittedSaveIdentities = Set(batch.outboundBindings
      .filter { $0.action == .save }.map(\.identity))
    var movedSnips: [UUID: CloudLocalSnipMutation] = [:]
    for item in acceptedItems where item.acceptedAction == .remove {
      guard case .removeListAndMoveSnips(_, let snips) = item.localMutation else { continue }
      for snip in snips {
        guard movedSnips.updateValue(snip, forKey: snip.snipID) == nil else {
          throw CloudFullStorageError.invalidBatchReplay
        }
      }
    }
    do {
      var newSnipIDs: Set<UUID> = []
      var returningSnipIDs: Set<UUID> = []
      var deletedHereSnipIDs: Set<UUID> = []
      let archivedReferences = Set(try Self.quarantines(namespaceKey: batch.namespaceKey, context: context)
        .filter { $0.corruptShadowMarker != nil }.map(\.reference))
      var snipDeletions: [CloudFullLocalMutation] = []
      for changes in Dictionary(grouping: batch.recoveryChanges, by: \.expected.batchID).values {
        try lock.check()
        try Self.applyFullRecoveryChanges(changes, rows: rows)
      }
      for recovery in batch.recoveryInputs {
        try lock.check()
        guard recovery.namespaceKey == batch.namespaceKey,
          recovery.batchID == batch.batchID,
          recovery.storageVersion == 1
        else { throw CloudFullStorageError.invalidBatchReplay }
        try Self.insertFullRecoveryIfNeeded(Self.storedFullRecovery(recovery), rows: rows)
      }
      for review in batch.recoveryReviews {
        try lock.check()
        try Self.insertRecoveryReviewIfNeeded(
          review.recovery,
          conflictKey: review.conflictKey,
          rows: rows
        )
      }
      for record in try Self.cloudPendingDeletes(
        namespaceKey: batch.namespaceKey,
        context: context
      ) where settledDeleteKeys.contains(record.identityID)
        || withdrawnDeleteKeys.contains(record.identityID)
      {
        context.delete(record)
      }
      for quarantine in quarantineItems {
        try lock.check()
        try Self.insertQuarantineIfNeeded(quarantine, rows: rows)
      }
      for item in acceptedItems {
        try lock.check()
        let value = item.accepted
        let localMutation = Self.mutationAfterListMoves(item.localMutation, movedSnips: movedSnips)
        let domainKey = StoredCloudEntityRecord.domainKey(
          namespaceKey: batch.namespaceKey,
          reference: value.reference
        )
        if item.acceptedAction == .remove {
          if let current = byDomain.removeValue(forKey: domainKey) { context.delete(current) }
          if let conflict = item.conflict {
            try Self.insertConflictIfNeeded(conflict, rows: rows)
          } else {
            try Self.retireDeleteConflicts(for: value.reference, rows: rows)
          }
          switch item.localMutation {
          case .removeSnip, .recoverDeletedSnip:
            snipDeletions.append(item.localMutation)
          default:
            try Self.applyLocalMutation(item.localMutation, rows: rows)
          }
          continue
        }
        if value.reference.kind == .snip, value.dependencyListID == nil {
          throw CloudFullStorageError.missingListDependency
        }
        let current = byDomain[domainKey]
        let currentDeferredMutation = try current?.deferredMutationData.map {
          try JSONDecoder().decode(CloudDeferredLocalMutation.self, from: $0)
        }
        if case .upsertSnip = item.localMutation, item.localPrecondition == .requireMissing {
          returningSnipIDs.insert(value.reference.domainID)
          // Recovery sets aside an accepted record it can't read, so its archive shows the snip was here.
          let wasHere = if let current {
            !current.isDeferred || currentDeferredMutation?.wasMaterializedBeforeDeferral == true
          } else {
            archivedReferences.contains(value.reference)
          }
          if wasHere { deletedHereSnipIDs.insert(value.reference.domainID) }
        }
        let unresolvedAbsence = currentDeferredMutation?.hasUnresolvedLegacyAbsence == true
          && item.localMutation == .none && !submittedSaveIdentities.contains(value.identity)
        let deferred = value.reference.kind == .snip
          && (value.dependencyListID.map { !knownLists.contains($0) } == true || unresolvedAbsence)
        let plannedDeferredMutation = deferred
          ? CloudDeferredLocalMutation(
            precondition: item.localPrecondition,
            mutation: localMutation,
            wasMaterializedBeforeDeferral: submittedSaveIdentities.contains(value.identity) ? true : nil
          )
          : nil
        if let current {
          // A remote edit that restores a locally deleted snip is new content for this
          // device, even when it waits for its list: its absence is not a deletion.
          let restoresMissingSnip = if case .upsertSnip = item.localMutation {
            item.localPrecondition == .requireMissing
          } else { false }
          let deferredMutation = plannedDeferredMutation.map {
            let materialized = !restoresMissingSnip
              && ($0.wasMaterializedBeforeDeferral
                || currentDeferredMutation?.wasMaterializedBeforeDeferral == true
                || (!current.isDeferred && deferred
                  && currentDeferredMutation?.hasUnresolvedLegacyAbsence != true))
            return CloudDeferredLocalMutation(
              precondition: $0.precondition,
              mutation: $0.mutation,
              wasMaterializedBeforeDeferral: materialized,
              hasUnresolvedLegacyAbsence: !materialized
                && currentDeferredMutation?.hasUnresolvedLegacyAbsence == true,
              graphRepair: currentDeferredMutation?.graphRepair.flatMap {
                $0.missingListID == value.dependencyListID ? $0 : nil
              }
            )
          }
          let deferredData = try deferredMutation.map { try JSONEncoder().encode($0) }
          if !current.matches(value, isDeferred: deferred)
            || currentDeferredMutation != deferredMutation
          {
            current.replace(
              with: value,
              isDeferred: deferred,
              deferredMutationData: deferredData
            )
          }
        } else {
          let deferredData = try plannedDeferredMutation.map { try JSONEncoder().encode($0) }
          let record = StoredCloudEntityRecord(
            namespaceKey: batch.namespaceKey,
            value: value,
            isDeferred: deferred,
            deferredMutationData: deferredData
          )
          context.insert(record)
          byDomain[domainKey] = record
        }
        if let conflict = item.conflict {
          try Self.insertConflictIfNeeded(conflict, rows: rows)
        }
        if !deferred {
          try Self.applyLocalMutation(localMutation, rows: rows)
          if case .upsertSnip(let snip) = item.localMutation, item.localPrecondition == .requireMissing {
            newSnipIDs.insert(snip.snipID)
          }
          switch item.localMutation {
          case .upsertSnip, .upsertList:
            try Self.retireDeleteConflicts(for: value.reference, rows: rows)
          default:
            break
          }
        }
      }
      try Self.retireOrphanedDeleteConflicts(
        acceptedDomainKeys: Set(byDomain.keys), rows: rows
      )
      if !movedSnips.isEmpty {
        for record in byDomain.values where record.isDeferred {
          guard let data = record.deferredMutationData else { continue }
          let deferred = try JSONDecoder().decode(CloudDeferredLocalMutation.self, from: data)
          guard deferred.storageVersion == 1 else { continue }
          let precondition = Self.preconditionAfterListMoves(deferred.precondition, movedSnips: movedSnips)
          let mutation = Self.mutationAfterListMoves(deferred.mutation, movedSnips: movedSnips)
          guard precondition != deferred.precondition || mutation != deferred.mutation else { continue }
          record.deferredMutationData = try JSONEncoder().encode(CloudDeferredLocalMutation(
            precondition: precondition,
            mutation: mutation,
            wasMaterializedBeforeDeferral: deferred.wasMaterializedBeforeDeferral,
            hasUnresolvedLegacyAbsence: deferred.hasUnresolvedLegacyAbsence,
            graphRepair: deferred.graphRepair
          ))
          record.localRevision += 1
        }
      }
      let replacementListIDs = Set(try context.fetch(FetchDescriptor<StoredListRecord>()).map(\.id))
        .union([SnipList.inbox.id])
      var repairedSnipIDs: Set<UUID> = []
      for repair in batch.graphRepairs {
        try lock.check()
        let snipID = repair.snipID
        let missingListID = repair.missingListID
        let replacementListID = repair.replacementListID
        guard missingListID != SnipList.inbox.id,
          replacementListID != missingListID,
          replacementListIDs.contains(replacementListID),
          repairedSnipIDs.insert(snipID).inserted,
          !knownLists.contains(missingListID)
        else { throw CloudFullStorageError.invalidBatchReplay }
        let reference = CloudEntityReference(kind: .snip, domainID: snipID)
        let domainKey = StoredCloudEntityRecord.domainKey(
          namespaceKey: batch.namespaceKey,
          reference: reference
        )
        guard let record = byDomain[domainKey],
          record.isDeferred,
          record.dependencyListID == missingListID,
          let mutationData = record.deferredMutationData
        else { throw CloudFullStorageError.invalidBatchReplay }
        let deferred = try JSONDecoder().decode(
          CloudDeferredLocalMutation.self,
          from: mutationData
        )
        guard deferred.storageVersion == 1,
          case .upsertSnip(let orphan) = deferred.mutation,
          orphan.snipID == snipID,
          orphan.listID == missingListID || orphan.listID == replacementListID
        else { throw CloudFullStorageError.invalidLocalMutation }
        let repaired = orphan.replacingListID(replacementListID)
        let repairPrecondition = Self.preconditionAfterListMoves(
          deferred.precondition, movedSnips: movedSnips
        )
        let accepted = CloudAcceptedEntityInput(
          reference: reference,
          identity: record.identity,
          schemaVersion: record.schemaVersion,
          acceptedData: record.acceptedData,
          presenceData: record.presenceData,
          shadowData: record.shadowData,
          systemFields: record.systemFields,
          dependencyListID: record.dependencyListID
        )
        try Self.validateLocalMutation(
          .upsertSnip(repaired),
          precondition: repairPrecondition,
          for: accepted,
          rows: rows
        )
        try Self.applyLocalMutation(.upsertSnip(repaired), rows: rows)
        if repairPrecondition == .requireMissing {
          newSnipIDs.insert(snipID)
          returningSnipIDs.insert(snipID)
        }
        record.isDeferred = false
        record.deferredMutationData = try JSONEncoder().encode(CloudDeferredLocalMutation(
          precondition: .exactSnip(repaired),
          mutation: .upsertSnip(repaired),
          wasMaterializedBeforeDeferral: true,
          graphRepair: repair
        ))
      }
      // Dependency availability is not permission to replay cached intent.
      // Only explicit planner items or checked graph repairs release a snip.
      try lock.check()
      let returningAttachmentIDs = try Self.attachmentsReturning(
        withSnips: returningSnipIDs, deletedHere: deletedHereSnipIDs, rows: rows)
      let movedAttachmentIDs = try attachmentsMovedFromDeletedSnips(
        batch.attachmentTransitions, namespaceKey: batch.namespaceKey, context: context)
      // Taking iCloud's metadata releases a queued upload, which can hold the only copy.
      try restoreAttachments(movedAttachmentIDs, namespaceKey: batch.namespaceKey, context: context)
      let refreshedAttachmentIDs = try applyCloudAttachmentTransitions(
        namespaceKey: batch.namespaceKey,
        transitions: batch.attachmentTransitions,
        resolveMetadata: resolveAttachmentMetadata,
        context: context
      )
      try rows.reloadAttachments(ofSnips: snipDeletions.compactMap { mutation -> UUID? in
        guard case .removeSnip(let id) = mutation else { return nil }
        return id
      })
      for mutation in snipDeletions {
        try lock.check()
        try Self.applyLocalMutation(mutation, rows: rows)
      }
      try lock.check()
      try restoreAttachments(
        returningAttachmentIDs.union(movedAttachmentIDs), namespaceKey: batch.namespaceKey, context: context)
      try materializeFetchedAttachments(
        namespaceKey: batch.namespaceKey,
        refreshedAttachmentIDs: refreshedAttachmentIDs,
        newSnipIDs: newSnipIDs,
        context: context
      )
      try lock.check()
      try Self.resolveStoredListNames(context: context)
      try lock.check()
      let final = try Self.load(context: context, seenRequestIDs: seenRequestIDs)
      do {
        try Self.validate(final.state)
      } catch {
        throw CloudFullStorageError.invalidLocalMutation
      }
      let enrollment = batch.nextEnrollment ?? currentEnrollment.references
      if batch.nextEnrollment != nil || batch.nextNamespaceState != nil {
        let listReferences = Set(enrollment.filter { $0.kind == .list }.map(\.domainID))
        let snipReferences = enrollment.filter { $0.kind == .snip }
        let localByID = Dictionary(uniqueKeysWithValues: final.state.snips.map { ($0.id, $0) })
        let acceptedByID = try Dictionary(uniqueStoredRows:
          try context.fetch(FetchDescriptor(
            predicate: #Predicate<StoredCloudEntityRecord> { $0.namespaceKey == namespaceKey }
          ))
            .filter { $0.kind == CloudEntityKind.snip.rawValue }
            .map { ($0.domainID, $0) }
        )
        guard snipReferences.allSatisfy({ reference in
          let dependency = localByID[reference.domainID]?.listID
            ?? acceptedByID[reference.domainID]?.dependencyListID
          return dependency.map(listReferences.contains) ?? false
        }) else { throw CloudFullStorageError.invalidEnrollment }
        let state = nextNamespaceState ?? currentEnrollment.namespaceState
        let data = try JSONEncoder().encode(
          CloudFullEnrollmentState(namespaceState: state, references: enrollment)
        )
        if let enrollmentRow {
          enrollmentRow.referencesData = data
        } else {
          context.insert(
            StoredCloudFullEnrollment(namespaceKey: batch.namespaceKey, referencesData: data)
          )
        }
      }
      context.delete(staged)
      if let next = batch.nextEngineState {
        if let engine { engine.envelopeData = next }
        else {
          context.insert(
            StoredCloudEngineState(namespaceKey: batch.namespaceKey, envelopeData: next)
          )
        }
      } else if let engine {
        context.delete(engine)
      }
      SwiftDataCloudFullOperationReceipts.record(
        operation,
        namespaceKey: batch.namespaceKey,
        digest: digest,
        context: context
      )
      try SwiftDataCloudFullOperationReceipts.pruneCommittedBatches(
        namespaceKey: namespaceKey,
        keeping: 256,
        context: context
      )
      try afterMutationBeforeSave()
      try lock.check()
      try save(context)
      afterSave()
      lastKnownState = final.state
      seenRequestIDs = final.state.seenRequestIDs
    } catch {
      context.rollback()
      throw error
    }
    for file in acceptedUploadFiles + invalidatedCacheFiles {
      if (try? lock.check()) == nil { break }
      CloudAttachmentCacheFiles.remove(file, includingParentDirectory: true)
    }
    return .applied
  }

  private static func effectiveNextNamespaceState(
    for batch: CloudFullBatchCommit,
    current: CloudFullNamespaceState,
    legacyPayloadReplay: LegacyStagedPayloadReplayProof?,
    context: ModelContext
  ) throws -> CloudFullNamespaceState? {
    guard let identity = legacyPayloadReplay?.payloadIdentity, current.phase == .active,
      batch.expectedNamespaceRevision != nil,
      batch.nextNamespaceState == current.committingSend(.ownedZoneMissing)
    else { return batch.nextNamespaceState }

    let publications = try cloudAttachmentPublications(namespaceKey: batch.namespaceKey, context: context)
    guard !publications.contains(where: {
      $0.payloadIdentity == identity || $0.lifecycle.replacedPayload?.identity == identity
    }) else { return batch.nextNamespaceState }
    let cleanups = try cloudAttachmentCleanups(namespaceKey: batch.namespaceKey, context: context)
    guard !cleanups.contains(where: { $0.identity == identity }) else { return batch.nextNamespaceState }
    return current.committingSend(.delivered(needsRetry: false, savedDataZone: false))
  }

  /// Settling a review can point a waiting change at a list that this batch deletes.
  private static func mutationAfterListMoves(
    _ mutation: CloudFullLocalMutation,
    movedSnips: [UUID: CloudLocalSnipMutation]
  ) -> CloudFullLocalMutation {
    guard case .upsertSnip(let snip) = mutation, movedSnips[snip.snipID]?.listID == snip.listID
    else { return mutation }
    return .upsertSnip(snip.replacingListID(SnipList.inbox.id))
  }

  private static func preconditionAfterListMoves(
    _ precondition: CloudLocalPrecondition,
    movedSnips: [UUID: CloudLocalSnipMutation]
  ) -> CloudLocalPrecondition {
    guard case .exactSnip(let original) = precondition,
      movedSnips[original.snipID] == original
    else { return precondition }
    // The list mutation was checked against this exact row before any writes.
    // Both graph repair and deferred replay must validate its precise Inbox result.
    return .exactSnip(original.replacingListID(SnipList.inbox.id))
  }

}
