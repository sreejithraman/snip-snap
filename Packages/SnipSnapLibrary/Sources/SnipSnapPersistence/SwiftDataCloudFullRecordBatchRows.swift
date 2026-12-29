import Foundation
import SwiftData

/// One table's rows, looked up by key while a single change is applied.
///
/// `load` reads many keys at once. A key that was not loaded is read when first asked for, so
/// missing one costs a query, not a wrong answer. Rows must be inserted and deleted here, so that
/// later lookups in the same change see it.
final class CloudBatchTable<Key: Hashable, Row: PersistentModel> {
  private static var keysPerFetch: Int { 500 }

  private let context: ModelContext
  private let key: (Row) -> Key
  private let descriptor: ([Key]) -> FetchDescriptor<Row>
  private var rowsByKey: [Key: [Row]] = [:]

  init(
    _ context: ModelContext,
    key: @escaping (Row) -> Key,
    matching descriptor: @escaping ([Key]) -> FetchDescriptor<Row>
  ) {
    self.context = context
    self.key = key
    self.descriptor = descriptor
  }

  func load(_ keys: some Sequence<Key>) throws {
    let missing = Array(Set(keys).filter { rowsByKey[$0] == nil })
    for start in stride(from: 0, to: missing.count, by: Self.keysPerFetch) {
      let group = Array(missing[start..<min(start + Self.keysPerFetch, missing.count)])
      let fetched = Dictionary(grouping: try context.fetch(descriptor(group)), by: key)
      for key in group { rowsByKey[key] = fetched[key] ?? [] }
    }
  }

  func all(_ key: Key) throws -> [Row] {
    try load(CollectionOfOne(key))
    return rowsByKey[key] ?? []
  }

  func first(_ key: Key) throws -> Row? { try all(key).first }

  func insert(_ row: Row) {
    context.insert(row)
    rowsByKey[key(row)]?.append(row)
  }

  func delete(_ row: Row) {
    forget(row)
    context.delete(row)
  }

  func deleteAll(_ key: Key) throws {
    for row in try all(key) { delete(row) }
  }

  /// Drops a row that another table of the same model deletes.
  func forget(_ row: Row) {
    rowsByKey[key(row)]?.removeAll { $0 === row }
  }
}

/// The rows that applying a batch looks up for each record. Make one per store change and let it
/// go with the change: it holds that change's `ModelContext` and unsaved rows.
final class CloudFullBatchRows {
  /// Attachment links and records for snip deletions.
  struct Attachments {
    let linksBySnip: CloudBatchTable<UUID, StoredSnipAttachmentReference>
    let linksByAttachment: CloudBatchTable<UUID, StoredSnipAttachmentReference>
    let records: CloudBatchTable<UUID, StoredAttachmentRecord>
    let publicationsBySnip: CloudBatchTable<UUID, StoredCloudAttachmentPublication>

    init(_ context: ModelContext, namespaceKey: String) {
      linksBySnip = CloudBatchTable(context, key: { $0.snipID }) { ids in
        FetchDescriptor(predicate: #Predicate<StoredSnipAttachmentReference> { ids.contains($0.snipID) })
      }
      linksByAttachment = CloudBatchTable(context, key: { $0.attachmentID }) { ids in
        FetchDescriptor(predicate: #Predicate<StoredSnipAttachmentReference> { ids.contains($0.attachmentID) })
      }
      records = CloudBatchTable(context, key: { $0.id }) { ids in
        FetchDescriptor(predicate: #Predicate<StoredAttachmentRecord> { ids.contains($0.id) })
      }
      publicationsBySnip = CloudBatchTable(context, key: { $0.snipID }) { ids in
        FetchDescriptor(predicate: #Predicate<StoredCloudAttachmentPublication> {
          $0.namespaceKey == namespaceKey && ids.contains($0.snipID)
        })
      }
    }
  }

  let context: ModelContext
  let namespaceKey: String
  let snips: CloudBatchTable<UUID, StoredSnipRecord>
  let lists: CloudBatchTable<UUID, StoredListRecord>
  let metadata: CloudBatchTable<String, StoredLibraryMetadataRecord>
  let requests: CloudBatchTable<UUID, StoredRequestRecord>
  let pins: CloudBatchTable<UUID, StoredSnipPinRecord>
  let doneDates: CloudBatchTable<UUID, StoredSnipDoneRecord>
  let conflicts: CloudBatchTable<String, StoredCloudFullConflict>
  /// By event key, which is what the rest of sync matches an event on.
  let recoveryEvents: CloudBatchTable<String, StoredCloudRecoveryEvent>
  let quarantines: CloudBatchTable<String, StoredCloudMappingQuarantine>
  let publicationsBySnip: CloudBatchTable<UUID, StoredCloudAttachmentPublication>
  private(set) var attachments: Attachments
  private var deleteConflictsByDomain: [String: [StoredCloudFullConflict]]?

  init(context: ModelContext, namespaceKey: String) {
    self.context = context
    self.namespaceKey = namespaceKey
    snips = CloudBatchTable(context, key: { $0.id }) { ids in
      FetchDescriptor(predicate: #Predicate<StoredSnipRecord> { ids.contains($0.id) })
    }
    lists = CloudBatchTable(context, key: { $0.id }) { ids in
      FetchDescriptor(predicate: #Predicate<StoredListRecord> { ids.contains($0.id) })
    }
    metadata = CloudBatchTable(context, key: { $0.id }) { ids in
      FetchDescriptor(predicate: #Predicate<StoredLibraryMetadataRecord> { ids.contains($0.id) })
    }
    requests = CloudBatchTable(context, key: { $0.id }) { ids in
      FetchDescriptor(predicate: #Predicate<StoredRequestRecord> { ids.contains($0.id) })
    }
    pins = CloudBatchTable(context, key: { $0.id }) { ids in
      FetchDescriptor(predicate: #Predicate<StoredSnipPinRecord> { ids.contains($0.id) })
    }
    doneDates = CloudBatchTable(context, key: { $0.id }) { ids in
      FetchDescriptor(predicate: #Predicate<StoredSnipDoneRecord> { ids.contains($0.id) })
    }
    conflicts = CloudBatchTable(context, key: { $0.id }) { ids in
      FetchDescriptor(predicate: #Predicate<StoredCloudFullConflict> { ids.contains($0.id) })
    }
    recoveryEvents = CloudBatchTable(context, key: { $0.eventKey }) { eventKeys in
      FetchDescriptor(predicate: #Predicate<StoredCloudRecoveryEvent> {
        $0.namespaceKey == namespaceKey && eventKeys.contains($0.eventKey)
      })
    }
    quarantines = CloudBatchTable(context, key: { $0.id }) { ids in
      FetchDescriptor(predicate: #Predicate<StoredCloudMappingQuarantine> { ids.contains($0.id) })
    }
    publicationsBySnip = CloudBatchTable(context, key: { $0.snipID }) { ids in
      FetchDescriptor(predicate: #Predicate<StoredCloudAttachmentPublication> {
        $0.namespaceKey == namespaceKey && ids.contains($0.snipID)
      })
    }
    attachments = Attachments(context, namespaceKey: namespaceKey)
  }

  /// Reads the rows that checking and applying these items will ask for.
  func load(for batch: CloudFullBatchCommit) throws {
    var snipIDs = Set(batch.graphRepairs.map(\.snipID))
    var listIDs: Set<UUID> = []
    var requestIDs: Set<UUID> = []
    var restoredSnipIDs: Set<UUID> = []
    for item in batch.items where item.localMutation != .none || item.localPrecondition != .none {
      switch item.accepted.reference.kind {
      case .snip: snipIDs.insert(item.accepted.reference.domainID)
      case .list: listIDs.insert(item.accepted.reference.domainID)
      }
      switch item.localMutation {
      case .upsertSnip(let value):
        requestIDs.insert(value.requestID)
        if item.localPrecondition == .requireMissing { restoredSnipIDs.insert(value.snipID) }
      case .recoverDeletedSnip(_, let recovered, _):
        snipIDs.insert(recovered.snipID)
        requestIDs.insert(recovered.requestID)
      case .removeListAndMoveSnips(_, let moved):
        snipIDs.formUnion(moved.map(\.snipID))
      case .none, .upsertList, .removeSnip, .removeList:
        break
      }
    }
    try snips.load(snipIDs)
    try lists.load(listIDs)
    try metadata.load(snipIDs.map { StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: $0) }
      + listIDs.map { StoredLibraryMetadataRecord.identifier(kind: .list, domainID: $0) })
    try requests.load(requestIDs)
    try pins.load(snipIDs)
    try doneDates.load(snipIDs)
    try publicationsBySnip.load(restoredSnipIDs)
    let conflictInputs = batch.items.compactMap(\.conflict)
    try conflicts.load(conflictInputs.map {
      StoredCloudFullConflict.key(namespaceKey: namespaceKey, conflictKey: $0.key)
    })
    let reviewed = conflictInputs.compactMap(\.recovery) + batch.recoveryReviews.map(\.recovery)
    let fetchIDs = batch.recoveryChanges.map(\.expected.batchID) + batch.recoveryInputs.map(\.batchID)
    try recoveryEvents.load(reviewed.map { SwiftDataSnipLibrary.recoveryEventKey($0.id) }
      + fetchIDs.map(SwiftDataSnipLibrary.fullRecoveryEventKey))
    try quarantines.load(batch.items.compactMap(\.quarantine).map {
      StoredCloudMappingQuarantine.key(namespaceKey: namespaceKey, key: $0.key)
    })
  }

  /// Attachment transitions change these tables directly, so rows read before them are dropped.
  func reloadAttachments(ofSnips snipIDs: [UUID]) throws {
    attachments = Attachments(context, namespaceKey: namespaceKey)
    try attachments.publicationsBySnip.load(snipIDs)
    try attachments.linksBySnip.load(snipIDs)
    let attachmentIDs = try snipIDs.flatMap { try attachments.linksBySnip.all($0).map(\.attachmentID) }
    try attachments.linksByAttachment.load(attachmentIDs)
    try attachments.records.load(attachmentIDs)
  }

  func setPinnedAt(_ pinnedAt: Date?, snipID: UUID) throws {
    guard let pinnedAt else { return try pins.deleteAll(snipID) }
    if let row = try pins.first(snipID) {
      row.pinnedAt = pinnedAt
    } else {
      pins.insert(StoredSnipPinRecord(id: snipID, pinnedAt: pinnedAt))
    }
  }

  func setDoneAt(_ doneAt: Date?, snipID: UUID) throws {
    guard let doneAt else { return try doneDates.deleteAll(snipID) }
    if let row = try doneDates.first(snipID) {
      row.doneAt = doneAt
    } else {
      doneDates.insert(StoredSnipDoneRecord(id: snipID, doneAt: doneAt))
    }
  }

  func insertConflict(_ row: StoredCloudFullConflict) {
    conflicts.insert(row)
    guard deleteConflictsByDomain != nil, let domainKey = deleteConflictDomain(row) else { return }
    deleteConflictsByDomain?[domainKey, default: []].append(row)
  }

  /// This namespace's delete conflicts, by the accepted record they belong to.
  func deleteConflicts() throws -> [String: [StoredCloudFullConflict]] {
    if let deleteConflictsByDomain { return deleteConflictsByDomain }
    let key = namespaceKey
    var found: [String: [StoredCloudFullConflict]] = [:]
    for row in try context.fetch(FetchDescriptor(
      predicate: #Predicate<StoredCloudFullConflict> { $0.namespaceKey == key }
    )) {
      if let domainKey = deleteConflictDomain(row) { found[domainKey, default: []].append(row) }
    }
    deleteConflictsByDomain = found
    return found
  }

  func removeDeleteConflicts(domainKey: String) throws {
    for row in try deleteConflicts()[domainKey] ?? [] { conflicts.delete(row) }
    deleteConflictsByDomain?[domainKey] = nil
  }

  private func deleteConflictDomain(_ row: StoredCloudFullConflict) -> String? {
    struct DeleteConflictMarker: Decodable { let localWasDeleted: Bool }
    guard let kind = CloudEntityKind(rawValue: row.kind) else { return nil }
    let format: CloudConflictFormat = kind == .snip ? .snipMergeV1 : .listMergeV1
    guard row.namespaceKey == namespaceKey, row.format == format.rawValue,
      (try? JSONDecoder().decode(DeleteConflictMarker.self, from: row.payload))?.localWasDeleted == true
    else { return nil }
    return StoredCloudEntityRecord.domainKey(
      namespaceKey: namespaceKey,
      reference: CloudEntityReference(kind: kind, domainID: row.domainID)
    )
  }
}
