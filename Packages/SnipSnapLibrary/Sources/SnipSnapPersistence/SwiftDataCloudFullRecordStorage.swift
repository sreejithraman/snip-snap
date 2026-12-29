import CryptoKit
import Foundation
import SnipSnapCore
import SwiftData


extension SwiftDataSnipLibrary {
  package func recordCloudFullRecovery(_ input: CloudFullRecoveryInput) throws {
    guard input.storageVersion == 1 else { throw CloudFullStorageError.invalidBatchReplay }
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = try CloudWirePayloadEnvelope(
      format: .fullRecordV1,
      payload: encoder.encode(input)
    ).encoded()
    let eventKey = "full-recovery-\(input.batchID.uuidString.lowercased())"
    let existing = try context.fetch(FetchDescriptor<StoredCloudRecoveryEvent>())
      .first { $0.namespaceKey == input.namespaceKey && $0.eventKey == eventKey }
    if let existing {
      guard existing.payload == payload else { throw CloudFullStorageError.invalidBatchReplay }
      return
    }
    context.insert(
      StoredCloudRecoveryEvent(
        namespaceKey: input.namespaceKey,
        eventKey: eventKey,
        payload: payload
      )
    )
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
  }

  package func cloudFullRecoveryEvents(
    namespaceKey: CloudSyncNamespaceKey
  ) throws -> [CloudFullRecoveryInput] {
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    return try context.fetch(FetchDescriptor<StoredCloudRecoveryEvent>())
      .filter { $0.namespaceKey == namespaceKey && $0.eventKey.hasPrefix("full-recovery-") }
      .map { event in
        guard let envelope = CloudWirePayloadEnvelope.decode(event.payload),
          envelope.format == .fullRecordV1
        else { throw CloudFullStorageError.invalidBatchReplay }
        let input = try JSONDecoder().decode(CloudFullRecoveryInput.self, from: envelope.payload)
        guard input.storageVersion == 1,
          input.namespaceKey == namespaceKey,
          event.eventKey == "full-recovery-\(input.batchID.uuidString.lowercased())"
        else { throw CloudFullStorageError.invalidBatchReplay }
        return input
      }
      .sorted { $0.batchID.uuidString < $1.batchID.uuidString }
  }

  package func stagedCloudFullBatches(
    namespaceKey: CloudSyncNamespaceKey
  ) throws -> [CloudFullBatchCommit] {
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    return try context.fetch(FetchDescriptor<StoredCloudStagedBatch>())
      .filter { $0.namespaceKey == namespaceKey }
      .compactMap { record in
        guard let envelope = CloudWirePayloadEnvelope.decode(record.payload),
          envelope.format == .fullRecordV1
        else { return nil }
        let batch = try JSONDecoder().decode(CloudFullBatchCommit.self, from: envelope.payload)
        guard batch.namespaceKey == namespaceKey,
          batch.batchID == record.batchID,
          batch.storageVersion == 1
        else { throw CloudFullStorageError.invalidBatchReplay }
        return batch
      }
      .sorted { $0.batchID.uuidString < $1.batchID.uuidString }
  }

  package func stageCloudFullBatch(_ batch: CloudFullBatchCommit) throws {
    guard batch.storageVersion == 1 else { throw CloudFullStorageError.invalidBatchReplay }
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let payload = try Self.fullBatchData(batch)
    let id = "\(batch.namespaceKey)|\(batch.batchID.uuidString.lowercased())"
    if try SwiftDataCloudFullOperationReceipts.isReplay(
      .committedBatch(batch.batchID),
      namespaceKey: batch.namespaceKey,
      digest: Self.batchReceiptDigest(batch, encoded: payload),
      context: context
    ) {
      return
    }
    if let current = try context.fetch(FetchDescriptor<StoredCloudStagedBatch>())
      .first(where: { $0.id == id })
    {
      guard current.payload == payload else { throw CloudFullStorageError.invalidBatchReplay }
      return
    }
    context.insert(
      StoredCloudStagedBatch(
        namespaceKey: batch.namespaceKey,
        batchID: batch.batchID,
        payload: payload
      )
    )
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
  }

  /// Replaces only an uncommitted plan for the same durable raw transport batch.
  package func replaceStagedCloudFullBatch(_ batch: CloudFullBatchCommit) throws {
    guard batch.storageVersion == 1, let raw = batch.rawBatchData else {
      throw CloudFullStorageError.invalidBatchReplay
    }
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let id = "\(batch.namespaceKey)|\(batch.batchID.uuidString.lowercased())"
    guard let current = try context.fetch(FetchDescriptor<StoredCloudStagedBatch>())
      .first(where: { $0.id == id }),
      let envelope = CloudWirePayloadEnvelope.decode(current.payload),
      envelope.format == .fullRecordV1
    else { throw CloudFullStorageError.invalidBatchReplay }
    let prior = try JSONDecoder().decode(CloudFullBatchCommit.self, from: envelope.payload)
    guard prior.rawBatchData == raw,
      try SwiftDataCloudFullOperationReceipts.digest(
        for: .committedBatch(batch.batchID),
        namespaceKey: batch.namespaceKey,
        context: context
      ) == nil
    else { throw CloudFullStorageError.invalidBatchReplay }
    current.payload = try Self.fullBatchData(batch)
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
  }

  /// Turning sync off also reads a store whose sync rows are damaged. Accepted records without a
  /// required value are left out, because Core Data can crash while reading them.
  package func cloudFullStorageSnapshot(
    namespaceKey: CloudSyncNamespaceKey, forTurningSyncOff: Bool = false
  ) throws -> CloudFullStorageSnapshot {
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    SnipStoreUse.observer?(.acceptedRead)
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let source: (context: ModelContext, damage: StoredRowDamage?) = try forTurningSyncOff
      ? copyContext(container: container) : (syncContext(container: container), nil)
    let context = source.context
    let entities = try source.damage == .missingValue
      ? StoredLibraryReader(container: container)
        .acceptedEntities(namespaceKey: namespaceKey, skippingIncomplete: true)
      : acceptedEntities(namespaceKey: namespaceKey, container: container)
    let conflicts = try context.fetch(FetchDescriptor<StoredCloudFullConflict>())
      .filter { $0.namespaceKey == namespaceKey }
      .map { record -> CloudStoredConflict in
        guard let kind = CloudEntityKind(rawValue: record.kind),
          let format = CloudConflictFormat(rawValue: record.format)
        else {
          throw SnipLibraryError.invalidStore
        }
        let prefix = "\(namespaceKey)|conflict|"
        guard record.id.hasPrefix(prefix) else { throw SnipLibraryError.invalidStore }
        return CloudStoredConflict(
          key: String(record.id.dropFirst(prefix.count)),
          reference: CloudEntityReference(kind: kind, domainID: record.domainID),
          format: format,
          payload: record.payload
        )
      }.sorted { $0.key < $1.key }
    let enrollment = try context.fetch(FetchDescriptor<StoredCloudFullEnrollment>())
      .first { $0.namespaceKey == namespaceKey }
    let fullEnrollment = try Self.fullEnrollmentState(from: enrollment?.referencesData)
    let pendingDeletes = try Self.cloudPendingDeletes(
      namespaceKey: namespaceKey,
      context: context
    )
      .map { record -> CloudPendingDelete in
        guard let value = record.value else { throw SnipLibraryError.invalidStore }
        return value
      }
      .sorted {
        ($0.reference.kind.rawValue, $0.reference.domainID.uuidString)
          < ($1.reference.kind.rawValue, $1.reference.domainID.uuidString)
      }
    return CloudFullStorageSnapshot(
      readyEntities: entities.filter { !$0.isDeferred },
      deferredEntities: entities.filter(\.isDeferred),
      pendingDeletes: pendingDeletes,
      conflicts: conflicts,
      enrolledEntities: fullEnrollment.references,
      quarantines: try Self.quarantines(namespaceKey: namespaceKey, context: context),
      namespaceState: fullEnrollment.namespaceState
    )
  }

  package func quarantineCorruptCloudEntities(
    namespaceKey: CloudSyncNamespaceKey,
    values: [CloudAcceptedEntity]
  ) throws {
    guard !values.isEmpty else { return }
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let rows = CloudFullBatchRows(context: context, namespaceKey: namespaceKey)
    for value in values {
      let id = StoredCloudEntityRecord.domainKey(
        namespaceKey: namespaceKey,
        reference: value.reference
      )
      let records = try context.fetch(FetchDescriptor<StoredCloudEntityRecord>(
        predicate: #Predicate { $0.id == id }
      ))
      guard let record = records.first,
        record.identity == value.identity,
        record.shadowData == value.shadowData
      else { throw CloudFullStorageError.staleAcceptedEntity }
      let key = CloudStoredQuarantine.corruptShadowKey(
        reference: value.reference, payload: value.shadowData)
      try Self.insertQuarantineIfNeeded(
        CloudQuarantineInput(
          key: key,
          reference: value.reference,
          identity: value.identity,
          payload: value.shadowData
        ),
        rows: rows
      )
      context.delete(record)
    }
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
  }

  /// Binds exact recovery revisions and restores only their missing accepted metadata.
  /// Local content stays unchanged; existing accepted domain and identity slots always win.
  /// An unreadable revision restores nothing, so its record recovers without a base.
  package func beginCorruptCloudShadowRecovery(
    namespaceKey: CloudSyncNamespaceKey,
    candidates: [CloudCorruptShadowRecoveryCandidate]
  ) throws {
    guard !candidates.isEmpty else { return }
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let archives = try context.fetch(FetchDescriptor<StoredCloudMappingQuarantine>())
    var accepted = try context.fetch(FetchDescriptor<StoredCloudEntityRecord>())
    let candidateCounts = Dictionary(grouping: candidates, by: { $0.archive.reference }).mapValues(\.count)
    let unreadable = Set(candidates.filter { $0.accepted == nil }.map(\.archive.reference))
    let rows = CloudFullBatchRows(context: context, namespaceKey: namespaceKey.rawValue)
    for candidate in candidates {
      let value = candidate.archive
      guard value.corruptShadowMarker == .archive,
        candidate.accepted.map({
          $0.reference == value.reference && $0.identity == value.identity && $0.shadowData == value.payload
        }) ?? true,
        let archive = archives.first(where: {
          $0.id == StoredCloudMappingQuarantine.key(namespaceKey: namespaceKey.rawValue, key: value.key)
        }), Self.quarantine(archive, matches: value, namespaceKey: namespaceKey.rawValue)
      else { throw CloudFullStorageError.invalidConflictReplay }
      let domain = StoredCloudEntityRecord.domainKey(namespaceKey: namespaceKey.rawValue, reference: value.reference)
      let identity = StoredCloudEntityRecord.identityKey(namespaceKey: namespaceKey.rawValue, identity: value.identity)
      if let current = accepted.first(where: { $0.id == domain || $0.identityID == identity }) {
        guard current.id == domain, current.identityID == identity else { continue }
      } else if !unreadable.contains(value.reference) {
        // Without a current base, several archived revisions have no safe order.
        guard candidateCounts[value.reference] == 1, let base = candidate.accepted else { continue }
        let restored = StoredCloudEntityRecord(namespaceKey: namespaceKey.rawValue,
          value: base, isDeferred: false)
        context.insert(restored)
        accepted.append(restored)
      }
      try Self.insertQuarantineIfNeeded(value.corruptShadowRecoveryMarker, rows: rows)
    }
    try Self.startFullFetchInventory(namespaceKey: namespaceKey.rawValue, reset: true, context: context)
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
  }

  /// Moves each exact archive into its recovery marker in one store commit. The complete fetch
  /// behind it accepted every record it found, so a queued deletion with no accepted record has
  /// nothing left to delete. A record with another archive was left out of that fetch.
  package func resolveCorruptCloudShadows(
    namespaceKey: CloudSyncNamespaceKey,
    expected: [CloudStoredQuarantine]
  ) throws {
    guard !expected.isEmpty else { return }
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let records = try context.fetch(FetchDescriptor<StoredCloudMappingQuarantine>())
    let rows = CloudFullBatchRows(context: context, namespaceKey: namespaceKey.rawValue)
    for value in expected {
      guard value.corruptShadowMarker == .archive,
        let record = records.first(where: {
          $0.id == StoredCloudMappingQuarantine.key(namespaceKey: namespaceKey.rawValue, key: value.key)
        }),
        Self.quarantine(record, matches: value, namespaceKey: namespaceKey.rawValue),
        let attempt = records.first(where: {
          $0.id == StoredCloudMappingQuarantine.key(namespaceKey: namespaceKey.rawValue,
            key: value.corruptShadowRecoveryMarker.key)
        }), Self.quarantine(attempt, matches: value, namespaceKey: namespaceKey.rawValue)
      else { throw CloudFullStorageError.invalidConflictReplay }
      try Self.insertQuarantineIfNeeded(value.corruptShadowResolutionMarker, rows: rows)
      context.delete(record)
      context.delete(attempt)
    }
    let archived = try Self.quarantines(namespaceKey: namespaceKey.rawValue, context: context)
      .filter { $0.corruptShadowMarker == .archive && !expected.contains($0) }
    let references = Set(expected.map(\.reference)).subtracting(archived.map(\.reference))
    let accepted = Set(try context.fetch(FetchDescriptor<StoredCloudEntityRecord>()).map(\.id))
    for pending in try Self.cloudPendingDeletes(namespaceKey: namespaceKey.rawValue, context: context) {
      guard let reference = pending.value?.reference, references.contains(reference),
        !accepted.contains(StoredCloudEntityRecord.domainKey(
          namespaceKey: namespaceKey.rawValue, reference: reference))
      else { continue }
      context.delete(pending)
    }
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
  }

  private static func quarantine(
    _ record: StoredCloudMappingQuarantine,
    matches value: CloudStoredQuarantine,
    namespaceKey: String
  ) -> Bool {
    record.namespaceKey == namespaceKey
      && record.kind == value.reference.kind.rawValue
      && record.domainID == value.reference.domainID
      && record.zoneName == value.identity.zoneName
      && record.ownerName == value.identity.ownerName
      && record.recordName == value.identity.recordName
      && record.payload == value.payload
      && record.format == value.format.rawValue
  }

  package func stageCloudPendingDeletes(
    namespaceKey: CloudSyncNamespaceKey,
    values: [CloudPendingDelete]
  ) throws {
    let namespaceKey = namespaceKey.rawValue
    guard values.allSatisfy({ $0.storageVersion == 1 }) else {
      throw CloudFullStorageError.invalidBatchReplay
    }
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let current = try Self.cloudPendingDeletes(namespaceKey: namespaceKey, context: context)
    var byDomain = try Dictionary(uniqueStoredRows: current.map { ($0.id, $0) })
    var domainByIdentity = try Dictionary(uniqueStoredRows: current.map { ($0.identityID, $0.id) })
    for value in values {
      let domainKey = StoredCloudPendingDelete.domainKey(
        namespaceKey: namespaceKey,
        reference: value.reference
      )
      let identityKey = StoredCloudPendingDelete.identityKey(
        namespaceKey: namespaceKey,
        identity: value.identity
      )
      if let existing = byDomain[domainKey] {
        guard existing.identityID == identityKey else {
          throw CloudFullStorageError.invalidBatchReplay
        }
        continue
      }
      guard domainByIdentity[identityKey] == nil else {
        throw CloudFullStorageError.invalidBatchReplay
      }
      let record = StoredCloudPendingDelete(namespaceKey: namespaceKey, value: value)
      context.insert(record)
      byDomain[domainKey] = record
      domainByIdentity[identityKey] = domainKey
    }
    guard !values.isEmpty else { return }
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
  }

  package func clearCloudFullRecoveryEvents(
    namespaceKey: CloudSyncNamespaceKey,
    keys: Set<String>
  ) throws {
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    for event in try context.fetch(FetchDescriptor<StoredCloudRecoveryEvent>())
      where event.namespaceKey == namespaceKey && keys.contains(event.eventKey)
    {
      context.delete(event)
    }
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
  }

  static func cloudPendingDeletes(
    namespaceKey: String,
    context: ModelContext
  ) throws -> [StoredCloudPendingDelete] {
    let key = namespaceKey
    return try context.fetch(
      FetchDescriptor(predicate: #Predicate<StoredCloudPendingDelete> { $0.namespaceKey == key })
    )
  }

  package func setCloudEnrollment(
    namespaceKey: CloudSyncNamespaceKey,
    references: Set<CloudEntityReference>,
    localDependencies: [UUID: UUID] = [:]
  ) throws {
    let namespaceKey = namespaceKey.rawValue
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let context = try syncContext(container: container)
    let snips = references.filter { $0.kind == .snip }
    let entities = try context.fetch(FetchDescriptor<StoredCloudEntityRecord>())
      .filter { $0.namespaceKey == namespaceKey }
    var dependencies = try Dictionary(uniqueStoredRows: entities.compactMap { entity in
      entity.kind == CloudEntityKind.snip.rawValue
        ? entity.dependencyListID.map { (entity.domainID, $0) }
        : nil
    })
    dependencies.merge(localDependencies) { _, supplied in supplied }
    guard snips.allSatisfy({ snip in
      dependencies[snip.domainID].map {
        references.contains(CloudEntityReference(kind: .list, domainID: $0))
      } ?? false
    }) else { throw CloudFullStorageError.invalidEnrollment }

    let current = try context.fetch(FetchDescriptor<StoredCloudFullEnrollment>())
      .first(where: { $0.namespaceKey == namespaceKey })
    let prior = try Self.fullEnrollmentState(from: current?.referencesData)
    let data = try JSONEncoder().encode(CloudFullEnrollmentState(
      namespaceState: prior.namespaceState.approvingEnrollment(), references: references
    ))
    if let current {
      current.referencesData = data
    } else {
      context.insert(StoredCloudFullEnrollment(namespaceKey: namespaceKey, referencesData: data))
    }
    try afterMutationBeforeSave()
    try lock.check()
    try save(context)
  }

  /// Bases kept from earlier times sync was turned off. Those of `replacedNamespaceKey` are older
  /// than its accepted records, so a damaged store leaves them out: used in place of a record that
  /// can't be trusted, one would undo a later change.
  package func dormantCloudBases(
    replacedNamespaceKey: CloudSyncNamespaceKey? = nil
  ) throws -> [CloudDormantBase] {
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    let (context, damage) = try copyContext(container: container)
    return try context.fetch(FetchDescriptor<StoredCloudDormantBaseRecord>()).filter {
      damage == nil || $0.namespaceKey != replacedNamespaceKey?.rawValue
    }.map { record in
      guard let kind = CloudEntityKind(rawValue: record.kind) else {
        throw SnipLibraryError.invalidStore
      }
      return CloudDormantBase(
        namespaceKey: record.namespaceKey,
        reference: CloudEntityReference(kind: kind, domainID: record.domainID),
        identity: CloudTextStorageIdentity(
          zoneName: record.zoneName,
          ownerName: record.ownerName,
          recordName: record.recordName
        ),
        payload: record.payload
      )
    }.sorted {
      ($0.namespaceKey, $0.reference.kind.rawValue, $0.reference.domainID.uuidString)
        < ($1.namespaceKey, $1.reference.kind.rawValue, $1.reference.domainID.uuidString)
    }
  }

}
