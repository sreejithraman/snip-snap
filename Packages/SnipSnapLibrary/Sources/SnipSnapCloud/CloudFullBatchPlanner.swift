import Foundation
import SnipSnapCore
import SnipSnapPersistence

struct CloudFullBatchPlanner {
  let namespaceKey: CloudSyncNamespaceKey
  let dataZone: CloudZoneID
  let payloadZone: CloudZoneID?
  private let expectedEngine: Data?
  private let local: SnipLibrarySnapshot
  private let stored: CloudFullStorageSnapshot
  let attachmentStorage: CloudAttachmentStorageSnapshot
  let recoveryEvents: [CloudFullRecoveryInput]

  init(
    namespaceKey: CloudSyncNamespaceKey,
    dataZone: CloudZoneID,
    payloadZone: CloudZoneID?,
    expectedEngine: Data?,
    local: SnipLibrarySnapshot,
    stored: CloudFullStorageSnapshot,
    attachmentStorage: CloudAttachmentStorageSnapshot,
    recoveryEvents: [CloudFullRecoveryInput]
  ) {
    self.namespaceKey = namespaceKey
    self.dataZone = dataZone
    self.payloadZone = payloadZone
    self.expectedEngine = expectedEngine
    self.local = local
    self.stored = stored
    self.attachmentStorage = attachmentStorage
    self.recoveryEvents = recoveryEvents
  }

  struct NormalizedBatch {
    let results: [NormalizedItem]
    let nextEngine: CloudEngineStateEnvelope?
    let attachmentOperationIDs: Set<CloudRecordID>
    let outboundBindings: [CloudFullOutboundBinding]
    let recoveryInputs: [CloudFullRecoveryInput]
    let outboundOperations: [CloudRecordID: CloudOutboundOperation]
    let sentItemResults: [CloudRecordID: CloudSendItemResult]
  }

  enum NormalizedItem {
    case record(CloudRecordSnapshot)
    case saved(CloudRecordSnapshot)
    case conflict(CloudRecordSnapshot)
    case deleted(CloudRecordID)
    case failed(CloudRecordID?, CloudOperationFailure)

    init(_ fetched: CloudFetchItemResult) {
      switch fetched {
      case .record(let snapshot): self = .record(snapshot)
      case .deleted(let id): self = .deleted(id)
      case .failed(let id, let failure): self = .failed(id, failure)
      }
    }

    // Attachments retain their own send-result reducer and submitted operations.
    var fetchResult: CloudFetchItemResult {
      switch self {
      case .record(let snapshot), .saved(let snapshot), .conflict(let snapshot): .record(snapshot)
      case .deleted(let id): .deleted(id)
      case .failed(let id, let failure): .failed(id, failure)
      }
    }

    var id: CloudRecordID? { fetchResult.id }
  }

  func plan(
    _ batch: CloudSyncBatch,
    inventorySource: CloudSyncBatch,
    recovery: CloudCorruptShadowRecovery,
    outbound: CloudOutboundBatch?,
    rawBatchData: Data
  ) throws -> CloudFullBatchCommit {
    let allAccepted = stored.readyEntities + stored.deferredEntities
    let byReference = try Dictionary(uniqueStoredRows: allAccepted.map { ($0.reference, $0) })
    let byIdentity = try Dictionary(uniqueStoredRows: allAccepted.map { ($0.identity, $0) })
    let localReferences = Set(local.snips.map { CloudEntityReference(kind: .snip, domainID: $0.id) })
      .union(local.lists.map { CloudEntityReference(kind: .list, domainID: $0.id) })
    let blockedReplayIDs = recovery.unpreparedRecordIDs
    let unknownBases = recovery.unknownBases(accepted: byReference,
      missingWithQueuedDelete: Set(stored.pendingDeletes.map(\.reference)).subtracting(localReferences))
    let unknownByIdentity = Dictionary(uniqueKeysWithValues: unknownBases.values.map { ($0.identity, $0) })
    var items: [CloudFullBatchItem] = []
    let normalized = try normalize(batch, outbound: outbound, rawBatchData: rawBatchData)
    let publications = try Dictionary(uniqueStoredRows: attachmentStorage.publications.map {
      ($0.metadata.attachmentID, $0)
    })
    let snipWasRemovedHere = { (snipID: UUID) -> Bool in
      guard let accepted = byReference[CloudEntityReference(kind: .snip, domainID: snipID)],
        !local.snips.contains(where: { $0.id == snipID })
      else { return false }
      // A snip that waits for its list hasn't been here yet.
      return !accepted.isDeferred || accepted.wasMaterializedBeforeDeferral
    }
    let deletedIDs = Set(normalized.results.compactMap { item -> CloudRecordID? in
      if case .deleted(let id) = item.fetchResult { return id }
      return nil
    })
    let attachmentPlanner = CloudFullAttachmentBatchPlanner(
      dataZone: dataZone,
      payloadZone: payloadZone,
      attachmentOperationIDs: normalized.attachmentOperationIDs,
      outboundOperations: normalized.outboundOperations,
      sentItemResults: normalized.sentItemResults,
      storage: attachmentStorage,
      snipHasUnsentEdit: { snipID in
        guard let snip = local.snips.first(where: { $0.id == snipID }),
          let accepted = byReference[CloudEntityReference(kind: .snip, domainID: snipID)],
          let record = try? CloudFullSyncPersistence.snipRecord(accepted),
          let acceptedFields = try? CloudFullSyncPersistence.snipFields(record)
        else { return true }
        let hasUnsentFile = snip.attachments.contains { attachment in
          guard let file = publications[attachment.id] else { return true }
          return !file.payloadAccepted || file.metadataShadowData == nil || file.priorPayloadIdentity != nil
        }
        return hasUnsentFile || !CloudFullSyncPersistence.sameSnipFields(
          acceptedFields, CloudFullSyncPersistence.snipFields(snip, accepted: record))
      },
      snipWasRemovedHere: snipWasRemovedHere,
      snipIsGone: { snipID in
        byReference[CloudEntityReference(kind: .snip, domainID: snipID)] == nil
          || deletedIDs.contains(.snip(snipID, in: dataZone))
      },
      snipsUsingFile: { fileID in
        local.snips.filter { $0.attachments.contains { $0.id == fileID } }.map(\.id)
      }
    )
    var recoveryInputs = normalized.recoveryInputs
    var movedByDeletedList: [UUID: [UUID]] = [:]
    var recoveryReviews: [CloudRecoveryReviewInput] = []
    var settledDeleteIdentities: [CloudTextStorageIdentity] = []
    let pendingDeletes = try Dictionary(uniqueStoredRows:
      stored.pendingDeletes.map { ($0.reference, $0) }
    )
    // Without a readable base nothing shows that iCloud still holds the version deleted here, so
    // its record comes back and the queued deletion is dropped.
    let standingDeletes = Set(pendingDeletes.keys).subtracting(unknownBases.keys)
    let initialFetchStep = CloudFullInitialFetchStep(
      inventorySource, startsWithoutToken: expectedEngine == nil, dataZone: dataZone
    )
    let nextInventory = stored.namespaceState.inventory(after: initialFetchStep)
    let cleanInitialFetch = nextInventory?.canProveAbsence == true
      && CloudFullSyncPersistence.isCleanInitialMetadataFetch(
      batch, dataZone: dataZone
    )
    let batchObservedIDs = Set(normalized.results.compactMap(\.id))
    let observedIDs = batchObservedIDs
      .union((nextInventory?.observed ?? []).map(CloudFullSyncPersistence.recordID))
    var results = normalized.results
    if cleanInitialFetch {
      // Re-plan an unresolved snip read in an earlier batch of this attempt,
      // including one made ready by a cached list now proven absent remotely.
      // Use its accepted server body as the base and merge current local edits;
      // never blindly replay the cached local mutation after a restart.
      for accepted in allAccepted where accepted.reference.kind == .snip
        && nextInventory?.observed.contains(accepted.identity) == true
        && !batchObservedIDs.contains(CloudFullSyncPersistence.recordID(accepted.identity))
        && !blockedReplayIDs.contains(CloudFullSyncPersistence.recordID(accepted.identity))
      {
        let missingDependency = accepted.dependencyListID.map { listID in
          listID != SnipList.inbox.id && nextInventory?.observed.contains(
            CloudFullSyncPersistence.storageIdentity(.list(listID, in: dataZone))
          ) == false
        } == true
        guard accepted.isDeferred || missingDependency else { continue }
        results.append(.record(try CloudFullSyncPersistence.snapshot(accepted)))
      }
      // A fresh complete inventory can omit deleted records rather than returning
      // tombstones. Retire absent accepted snips through the normal deletion reducer.
      results.append(contentsOf: allAccepted
        .filter { $0.reference.kind == .snip }
        .map { CloudFullSyncPersistence.recordID($0.identity) }
        .filter { !observedIDs.contains($0) }
        .filter { !blockedReplayIDs.contains($0) }
        .map(NormalizedItem.deleted))
    }
    /// Planned from the accepted version, so these aren't fetch results.
    var replannedIDs: Set<CloudRecordID> = []
    if case .fetched = batch {
      // Earlier 0.6.1 betas stored a delete conflict that nothing could settle. Replan its
      // accepted server version so the commit restores it and retires the stored row.
      // Like the deferred rebase below, this is not a fetch result for resolvedFetchIDs.
      let plannedIDs = Set(results.compactMap(\.id))
      for accepted in allAccepted where Self.hasStoredDeleteConflict(accepted.reference, in: stored.conflicts) {
        let id = CloudFullSyncPersistence.recordID(accepted.identity)
        guard !plannedIDs.contains(id), !blockedReplayIDs.contains(id) else { continue }
        results.append(.record(try CloudFullSyncPersistence.snapshot(accepted)))
        replannedIDs.insert(id)
      }
    }
    var attachmentTransitions: [CloudAttachmentTransition] = []
    var resolvedFetchIDs: Set<CloudRecordID> = []
    var entityResults = try results.filter { normalizedItem in
      let result = normalizedItem.fetchResult
      switch try attachmentPlanner.reduce(result) {
      case .unhandled:
        return true
      case .handled(let transition):
        if case .record(let snapshot) = result { resolvedFetchIDs.insert(snapshot.id) }
        if case .deleted(let id) = result { resolvedFetchIDs.insert(id) }
        if let transition { attachmentTransitions.append(transition) }
        return false
      }
    }
    let deletedMetadata = Set(attachmentTransitions.compactMap { transition -> CloudTextStorageIdentity? in
      if case .remoteMetadataDeleted(let identity, _) = transition { return identity }
      return nil
    })
    let incomingParents = Dictionary(attachmentTransitions.compactMap { transition -> (UUID, UUID)? in
      if case .remoteMetadataAccepted(let metadata, _, _, _) = transition {
        return (metadata.attachmentID, metadata.snipID)
      }
      return nil
    }, uniquingKeysWith: { _, last in last })
    var snipsWithNewFiles: Set<CloudEntityReference> = []
    if case .fetched = batch {
      // A file another device added to a snip deleted here is an edit of that snip, so the snip
      // comes back (ADR 0014). Its own record is unchanged and usually isn't in this batch.
      let readIDs = Set(entityResults.compactMap { item -> CloudRecordID? in
        if case .failed = item { return nil }
        return item.id
      })
      for case .remoteMetadataAccepted(let file, _, _, _) in attachmentTransitions
      where publications[file.attachmentID] == nil && snipWasRemovedHere(file.snipID) {
        let reference = CloudEntityReference(kind: .snip, domainID: file.snipID)
        guard let accepted = byReference[reference],
          snipsWithNewFiles.insert(reference).inserted
        else { continue }
        let id = CloudFullSyncPersistence.recordID(accepted.identity)
        guard !readIDs.contains(id), !blockedReplayIDs.contains(id) else { continue }
        entityResults.append(.record(try CloudFullSyncPersistence.snapshot(accepted)))
        replannedIDs.insert(id)
      }
    }
    let publicationsBySnip = Dictionary(grouping: attachmentStorage.publications, by: \.metadata.snipID)
    let linkedFileIDs = Set(local.snips.flatMap(\.attachments).map(\.id))
    /// A complete inventory omits deleted files too, and nothing later will report them.
    func unreportedDeletions(_ files: [CloudAttachmentPublication]) -> [CloudAttachmentTransition] {
      files.compactMap { file in
        let id = CloudAttachmentRecordCodec.recordID(file.metadataIdentity)
        guard file.metadataAccepted, !observedIDs.contains(id), !blockedReplayIDs.contains(id) else { return nil }
        return .remoteMetadataDeleted(metadataIdentity: file.metadataIdentity)
      }
    }
    for normalizedItem in entityResults {
      let result = normalizedItem.fetchResult
      if case .saved(let snapshot) = normalizedItem {
        if let item = try Self.savedItem(snapshot, accepted: byReference) {
          items.append(item)
        }
        continue
      }
      switch result {
      case .record(let snapshot):
        if let item = try Self.recordItem(
          snapshot,
          namespaceKey: namespaceKey,
          local: local,
          accepted: byReference,
          conflicts: stored.conflicts,
          pendingDeleteReferences: standingDeletes,
          unknownBases: unknownBases,
          snipsWithNewFiles: snipsWithNewFiles
        ) {
          items.append(item)
          if item.acceptedAction == .upsert, !replannedIDs.contains(snapshot.id) {
            resolvedFetchIDs.insert(snapshot.id)
          }
          // A restored record withdraws the unacknowledged deletion queued against its
          // older version, in the same commit.
          if Self.restoresMissingLocalRow(item),
            let pending = pendingDeletes[item.accepted.reference], pending.identity == item.accepted.identity
          {
            settledDeleteIdentities.append(pending.identity)
          }
          if cleanInitialFetch, Self.restoresMissingLocalRow(item), item.accepted.reference.kind == .snip {
            // A merge here can have moved a file to another snip, which sends its own change.
            attachmentTransitions += unreportedDeletions(
              (publicationsBySnip[item.accepted.reference.domainID] ?? [])
                .filter { !linkedFileIDs.contains($0.metadata.attachmentID) })
          }
        }
      case .deleted(let id):
        resolvedFetchIDs.insert(id)
        let identity = CloudFullSyncPersistence.storageIdentity(id)
        let known = byIdentity[identity]
        guard let accepted = known.map(CloudFullSyncPersistence.acceptedInput)
          ?? unknownByIdentity[identity].map(Self.removalInput)
        else { continue }
        let plan = try Self.deleteItem(
          accepted,
          known: known,
          namespaceKey: namespaceKey,
          local: local,
          hasPendingDelete: pendingDeletes[accepted.reference] != nil,
          publications: publications,
          deletedMetadata: deletedMetadata,
          reportsDeletedFiles: !cleanInitialFetch,
          incomingParents: incomingParents
        )
        items.append(plan.item)
        if cleanInitialFetch, case .removeSnip(let snipID) = plan.item.localMutation {
          let files = local.snips.first { $0.id == snipID }?.attachments ?? []
          attachmentTransitions += unreportedDeletions(
            files.compactMap { publications[$0.id] }.filter { $0.metadata.snipID == snipID })
        }
        // While a record is held, its queued deletion marks a snip Undo restored, so a repeated
        // recovery keeps it too. Resolving the archive settles the deletion.
        if pendingDeletes[accepted.reference]?.identity == accepted.identity,
          !recovery.blockedReferences.contains(accepted.reference)
            || !localReferences.contains(accepted.reference)
        {
          settledDeleteIdentities.append(accepted.identity)
        }
        if let review = plan.review { recoveryReviews.append(review) }
        if !plan.movedSnipIDs.isEmpty {
          movedByDeletedList[accepted.reference.domainID, default: []] += plan.movedSnipIDs
        }
      case .failed:
        continue
      }
    }
    let withdrawnDeleteIdentities = withdrawnDeletes(sentItemResults: normalized.sentItemResults)
    if !movedByDeletedList.isEmpty {
      // One event per batch: the commit keys recovery events by batch.
      recoveryInputs.append(try CloudFullSyncPersistence.deletedListPlacementInput(
        namespaceKey: namespaceKey, batchID: batch.id, moved: movedByDeletedList
      ))
    }
    // Reconcile parked intent with the current snip before dependency release.
    // This also keeps an ambiguous old absence on the normal conflict path.
    let arrivingListIDs = Set(items.compactMap {
      $0.acceptedAction == .upsert && $0.accepted.reference.kind == .list
        ? $0.accepted.reference.domainID : nil
    })
    let plannedReferences = Set(items.map { $0.accepted.reference })
    let failedBatchIDs = Set(normalized.results.compactMap { item -> CloudRecordID? in
      guard case .failed(let id, _) = item else { return nil }
      return id
    })
    for accepted in allAccepted where accepted.isDeferred
      && accepted.dependencyListID.map(arrivingListIDs.contains) == true
      && !plannedReferences.contains(accepted.reference)
      && (!batchObservedIDs.contains(CloudFullSyncPersistence.recordID(accepted.identity))
        || failedBatchIDs.contains(CloudFullSyncPersistence.recordID(accepted.identity)))
      && !blockedReplayIDs.contains(CloudFullSyncPersistence.recordID(accepted.identity))
    {
      let snapshot = try CloudFullSyncPersistence.snapshot(accepted)
      if let item = try Self.recordItem(
        snapshot, namespaceKey: namespaceKey, local: local, accepted: byReference,
        conflicts: stored.conflicts,
        pendingDeleteReferences: standingDeletes,
        unknownBases: unknownBases,
        snipsWithNewFiles: snipsWithNewFiles
      ) { items.append(item) }
      // This is a rebase of previously accepted intent, not a successful fetch.
      // Do not add its ID to resolvedFetchIDs: the failed-read sending barrier
      // remains until a real record read or deletion resolves it.
    }
    if cleanInitialFetch {
      // Preserve local lists, but discard bases proven absent from iCloud. Active
      // outbound planning will recreate those rows without an obsolete server base.
      for accepted in allAccepted where accepted.reference.kind == .list
        && !observedIDs.contains(CloudFullSyncPersistence.recordID(accepted.identity))
        && !blockedReplayIDs.contains(CloudFullSyncPersistence.recordID(accepted.identity))
      {
        items.append(CloudFullBatchItem(
          accepted: CloudFullSyncPersistence.acceptedInput(accepted),
          acceptedAction: .remove,
          expectedLocalRevision: accepted.localRevision,
          expectedSystemFields: accepted.systemFields,
          localMutation: .none,
          conflict: nil,
          quarantine: nil
        ))
        if pendingDeletes[accepted.reference]?.identity == accepted.identity {
          settledDeleteIdentities.append(accepted.identity)
        }
      }
    }
    let localListIDs = Set(local.lists.map(\.id))
    let deletedLocalListIDs = Set(items.compactMap {
      $0.acceptedAction == .remove && $0.accepted.reference.kind == .list
        && $0.localMutation != .none ? $0.accepted.reference.domainID : nil
    })
    let survivingLocalListIDs = localListIDs.subtracting(deletedLocalListIDs)
    let localSnipLists = Dictionary(uniqueKeysWithValues: local.snips.map { ($0.id, $0.listID) })
    var enrollment = stored.enrolledEntities
    for item in items where item.acceptedAction == .remove {
      if item.accepted.reference.kind == .list, item.localMutation == .none,
        localListIDs.contains(item.accepted.reference.domainID)
      { continue }
      enrollment.remove(item.accepted.reference)
    }
    let incomingLists = Set(items.compactMap {
      $0.acceptedAction == .upsert && $0.accepted.reference.kind == .list
        ? $0.accepted.reference.domainID : nil
    })
    enrollment.formUnion(incomingLists.map { CloudEntityReference(kind: .list, domainID: $0) })
    // Older active namespaces can omit virtual Inbox from enrollment. A repair's
    // accepted acknowledgement supplies the checked dependency needed to enroll it.
    if items.contains(where: {
      $0.acceptedAction == .upsert && $0.accepted.reference.kind == .snip
        && $0.accepted.dependencyListID == SnipList.inbox.id
        && byReference[$0.accepted.reference]?.wasMaterializedBeforeDeferral == true
    }) {
      enrollment.insert(CloudEntityReference(kind: .list, domainID: SnipList.inbox.id))
    }
    var acceptedAfterBatch = Dictionary(uniqueKeysWithValues: allAccepted.map {
      ($0.reference, CloudFullSyncPersistence.acceptedInput($0))
    })
    for item in items {
      if item.acceptedAction == .upsert {
        acceptedAfterBatch[item.accepted.reference] = item.accepted
      } else if item.acceptedAction == .remove {
        acceptedAfterBatch.removeValue(forKey: item.accepted.reference)
      }
    }
    for accepted in acceptedAfterBatch.values where accepted.reference.kind == .snip {
      guard let listID = accepted.dependencyListID,
        enrollment.contains(CloudEntityReference(kind: .list, domainID: listID))
      else {
        enrollment.remove(accepted.reference)
        continue
      }
      if let currentListID = localSnipLists[accepted.reference.domainID],
        currentListID == SnipList.inbox.id || survivingLocalListIDs.contains(currentListID)
      {
        enrollment.insert(CloudEntityReference(kind: .list, domainID: currentListID))
      }
      enrollment.insert(accepted.reference)
    }
    let graphRepairs = CloudFullGraphReconciler.repairs(
      completeInventory: cleanInitialFetch ? nextInventory?.observed : nil,
      dataZone: dataZone,
      accepted: acceptedAfterBatch,
      priorRepairs: Dictionary(uniqueKeysWithValues: allAccepted.compactMap {
        value in value.graphRepair.map { (value.reference, $0) }
      }),
      items: items,
      quarantines: stored.quarantines,
      local: local
    )
    enrollment.subtract(graphRepairs.map {
      CloudEntityReference(kind: .snip, domainID: $0.snipID)
    })
    // A quarantined row can leave enrollment without either a local item or a base.
    // Keep its archive, but defer enrollment until a checked base supplies its list.
    let localSnipIDs = Set(local.snips.map(\.id))
    enrollment = Set(enrollment.filter { reference in
      reference.kind != .snip || acceptedAfterBatch[reference] != nil
        || localSnipIDs.contains(reference.domainID)
    })
    return CloudFullBatchCommit(
      namespaceKey: namespaceKey.rawValue,
      batchID: batch.id,
      expectedEngineState: expectedEngine,
      nextEngineState: try normalized.nextEngine.map { try JSONEncoder().encode($0) },
      nextEnrollment: enrollment,
      expectedNamespaceRevision: stored.namespaceState.revision,
      nextNamespaceState: Self.nextNamespaceState(
        current: stored.namespaceState,
        batch: batch,
        dataZone: dataZone,
        ownedZones: Set([dataZone] + (payloadZone.map { [$0] } ?? [])),
        attachmentOperationIDs: normalized.attachmentOperationIDs,
        initialFetch: initialFetchStep
      ),
      rawBatchData: rawBatchData,
      outboundBindings: normalized.outboundBindings,
      recoveryInputs: recoveryInputs,
      recoveryChanges: try {
        guard case .fetched = batch else { return [] }
        return try CloudFullSyncPersistence.fetchRecoveryChanges(recoveryEvents, resolved: resolvedFetchIDs)
      }(),
      recoveryReviews: recoveryReviews,
      graphRepairs: graphRepairs,
      settledDeleteIdentities: settledDeleteIdentities,
      withdrawnDeleteIdentities: withdrawnDeleteIdentities,
      attachmentTransitions: attachmentTransitions,
      items: items
    )
  }

  /// Queued deletions of snips Undo restored (ADR 0023) that can no longer arrive, because a send
  /// found the snip still in iCloud. A fetch can't show that: the deletion may be on its way.
  private func withdrawnDeletes(
    sentItemResults: [CloudRecordID: CloudSendItemResult]
  ) -> [CloudTextStorageIdentity] {
    stored.pendingDeletes.filter { pending in
      guard pending.reference.kind == .snip,
        local.snips.contains(where: { $0.id == pending.reference.domainID })
      else { return false }
      return switch sentItemResults[CloudFullSyncPersistence.recordID(pending.identity)] {
      case .saved, .conflict: true
      default: false
      }
    }.map(\.identity)
  }

  private static func savedItem(
    _ snapshot: CloudRecordSnapshot,
    accepted: [CloudEntityReference: CloudAcceptedEntity]
  ) throws -> CloudFullBatchItem? {
    let input: CloudAcceptedEntityInput
    let binding: CloudRecordBinding
    switch snapshot.recordType {
    case "Snip":
      let record = try CloudFullRecordCodec.snip(from: snapshot)
      input = try acceptedInput(record, snapshot: snapshot)
      binding = record.binding
    case "List":
      let record = try CloudFullRecordCodec.list(from: snapshot)
      input = try acceptedInput(record, snapshot: snapshot)
      binding = record.binding
    default:
      return nil
    }
    guard binding == .canonical else { return quarantineItem(input, snapshot: snapshot) }
    let base = accepted[input.reference]
    // This acknowledges the submitted save, not a remote edit. Advance the accepted
    // body and shadow without changing local rows: they may have changed or been
    // deleted since submission, including before the first save was accepted.
    return CloudFullBatchItem(
      accepted: input,
      expectedLocalRevision: base?.localRevision,
      expectedSystemFields: base?.systemFields,
      localMutation: .none,
      conflict: nil,
      quarantine: nil
    )
  }

  private static func recordItem(
    _ snapshot: CloudRecordSnapshot,
    namespaceKey: CloudSyncNamespaceKey,
    local: SnipLibrarySnapshot,
    accepted: [CloudEntityReference: CloudAcceptedEntity],
    conflicts: [CloudStoredConflict],
    pendingDeleteReferences: Set<CloudEntityReference>,
    unknownBases: [CloudEntityReference: CloudStoredQuarantine],
    snipsWithNewFiles: Set<CloudEntityReference>
  ) throws -> CloudFullBatchItem? {
    if snapshot.recordType == "Snip" {
      let server = try CloudFullRecordCodec.snip(from: snapshot)
      let input = try acceptedInput(server, snapshot: snapshot)
      if server.binding != .canonical {
        return quarantineItem(input, snapshot: snapshot)
      }
      let row = accepted[input.reference]
      let unknownBase = unknownBases[input.reference]
      let base = unknownBase == nil ? row : nil
      let current = local.snips.first { $0.id == server.domainID }
      let serverFields = try CloudFullSyncPersistence.snipFields(server)
      // A queued deletion was planned against the accepted base. A newer server version
      // wins like an unqueued deletion: it is restored below and the deletion withdrawn.
      let hasNewFile = snipsWithNewFiles.contains(input.reference)
      let serverChangedSinceDeletion = try current == nil && base.map {
        try hasNewFile || !CloudFullSyncPersistence.sameSnipFields(
          CloudFullSyncPersistence.snipFields(CloudFullSyncPersistence.snipRecord($0)), serverFields
        )
      } == true
      if current == nil, pendingDeleteReferences.contains(input.reference), !serverChangedSinceDeletion {
        return CloudFullBatchItem(
          accepted: input,
          expectedLocalRevision: base?.localRevision,
          expectedSystemFields: base?.systemFields,
          localPrecondition: .none,
          localMutation: .none,
          conflict: nil,
          quarantine: nil
        )
      }
      var merged = serverFields
      var conflict: CloudConflictInput?
      if let current, let base {
        let baseRecord = try CloudFullSyncPersistence.snipRecord(base)
        let ancestor = try CloudFullSyncPersistence.snipFields(baseRecord)
        var currentFields = CloudFullSyncPersistence.snipFields(current, accepted: baseRecord)
        if base.isDeferred,
          let deferred = base.deferredLocalMutation,
          case .exactSnip(let before) = deferred.precondition,
          case .upsertSnip(let pending) = deferred.mutation
        {
          // The accepted shadow has already advanced, but this intent has not
          // touched the local snip. Its captured local row is the merge ancestor.
          // Reusing the server shadow as ancestor would mistake the old placement
          // for a new local move and discard the pending remote move.
          // Edits made after this intent was parked are newer, not concurrent
          // remote edits. Keep them and apply only its still-unchanged fields.
          let rebased = try CloudThreeWayMerge.snip(
            base: CloudFullSyncPersistence.snipFields(before, accepted: baseRecord),
            local: CloudFullSyncPersistence.snipFields(pending, accepted: baseRecord),
            server: currentFields
          )
          currentFields = rebased.merged
        }
        let result = try CloudThreeWayMerge.snip(
          base: ancestor, local: currentFields, server: serverFields
        )
        merged = result.merged
        conflict = try result.conflict.map { payload in
          let key = CloudConflictKey.make(
            namespaceKey: namespaceKey,
            recordID: snapshot.id,
            ancestorSystemFields: base.systemFields,
            serverSystemFields: snapshot.shadow.systemFields
          )
          let priorPayload = conflicts.first { prior in
            prior.key == key && prior.reference == input.reference && prior.format == .snipMergeV1
              && (try? JSONDecoder().decode(CloudSnipConflictPayload.self, from: prior.payload)) == payload
          }?.payload
          return CloudConflictInput(
            key: key,
            reference: input.reference,
            format: .snipMergeV1,
            payload: try priorPayload ?? JSONEncoder().encode(payload),
            recovery: .snip(CloudFullSyncPersistence.recoveredSnip(
              payload,
              key: key,
              attachments: current.attachments
            ))
          )
        }
      } else if current == nil, let base,
        !base.isDeferred || base.wasMaterializedBeforeDeferral || base.hasUnresolvedLegacyAbsence
      {
        // A local deletion stays deleted while the server still holds the version it
        // deleted. A remote edit that reached iCloud first wins: the server version returns
        // below, which drops the deletion (ADR 0014). An ambiguous legacy absence and a
        // delete conflict stored by an earlier build restore too.
        let baseFields = try CloudFullSyncPersistence.snipFields(
          CloudFullSyncPersistence.snipRecord(base)
        )
        if !base.hasUnresolvedLegacyAbsence, !hasNewFile,
          !Self.hasStoredDeleteConflict(input.reference, in: conflicts),
          CloudFullSyncPersistence.sameSnipFields(baseFields, serverFields)
        {
          return CloudFullBatchItem(
            accepted: input,
            expectedLocalRevision: base.localRevision,
            expectedSystemFields: base.systemFields,
            localPrecondition: .requireMissing,
            localMutation: .none,
            conflict: nil,
            quarantine: nil
          )
        }
      } else if let current {
        let localFields = CloudFullSyncPersistence.snipFields(current, accepted: nil)
        let conflictFields: Set<CloudSnipConflictField> = unknownBase != nil
          ? CloudThreeWayMerge.differingFields(local: localFields, server: serverFields)
          : localFields == serverFields ? [] : [.text, .source, .isDone, .placement]
        if !conflictFields.isEmpty {
          let key = CloudConflictKey.make(
              namespaceKey: namespaceKey,
              recordID: snapshot.id,
              ancestorSystemFields: try unknownBase.map {
                try Self.unknownAncestor($0, local: localFields)
              } ?? Data(),
              serverSystemFields: snapshot.shadow.systemFields
            )
          let payload = CloudSnipConflictPayload(
            fields: conflictFields,
            local: localFields,
            server: serverFields
          )
          conflict = CloudConflictInput(
            key: key,
            reference: input.reference,
            format: .snipMergeV1,
            payload: try JSONEncoder().encode(payload),
            recovery: .snip(CloudFullSyncPersistence.recoveredSnip(
              payload,
              key: key,
              attachments: current.attachments
            ))
          )
        }
      }
      return CloudFullBatchItem(
        accepted: input,
        expectedLocalRevision: row?.localRevision,
        expectedSystemFields: row?.systemFields,
        localPrecondition: current.map { .exactSnip(CloudLocalSnipMutation($0)) }
          ?? .requireMissing,
        localMutation: .upsertSnip(CloudFullSyncPersistence.localMutation(merged)),
        conflict: conflict,
        quarantine: nil
      )
    }
    guard snapshot.recordType == "List" else { return nil }
    let server = try CloudFullRecordCodec.list(from: snapshot)
    let input = try acceptedInput(server, snapshot: snapshot)
    if server.binding != .canonical { return quarantineItem(input, snapshot: snapshot) }
    let row = accepted[input.reference]
    let unknownBase = unknownBases[input.reference]
    let base = unknownBase == nil ? row : nil
    let current = local.lists.first { $0.id == server.domainID }
    let serverFields = try CloudFullSyncPersistence.listFields(server)
    let serverChangedSinceDeletion = try current == nil && base.map {
      try !CloudFullSyncPersistence.sameListFields(
        CloudFullSyncPersistence.listFields(CloudFullSyncPersistence.listRecord($0)), serverFields
      )
    } == true
    if pendingDeleteReferences.contains(input.reference), !serverChangedSinceDeletion {
      return CloudFullBatchItem(
        accepted: input,
        expectedLocalRevision: base?.localRevision,
        expectedSystemFields: base?.systemFields,
        localPrecondition: current.map { .exactList(CloudLocalListMutation($0)) } ?? .none,
        localMutation: .none,
        conflict: nil,
        quarantine: nil
      )
    }
    var merged = serverFields
    var conflict: CloudConflictInput?
    if let current, let base {
      let result = try CloudThreeWayMerge.list(
        base: try CloudFullSyncPersistence.listFields(
          CloudFullSyncPersistence.listRecord(base)
        ),
        local: CloudFullSyncPersistence.listFields(current, updatedAt: serverFields.updatedAt),
        server: serverFields
      )
      merged = result.merged
      conflict = try result.conflict.map {
        let key = CloudConflictKey.make(
          namespaceKey: namespaceKey,
          recordID: snapshot.id,
          ancestorSystemFields: base.systemFields,
          serverSystemFields: snapshot.shadow.systemFields
        )
        return CloudConflictInput(
          key: key,
          reference: input.reference,
          format: .listMergeV1,
          payload: try JSONEncoder().encode($0),
          recovery: .list(CloudFullSyncPersistence.recoveredList($0, key: key))
        )
      }
    } else if let current, let unknownBase {
      let localFields = CloudFullSyncPersistence.listFields(current, updatedAt: serverFields.updatedAt)
      let conflictFields = CloudThreeWayMerge.differingFields(local: localFields, server: serverFields)
      if !conflictFields.isEmpty {
        let key = CloudConflictKey.make(
          namespaceKey: namespaceKey,
          recordID: snapshot.id,
          ancestorSystemFields: try Self.unknownAncestor(unknownBase, local: localFields),
          serverSystemFields: snapshot.shadow.systemFields
        )
        let payload = CloudListConflictPayload(
          fields: conflictFields, local: localFields, server: serverFields)
        conflict = CloudConflictInput(
          key: key,
          reference: input.reference,
          format: .listMergeV1,
          payload: try JSONEncoder().encode(payload),
          recovery: .list(CloudFullSyncPersistence.recoveredList(payload, key: key))
        )
      }
    } else if current == nil, let base {
      // As for snips: a remote edit that reached iCloud first restores the list below.
      let baseFields = try CloudFullSyncPersistence.listFields(
        CloudFullSyncPersistence.listRecord(base)
      )
      if !Self.hasStoredDeleteConflict(input.reference, in: conflicts),
        CloudFullSyncPersistence.sameListFields(baseFields, serverFields)
      {
        return CloudFullBatchItem(
          accepted: input,
          expectedLocalRevision: base.localRevision,
          expectedSystemFields: base.systemFields,
          localPrecondition: .requireMissing,
          localMutation: .none,
          conflict: nil,
          quarantine: nil
        )
      }
    }
    return CloudFullBatchItem(
      accepted: input,
      expectedLocalRevision: row?.localRevision,
      expectedSystemFields: row?.systemFields,
      localPrecondition: current.map { .exactList(CloudLocalListMutation($0)) }
        ?? .requireMissing,
      localMutation: .upsertList(CloudFullSyncPersistence.localList(merged)),
      conflict: conflict,
      quarantine: nil
    )
  }

  /// Whether the item brings back a record whose local row is missing.
  static func restoresMissingLocalRow(_ item: CloudFullBatchItem) -> Bool {
    guard item.acceptedAction == .upsert, item.localPrecondition == .requireMissing else { return false }
    switch item.localMutation {
    case .upsertSnip, .upsertList: return true
    default: return false
    }
  }

  /// Whether an earlier build stored a delete conflict for this record. Such rows have no
  /// review; the commit retires them once the record is restored or removed.
  private static func hasStoredDeleteConflict(
    _ reference: CloudEntityReference,
    in conflicts: [CloudStoredConflict]
  ) -> Bool {
    conflicts.contains { conflict in
      guard conflict.reference == reference else { return false }
      let decoder = JSONDecoder()
      switch (reference.kind, conflict.format) {
      case (.snip, .snipMergeV1):
        return (try? decoder.decode(CloudSnipDeleteConflictPayload.self, from: conflict.payload)) != nil
      case (.list, .listMergeV1):
        return (try? decoder.decode(CloudListDeleteConflictPayload.self, from: conflict.payload)) != nil
      default:
        return false
      }
    }
  }

  private struct DeletedRecordPlan {
    let item: CloudFullBatchItem
    let review: CloudRecoveryReviewInput?
    let movedSnipIDs: [UUID]
  }

  /// Separates reviews made without a base, which could otherwise share a key for one server
  /// version and disagree about its content.
  private static func unknownAncestor(
    _ archive: CloudStoredQuarantine, local: some Encodable
  ) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try archive.payload + encoder.encode(local)
  }

  /// Stands in for a record whose archived bytes cannot be read, only to plan its removal.
  /// The archived bytes keep the recovery key unique to this revision; nothing here is stored
  /// as accepted content.
  private static func removalInput(_ archive: CloudStoredQuarantine) -> CloudAcceptedEntityInput {
    CloudAcceptedEntityInput(
      reference: archive.reference,
      identity: archive.identity,
      schemaVersion: 0,
      acceptedData: Data(),
      presenceData: Data(),
      shadowData: archive.payload,
      systemFields: archive.payload
    )
  }

  private static func deleteItem(
    _ input: CloudAcceptedEntityInput,
    known: CloudAcceptedEntity?,
    namespaceKey: CloudSyncNamespaceKey,
    local: SnipLibrarySnapshot,
    hasPendingDelete: Bool,
    publications: [UUID: CloudAttachmentPublication],
    deletedMetadata: Set<CloudTextStorageIdentity>,
    reportsDeletedFiles: Bool,
    incomingParents: [UUID: UUID]
  ) throws -> DeletedRecordPlan {
    switch input.reference.kind {
    case .snip:
      let current = local.snips.first { $0.id == input.reference.domainID }
      let acceptedRecord = try known.map(CloudFullSyncPersistence.snipRecord)
      let remainingAttachments = current?.attachments.filter { attachment in
        if let parent = incomingParents[attachment.id], parent != current?.id { return false }
        return publications[attachment.id].map { !deletedMetadata.contains($0.metadataIdentity) } ?? true
      } ?? []
      // A remote removal can leave gaps in the accepted positions.
      let positions = remainingAttachments.compactMap { publications[$0.id]?.metadata.position }
      let hasLocalReorder = zip(positions, positions.dropFirst()).contains { $0 > $1 }
      let hasLocalAttachmentEdits = remainingAttachments.contains { attachment in
        guard let publication = publications[attachment.id] else { return true }
        let metadata = publication.metadata
        return !publication.metadataAccepted || !publication.isLocallyPresent
          || metadata.snipID != current?.id
          || metadata.fileName != attachment.fileName || metadata.contentType != attachment.contentType
          || metadata.byteCount != attachment.byteCount
          // The deletion left a file this device published, so the peer never saw it. A complete
          // inventory can't show that, because it omits deleted files instead of reporting them.
          || reportsDeletedFiles && publication.localSourceURL != nil
      }
      let shouldRecover = try current.map { snip in
        if hasPendingDelete { return false }
        // Nothing shows whether this snip was edited here, so it is kept.
        guard let acceptedRecord else { return true }
        return !CloudFullSyncPersistence.sameSnipFields(
          try CloudFullSyncPersistence.snipFields(acceptedRecord),
          CloudFullSyncPersistence.snipFields(snip, accepted: acceptedRecord)
        )
          || hasLocalAttachmentEdits || hasLocalReorder
      } ?? false
      let key = CloudConflictKey.make(
        namespaceKey: namespaceKey,
        recordID: CloudFullSyncPersistence.recordID(input.identity),
        ancestorSystemFields: input.systemFields,
        serverSystemFields: Data()
      )
      let recovered = current.flatMap { snip -> Snip? in
        guard shouldRecover else { return nil }
        // Another device can recover the same snip with its own edit, so the copies need separate IDs.
        return Snip(
          id: UUID(),
          requestID: UUID(),
          createdAt: snip.createdAt,
          updatedAt: snip.updatedAt,
          content: snip.content,
          origin: snip.origin,
          source: snip.source,
          listID: SnipList.inbox.id,
          isDone: snip.isDone,
          doneAt: snip.doneAt,
          pinnedAt: snip.pinnedAt,
          manualSortKey: snip.manualSortKey,
          attachments: remainingAttachments
        )
      }
      return DeletedRecordPlan(item: CloudFullBatchItem(
        accepted: input,
        acceptedAction: .remove,
        expectedLocalRevision: known?.localRevision,
        expectedSystemFields: known?.systemFields,
        localPrecondition: current.map { .exactSnip(CloudLocalSnipMutation($0)) } ?? .requireMissing,
        localMutation: {
          // Undo restored the snip after its deletion was queued. Only the server copy is gone,
          // so the snip keeps its ID and uploads again as new.
          guard let current, !hasPendingDelete else { return .none }
          guard let recovered else { return .removeSnip(input.reference.domainID) }
          return .recoverDeletedSnip(
            original: CloudLocalSnipMutation(current),
            recovered: CloudLocalSnipMutation(recovered),
            attachmentIDs: current.attachments.map(\.id)
          )
        }(),
        conflict: nil,
        quarantine: nil
      ), review: recovered.map { recovered in
        CloudRecoveryReviewInput(
          conflictKey: key,
          recovery: .snip(RecoveredSnip(
            id: recovered.id,
            currentSnipID: input.reference.domainID,
            recovered: recovered,
            conflictingFields: [.text, .source, .done, .placement],
            state: .promoted
          ))
        )
      }, movedSnipIDs: [])
    case .list:
      let current = local.lists.first { $0.id == input.reference.domainID }
      let moved = current.map { list in
        local.snips.filter { $0.listID == list.id }.map(CloudLocalSnipMutation.init)
      } ?? []
      return DeletedRecordPlan(item: CloudFullBatchItem(
        accepted: input,
        acceptedAction: .remove,
        expectedLocalRevision: known?.localRevision,
        expectedSystemFields: known?.systemFields,
        localPrecondition: current.map { .exactList(CloudLocalListMutation($0)) } ?? .requireMissing,
        localMutation: current.map { list in
          moved.isEmpty
            ? .removeList(list.id)
            : .removeListAndMoveSnips(list: CloudLocalListMutation(list), snips: moved)
        } ?? .none,
        conflict: nil,
        quarantine: nil
      ), review: nil, movedSnipIDs: moved.map(\.snipID))
    }
  }

  private static func quarantineItem(
    _ input: CloudAcceptedEntityInput,
    snapshot: CloudRecordSnapshot
  ) -> CloudFullBatchItem {
    CloudFullBatchItem(
      accepted: input,
      acceptedAction: .quarantine,
      expectedLocalRevision: nil,
      expectedSystemFields: nil,
      localMutation: .none,
      conflict: nil,
      quarantine: CloudQuarantineInput(
        key: "legacy|\(snapshot.id.zone.ownerName)|\(snapshot.id.zone.name)|\(snapshot.id.name)",
        reference: input.reference,
        identity: input.identity,
        payload: snapshot.shadow.data
      )
    )
  }

  static func acceptedInput(
    _ record: CloudTypedSnipRecord,
    snapshot: CloudRecordSnapshot
  ) throws -> CloudAcceptedEntityInput {
    CloudAcceptedEntityInput(
      reference: CloudEntityReference(kind: .snip, domainID: record.domainID),
      identity: CloudFullSyncPersistence.storageIdentity(snapshot.id),
      schemaVersion: record.schemaVersion,
      acceptedData: try JSONEncoder().encode(record),
      presenceData: try JSONEncoder().encode(record),
      shadowData: snapshot.shadow.data,
      systemFields: snapshot.shadow.systemFields,
      dependencyListID: try CloudFullSyncPersistence.snipFields(record).placement.listID
    )
  }

  static func acceptedInput(
    _ record: CloudTypedListRecord,
    snapshot: CloudRecordSnapshot
  ) throws -> CloudAcceptedEntityInput {
    CloudAcceptedEntityInput(
      reference: CloudEntityReference(kind: .list, domainID: record.domainID),
      identity: CloudFullSyncPersistence.storageIdentity(snapshot.id),
      schemaVersion: record.schemaVersion,
      acceptedData: try JSONEncoder().encode(record),
      presenceData: try JSONEncoder().encode(record),
      shadowData: snapshot.shadow.data,
      systemFields: snapshot.shadow.systemFields
    )
  }

}
