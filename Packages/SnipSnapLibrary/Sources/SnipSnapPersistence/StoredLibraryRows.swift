import Foundation
import SnipSnapCore
import SwiftData

/// The stored library as plain values, with no SwiftData objects behind them.
struct StoredLibraryRows {
  struct SnipRow {
    let id: UUID
    let requestID: UUID
    let createdAt: Date
    let updatedAt: Date
    let content: String
    let origin: String
    let source: StoredSnipRecord.PersistedSource
    let listID: UUID
    let isDone: Bool
    let manualPosition: Int64
  }

  struct ListRow {
    let id: UUID
    let name: String
    let systemImage: String
    let colorPresetID: String?
    let position: Int
  }

  struct ReferenceRow {
    let id: String
    let snipID: UUID
    let attachmentID: UUID
    let position: Int
  }

  struct MetadataRow {
    let orderKeyData: Data
    let desiredName: String?
  }

  let snips: [SnipRow]
  let lists: [ListRow]
  let attachments: [SnipAttachment]
  let references: [ReferenceRow]
  let requestIDs: Set<UUID>
  let metadata: [String: MetadataRow]
  let pinnedAt: [UUID: Date]
  let doneAt: [UUID: Date]

  /// Every read makes its rows here, so a store that holds the same row twice is refused before
  /// anything uses its contents, changes it or removes a file.
  init(
    snips: [SnipRow],
    lists: [ListRow],
    attachments: [SnipAttachment],
    references: [ReferenceRow],
    requestIDs: [UUID],
    metadata: [(String, MetadataRow)],
    pinnedAt: [(UUID, Date)],
    doneAt: [(UUID, Date)]
  ) throws {
    try Self.requireUnique(snips.map(\.id))
    try Self.requireUnique(lists.map(\.id))
    try Self.requireUnique(attachments.map(\.id))
    try Self.requireUnique(references.map(\.id))
    // One attachment linked twice to a snip is the same link, whatever its stored ID says.
    try Self.requireUnique(references.map { [$0.snipID, $0.attachmentID] })
    self.snips = snips
    self.lists = lists
    self.attachments = attachments
    self.references = references
    self.requestIDs = try Self.requireUnique(requestIDs)
    self.metadata = try Dictionary(uniqueStoredRows: metadata)
    self.pinnedAt = try Dictionary(uniqueStoredRows: pinnedAt)
    self.doneAt = try Dictionary(uniqueStoredRows: doneAt)
  }

  @discardableResult
  private static func requireUnique<Key: Hashable>(_ keys: [Key]) throws -> Set<Key> {
    let unique = Set(keys)
    guard unique.count == keys.count else { throw SnipLibraryError.invalidStore }
    return unique
  }

  var isEmpty: Bool {
    snips.isEmpty && lists.isEmpty && attachments.isEmpty && references.isEmpty
      && requestIDs.isEmpty && metadata.isEmpty
  }

  func state(seenRequestIDs: Set<UUID>) throws -> SnipLibraryState {
    let attachmentsByID = try Dictionary(uniqueStoredRows: attachments.map { ($0.id, $0) })
    let referencesBySnip = Dictionary(grouping: references, by: \.snipID)
    let builtSnips = try snips.map { row -> Snip in
      guard let origin = SnipOrigin(rawValue: row.origin) else {
        throw SnipLibraryError.invalidStore
      }
      return Snip(
        id: row.id,
        requestID: row.requestID,
        createdAt: row.createdAt,
        updatedAt: row.updatedAt,
        content: row.content,
        origin: origin,
        source: row.source.decoded(origin: origin),
        listID: row.listID,
        isDone: row.isDone,
        doneAt: doneAt[row.id],
        pinnedAt: pinnedAt[row.id],
        manualPosition: row.manualPosition,
        manualSortKey: try metadata[
          StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: row.id)
        ].map { try SnipOrderKey(data: $0.orderKeyData) },
        attachments: try (referencesBySnip[row.id] ?? []).sorted { $0.position < $1.position }
          .map { reference in
            guard let attachment = attachmentsByID[reference.attachmentID] else {
              throw SnipLibraryError.invalidStore
            }
            return attachment
          }
      )
    }
    let builtLists = try lists.map { row in
      let extra = metadata[
        StoredLibraryMetadataRecord.identifier(kind: .list, domainID: row.id)
      ]
      return SnipList(
        id: row.id,
        desiredName: extra?.desiredName ?? row.name,
        resolvedName: row.name,
        systemImage: row.systemImage,
        color: row.colorPresetID.flatMap(SnipListColorPreset.init(rawValue:)),
        sortKey: try extra.map { try SnipOrderKey(data: $0.orderKeyData) }
          ?? .legacy(Int64(row.position))
      )
    }
    return SnipLibraryState(
      snips: builtSnips,
      lists: builtLists,
      seenRequestIDs: seenRequestIDs.union(requestIDs).union(builtSnips.map(\.requestID))
    )
  }
}

extension StoredLibraryRows {
  /// Reads through `context`, so changes it has not saved are included.
  init(context: ModelContext) throws {
    let snips = try context.fetch(FetchDescriptor<StoredSnipRecord>()).map { record in
      SnipRow(
        id: record.id,
        requestID: record.requestID,
        createdAt: record.createdAt,
        updatedAt: record.updatedAt,
        content: record.content,
        origin: record.origin,
        source: record.persistedSource,
        listID: record.listID,
        isDone: record.isDone,
        manualPosition: record.manualPosition
      )
    }
    let lists = try context.fetch(FetchDescriptor<StoredListRecord>()).map { record in
      ListRow(
        id: record.id,
        name: record.name,
        systemImage: record.systemImage,
        colorPresetID: record.colorPresetID,
        position: record.position
      )
    }
    let attachments = try context.fetch(FetchDescriptor<StoredAttachmentRecord>()).map { record in
      SnipAttachment(
        id: record.id,
        fileName: record.fileName,
        relativePath: record.relativePath,
        contentType: record.contentType,
        byteCount: record.byteCount
      )
    }
    let references = try context.fetch(FetchDescriptor<StoredSnipAttachmentReference>()).map {
      ReferenceRow(
        id: $0.id, snipID: $0.snipID, attachmentID: $0.attachmentID, position: $0.position
      )
    }
    let requestIDs = try context.fetch(FetchDescriptor<StoredRequestRecord>()).map(\.id)
    let metadata = try context.fetch(FetchDescriptor<StoredLibraryMetadataRecord>()).map {
      ($0.id, MetadataRow(orderKeyData: $0.orderKeyData, desiredName: $0.desiredName))
    }
    let pinnedAt = try context.fetch(FetchDescriptor<StoredSnipPinRecord>())
      .map { ($0.id, $0.pinnedAt) }
    let doneAt = try context.fetch(FetchDescriptor<StoredSnipDoneRecord>())
      .map { ($0.id, $0.doneAt) }
    try self.init(
      snips: snips, lists: lists, attachments: attachments, references: references,
      requestIDs: requestIDs, metadata: metadata, pinnedAt: pinnedAt, doneAt: doneAt
    )
  }
}

extension Dictionary {
  /// A store that holds the same key twice is damaged.
  init(uniqueStoredRows rows: some Sequence<(Key, Value)>) throws {
    self.init()
    reserveCapacity(rows.underestimatedCount)
    for (key, value) in rows {
      guard updateValue(value, forKey: key) == nil else { throw SnipLibraryError.invalidStore }
    }
  }
}

extension ModelContext {
  /// The stored records with these keys, for changing or deleting. Keys with no record are left out.
  func records<Record: PersistentModel, Key: Hashable>(
    _ type: Record.Type,
    _ keys: Set<Key>,
    key: (Record) -> Key,
    matching predicate: ([Key]) -> Predicate<Record>
  ) throws -> [Key: Record] {
    let keysPerFetch = 500
    let keys = Array(keys)
    var found: [(Key, Record)] = []
    for start in stride(from: 0, to: keys.count, by: keysPerFetch) {
      let group = Array(keys[start..<min(start + keysPerFetch, keys.count)])
      found += try fetch(FetchDescriptor(predicate: predicate(group))).map { (key($0), $0) }
    }
    return try Dictionary(uniqueStoredRows: found)
  }
}
