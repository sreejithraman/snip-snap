import Foundation
import SnipSnapCore
import SwiftData

@testable import SnipSnapPersistence

/// Throwaway: the load and save from PR #554, unchanged.
enum LegacyStore {
  struct LoadedStore {
    let state: SnipLibraryState
    let snips: [StoredSnipRecord]
    let lists: [StoredListRecord]
    let attachments: [StoredAttachmentRecord]
    let references: [StoredSnipAttachmentReference]
    let requests: [StoredRequestRecord]
    let metadata: [StoredLibraryMetadataRecord]

    var isEmpty: Bool {
      snips.isEmpty && lists.isEmpty && attachments.isEmpty && references.isEmpty
        && requests.isEmpty && metadata.isEmpty
    }
  }

  static func load(
    context: ModelContext,
    seenRequestIDs: Set<UUID>
  ) throws -> LoadedStore {
    let storedSnips = try context.fetch(FetchDescriptor<StoredSnipRecord>())
    let storedLists = try context.fetch(FetchDescriptor<StoredListRecord>())
    let storedAttachments = try context.fetch(FetchDescriptor<StoredAttachmentRecord>())
    let storedReferences = try context.fetch(FetchDescriptor<StoredSnipAttachmentReference>())
    let storedRequests = try context.fetch(FetchDescriptor<StoredRequestRecord>())
    let storedMetadata = try context.fetch(FetchDescriptor<StoredLibraryMetadataRecord>())
    let pinsByID = Dictionary(uniqueKeysWithValues:
      try context.fetch(FetchDescriptor<StoredSnipPinRecord>()).map { ($0.id, $0.pinnedAt) })
    let doneDatesByID = Dictionary(uniqueKeysWithValues:
      try context.fetch(FetchDescriptor<StoredSnipDoneRecord>()).map { ($0.id, $0.doneAt) })
    let metadataByID = Dictionary(uniqueKeysWithValues: storedMetadata.map { ($0.id, $0) })
    let attachmentsByID = Dictionary(uniqueKeysWithValues: storedAttachments.map { ($0.id, $0) })
    let referencesBySnip = Dictionary(grouping: storedReferences, by: \.snipID)
    let snips = try storedSnips.map { record -> Snip in
      guard let origin = SnipOrigin(rawValue: record.origin) else {
        throw SnipLibraryError.invalidStore
      }
      return Snip(
        id: record.id,
        requestID: record.requestID,
        createdAt: record.createdAt,
        updatedAt: record.updatedAt,
        content: record.content,
        origin: origin,
        source: record.persistedSource.decoded(origin: origin),
        listID: record.listID,
        isDone: record.isDone,
        doneAt: doneDatesByID[record.id],
        pinnedAt: pinsByID[record.id],
        manualPosition: record.manualPosition,
        manualSortKey: try metadataByID[
          StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: record.id)
        ].map { try SnipOrderKey(data: $0.orderKeyData) },
        attachments: try (referencesBySnip[record.id] ?? []).sorted { $0.position < $1.position }
          .map { reference in
            guard let attachment = attachmentsByID[reference.attachmentID] else {
              throw SnipLibraryError.invalidStore
            }
            return SnipAttachment(
              id: attachment.id,
              fileName: attachment.fileName,
              relativePath: attachment.relativePath,
              contentType: attachment.contentType,
              byteCount: attachment.byteCount
            )
          }
      )
    }
    let lists = try storedLists.map { record in
      let metadata = metadataByID[
        StoredLibraryMetadataRecord.identifier(kind: .list, domainID: record.id)
      ]
      return SnipList(
        id: record.id,
        desiredName: metadata?.desiredName ?? record.name,
        resolvedName: record.name,
        systemImage: record.systemImage,
        color: record.color,
        sortKey: try metadata.map { try SnipOrderKey(data: $0.orderKeyData) }
          ?? .legacy(Int64(record.position))
      )
    }
    return LoadedStore(
      state: SnipLibraryState(
        snips: snips,
        lists: lists,
        seenRequestIDs: seenRequestIDs
          .union(storedRequests.map(\.id))
          .union(snips.map(\.requestID))
      ),
      snips: storedSnips,
      lists: storedLists,
      attachments: storedAttachments,
      references: storedReferences,
      requests: storedRequests,
      metadata: storedMetadata
    )
  }

  static func applyChanges(
    from loaded: LoadedStore,
    to state: SnipLibraryState,
    context: ModelContext
  ) throws {
    let storedRequestIDs = Set(loaded.requests.map(\.id))
    for id in state.seenRequestIDs.subtracting(storedRequestIDs) {
      context.insert(StoredRequestRecord(id: id))
    }

    let oldSnips = Dictionary(uniqueKeysWithValues: loaded.state.snips.map { ($0.id, $0) })
    let newSnips = Dictionary(uniqueKeysWithValues: state.snips.map { ($0.id, $0) })
    let snipRecords = Dictionary(uniqueKeysWithValues: loaded.snips.map { ($0.id, $0) })
    for id in Set(oldSnips.keys).subtracting(newSnips.keys) {
      if let record = snipRecords[id] { context.delete(record) }
      try context.setSnipPinnedAt(nil, id: id)
      try context.setSnipDoneAt(nil, id: id)
    }
    for (id, snip) in newSnips where oldSnips[id] != snip {
      try context.setSnipPinnedAt(snip.pinnedAt, id: id)
      if oldSnips[id]?.doneAt != snip.doneAt { try context.setSnipDoneAt(snip.doneAt, id: id) }
      if let record = snipRecords[id] {
        record.update(from: snip)
      } else {
        context.insert(StoredSnipRecord(snip))
      }
    }

    let oldLists = Dictionary(uniqueKeysWithValues: loaded.state.lists.map { ($0.id, $0) })
    let newLists = Dictionary(uniqueKeysWithValues: state.lists.map { ($0.id, $0) })
    let listRecords = Dictionary(uniqueKeysWithValues: loaded.lists.map { ($0.id, $0) })
    for id in Set(oldLists.keys).subtracting(newLists.keys) {
      if let record = listRecords[id] { context.delete(record) }
    }
    for (id, list) in newLists where oldLists[id] != list {
      if let record = listRecords[id] {
        record.update(from: list)
      } else {
        context.insert(StoredListRecord(list))
      }
    }

    let metadataRecords = Dictionary(uniqueKeysWithValues: loaded.metadata.map { ($0.id, $0) })
    let liveMetadataIDs = Set(
      state.snips.map {
        StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: $0.id)
      } + state.lists.map {
        StoredLibraryMetadataRecord.identifier(kind: .list, domainID: $0.id)
      }
    )
    for record in loaded.metadata where !liveMetadataIDs.contains(record.id) {
      context.delete(record)
    }
    for snip in state.snips {
      let id = StoredLibraryMetadataRecord.identifier(kind: .snip, domainID: snip.id)
      if let record = metadataRecords[id] {
        record.update(orderKey: snip.manualSortKey)
      } else {
        context.insert(
          StoredLibraryMetadataRecord(
            kind: .snip,
            domainID: snip.id,
            orderKey: snip.manualSortKey
          )
        )
      }
    }
    for list in state.lists {
      let id = StoredLibraryMetadataRecord.identifier(kind: .list, domainID: list.id)
      if let record = metadataRecords[id] {
        record.update(orderKey: list.sortKey, desiredName: list.desiredName)
      } else {
        context.insert(
          StoredLibraryMetadataRecord(
            kind: .list,
            domainID: list.id,
            orderKey: list.sortKey,
            desiredName: list.desiredName
          )
        )
      }
    }

    let oldAttachments = attachmentMap(loaded.state.snips)
    let newAttachments = attachmentMap(state.snips)
    let attachmentRecords = Dictionary(uniqueKeysWithValues: loaded.attachments.map { ($0.id, $0) })
    for id in Set(oldAttachments.keys).subtracting(newAttachments.keys) {
      if let record = attachmentRecords[id] { context.delete(record) }
    }
    for (id, attachment) in newAttachments where oldAttachments[id] != attachment {
      if let record = attachmentRecords[id] {
        record.update(from: attachment)
      } else {
        context.insert(StoredAttachmentRecord(attachment))
      }
    }

    let oldReferences = referenceMap(loaded.state.snips)
    let newReferences = referenceMap(state.snips)
    let referenceRecords = Dictionary(uniqueKeysWithValues: loaded.references.map { ($0.id, $0) })
    for id in Set(oldReferences.keys).subtracting(newReferences.keys) {
      if let record = referenceRecords[id] { context.delete(record) }
    }
    for (id, value) in newReferences where oldReferences[id] != value {
      if let record = referenceRecords[id] {
        record.update(position: value.position)
      } else {
        context.insert(
          StoredSnipAttachmentReference(
            snipID: value.snipID,
            attachmentID: value.attachmentID,
            position: value.position
          ))
      }
    }
  }

  private struct AttachmentReferenceValue: Equatable {
    let snipID: UUID
    let attachmentID: UUID
    let position: Int
  }

  private static func attachmentMap(_ snips: [Snip]) -> [UUID: SnipAttachment] {
    Dictionary(
      snips.flatMap(\.attachments).map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  private static func referenceMap(_ snips: [Snip]) -> [String: AttachmentReferenceValue] {
    Dictionary(
      uniqueKeysWithValues: snips.flatMap { snip in
        snip.attachments.enumerated().map { position, attachment in
          let value = AttachmentReferenceValue(
            snipID: snip.id,
            attachmentID: attachment.id,
            position: position
          )
          return (
            StoredSnipAttachmentReference.identifier(
              snipID: snip.id,
              attachmentID: attachment.id
            ), value
          )
        }
      })
  }
}
