import CryptoKit
import Foundation
import SnipSnapCore
import SnipSnapPersistence

package enum CloudFullReenableError: Error, Equatable, Sendable {
  case deferredDependencies
}

private struct DormantAcceptedBase: Codable {
  let input: CloudAcceptedEntityInput
  let attachmentIDs: [UUID]?
  let attachmentDigests: [String: Data]?

  private enum CodingKeys: String, CodingKey { case attachmentIDs, attachmentDigests }

  init(input: CloudAcceptedEntityInput, attachments: [CloudAttachmentMetadataValue]?) {
    self.input = input
    attachmentIDs = attachments?.map(\.attachmentID)
    attachmentDigests = attachments?.reduce(into: [String: Data]()) {
      $0[$1.attachmentID.uuidString] = $1.sha256
    }
  }

  init(from decoder: Decoder) throws {
    input = try CloudAcceptedEntityInput(from: decoder)
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    attachmentIDs = try fields.decodeIfPresent([UUID].self, forKey: .attachmentIDs)
    attachmentDigests = try? fields.decode([String: Data].self, forKey: .attachmentDigests)
  }

  func encode(to encoder: Encoder) throws {
    // Older builds still read the accepted entity from the top-level fields.
    try input.encode(to: encoder)
    var fields = encoder.container(keyedBy: CodingKeys.self)
    try fields.encodeIfPresent(attachmentIDs, forKey: .attachmentIDs)
    try fields.encodeIfPresent(attachmentDigests, forKey: .attachmentDigests)
  }
}

private struct ICloudSyncRecoveryPayload: Codable, Equatable {
  let storageVersion: Int
  let sourceID: UUID
  let recoveredID: UUID?
  let deletedListID: UUID?
  let recoveredList: CloudListMergeFields?

  init(
    sourceID: UUID,
    recoveredID: UUID? = nil,
    deletedListID: UUID? = nil,
    recoveredList: CloudListMergeFields? = nil
  ) {
    storageVersion = 1
    self.sourceID = sourceID
    self.recoveredID = recoveredID
    self.deletedListID = deletedListID
    self.recoveredList = recoveredList
  }
}

extension CloudFullSyncPersistence {
  package func approveModeMerge(snipIDs: Set<UUID>) async throws {
    let local = try await library.checkedSnapshot(sortedBy: .manual)
    let dependencies = Dictionary(uniqueKeysWithValues: local.snips.map { ($0.id, $0.listID) })
    guard snipIDs.isSubset(of: dependencies.keys) else {
      throw CloudNamespaceEnrollmentError.invalidSeedSelection
    }
    var references = Set(local.lists.map {
      CloudEntityReference(kind: .list, domainID: $0.id)
    })
    references.insert(CloudEntityReference(kind: .list, domainID: SnipList.inbox.id))
    references.formUnion(snipIDs.map { CloudEntityReference(kind: .snip, domainID: $0) })
    try await library.setCloudEnrollment(
      namespaceKey: namespaceKey, references: references, localDependencies: dependencies
    )
  }

  package func enrollmentEvidence() async throws -> CloudEnrollmentEvidence {
    let stored = try await library.cloudFullStorageSnapshot(namespaceKey: namespaceKey)
    let recovery = try await library.cloudFullRecoveryEvents(namespaceKey: namespaceKey)
    let retryable = recovery.filter(Self.isRetryableRecovery)
    return CloudEnrollmentEvidence(
      phase: stored.namespaceState.phase,
      hasDeferredEntities: !stored.deferredEntities.isEmpty,
      retryableEventKeys: Set(retryable.map(Self.recoveryKey)),
      needsAttention: stored.namespaceState.phase == .blocked
        || recovery.contains { !Self.isRetryableRecovery($0) }
        || !stored.conflicts.isEmpty
        || corruptShadowRecovery(in: stored).needsAttention
    )
  }

  package func acceptedSnipIDs() async throws -> Set<UUID> {
    let stored = try await library.cloudFullStorageSnapshot(namespaceKey: namespaceKey)
    return Set(stored.readyEntities.compactMap {
      $0.reference.kind == .snip ? $0.reference.domainID : nil
    })
  }

  package func dormantAcceptedBaseTransferPayload() async throws -> Data {
    let stored = try await library.cloudFullStorageSnapshot(
      namespaceKey: namespaceKey, forTurningSyncOff: true)
    let prior = try await library.dormantCloudBases(replacedNamespaceKey: namespaceKey)
    let attachmentsBySnip = try await sharedAttachmentsBySnip()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let priorBundle = try CloudDormantAcceptedBaseBundle(storedRows: prior.map {
      CloudDormantAcceptedBaseBundle.Entry(
        namespaceKey: $0.namespaceKey,
        reference: $0.reference,
        identity: $0.identity,
        payload: $0.payload
      )
    })
    let acceptedBundle = try CloudDormantAcceptedBaseBundle(storedRows:
      (stored.readyEntities + stored.deferredEntities).map { entity in
        CloudDormantAcceptedBaseBundle.Entry(
          namespaceKey: namespaceKey.rawValue,
          reference: entity.reference,
          identity: entity.identity,
          payload: try encoder.encode(DormantAcceptedBase(
            input: Self.acceptedInput(entity),
            attachments: entity.reference.kind == .snip
              ? attachmentsBySnip[entity.reference.domainID] : nil
          ))
        )
      }
    )
    return try priorBundle.merging(acceptedBundle).encoded()
  }

  private func sharedAttachmentsBySnip() async throws -> [UUID: [CloudAttachmentMetadataValue]] {
    guard let payloadZone else { return [:] }
    let shadows = try await library.acceptedAttachmentMetadataShadows(namespaceKey: namespaceKey)
    // A working publication row can already reflect a local move or byte replacement.
    let accepted = shadows.compactMap { id, data -> CloudAttachmentMetadataValue? in
      guard let shadow = try? CloudRecordShadow(data: data),
        let record = try? CloudKitRecordMapper.snapshot(shadow.record()),
        let metadata = try? CloudAttachmentRecordCodec.metadata(from: record, metadataZone: dataZone, payloadZone: payloadZone),
        metadata.attachmentID == id
      else { return nil }
      return metadata
    }
    return Dictionary(grouping: accepted.sorted { $0.attachmentID.uuidString < $1.attachmentID.uuidString }, by: \.snipID)
  }

  package func makeReenableApplyPlan(
    source: SnipLibraryTransferSnapshot,
    transitionID: UUID
  ) async throws -> CloudFullReenableApplyPlan? {
    let sourceBundle = try CloudDormantAcceptedBaseBundle.decode(source.opaqueSyncStatePayload)
    let exactEntries = sourceBundle.entries.filter { $0.namespaceKey == namespaceKey.rawValue }
    guard !exactEntries.isEmpty else { return nil }
    let allowedZones = Set(namespace.zones.map { "\($0.ownerName)|\($0.name)" })
    var bases: [CloudEntityReference: CloudAcceptedEntity] = [:]
    var sharedAttachmentIDs: [UUID: Set<UUID>] = [:]
    var sharedAttachmentDigests: [CloudEntityReference: [UUID: Data]] = [:]
    for entry in exactEntries {
      guard allowedZones.contains("\(entry.identity.ownerName)|\(entry.identity.zoneName)"),
        let base = try? JSONDecoder().decode(DormantAcceptedBase.self, from: entry.payload),
        base.input.reference == entry.reference,
        base.input.identity == entry.identity
      else { continue }
      bases[entry.reference] = Self.materializedEntity(base.input)
      if entry.reference.kind == .snip, let ids = base.attachmentIDs {
        sharedAttachmentIDs[entry.reference.domainID] = Set(ids)
        if let digests = base.attachmentDigests {
          for id in ids {
            guard let digest = digests[id.uuidString], digest.count == SHA256.Digest.byteCount else { continue }
            sharedAttachmentDigests[entry.reference, default: [:]][id] = digest
          }
        }
      }
    }
    guard !bases.isEmpty else { return nil }

    let target = try await library.transferSnapshot(revision: 0)
    let stored = try await library.cloudFullStorageSnapshot(namespaceKey: namespaceKey)
    guard stored.deferredEntities.isEmpty else {
      throw CloudFullReenableError.deferredDependencies
    }
    let accepted = try Dictionary(uniqueStoredRows: stored.readyEntities.map { ($0.reference, $0) })
    let attachmentEdits = try await resolvePeerAttachmentDeletes(
      source: source, transitionID: transitionID, bases: bases, accepted: accepted,
      sharedAttachmentDigests: sharedAttachmentDigests
    )
    var adjustedLists = source.lists
    var adjustedSnips = attachmentEdits.snips
    var replacingLists: Set<UUID> = []
    var replacingSnips: Set<UUID> = []
    var deletedLists: Set<UUID> = []
    var conflicts: [CloudConflictInput] = []
    var recoveryInputs: [CloudFullRecoveryInput] = []
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]

    for index in adjustedLists.indices.reversed() {
      let local = adjustedLists[index]
      let reference = CloudEntityReference(kind: .list, domainID: local.id)
      guard let base = bases[reference] else {
        guard let server = accepted[reference] else { continue }
        let serverFields = try Self.listFields(Self.listRecord(server))
        let localFields = Self.listFields(local, updatedAt: serverFields.updatedAt)
        adjustedLists[index] = Self.localList(serverFields)
        replacingLists.insert(local.id)
        let differing = CloudThreeWayMerge.differingFields(local: localFields, server: serverFields)
        if !differing.isEmpty {
          let payload = CloudListConflictPayload(
            fields: differing, local: localFields, server: serverFields)
          let key = CloudConflictKey.make(
            namespaceKey: namespaceKey,
            recordID: Self.recordID(server.identity),
            ancestorSystemFields: try encoder.encode(localFields),
            serverSystemFields: server.systemFields
          )
          conflicts.append(CloudConflictInput(
            key: key,
            reference: reference,
            format: .listMergeV1,
            payload: try encoder.encode(payload),
            recovery: .list(Self.recoveredList(payload, key: key))
          ))
        }
        continue
      }
      guard let server = accepted[reference], server.identity == base.identity else {
        let baseFields = try Self.listFields(Self.listRecord(base))
        let localFields = Self.listFields(local, updatedAt: baseFields.updatedAt)
        if !Self.sameListFields(baseFields, localFields) {
          recoveryInputs.append(try Self.modeRecovery(
            transitionID: transitionID,
            namespaceKey: namespaceKey.rawValue,
            sourceID: local.id,
            kind: .modeRecoveredList,
            payload: ICloudSyncRecoveryPayload(
              sourceID: local.id,
              deletedListID: local.id,
              recoveredList: localFields
            )
          ))
        }
        adjustedLists.remove(at: index)
        deletedLists.insert(local.id)
        continue
      }
      let baseFields = try Self.listFields(Self.listRecord(base))
      let serverFields = try Self.listFields(Self.listRecord(server))
      let result = try CloudThreeWayMerge.list(
        base: baseFields,
        local: Self.listFields(local, updatedAt: serverFields.updatedAt),
        server: serverFields
      )
      adjustedLists[index] = Self.localList(result.merged)
      replacingLists.insert(local.id)
      if let payload = result.conflict {
        let key = CloudConflictKey.make(
          namespaceKey: namespaceKey,
          recordID: Self.recordID(server.identity),
          ancestorSystemFields: base.systemFields,
          serverSystemFields: server.systemFields
        )
        conflicts.append(CloudConflictInput(
          key: key,
          reference: reference,
          format: .listMergeV1,
          payload: try encoder.encode(payload),
          recovery: .list(Self.recoveredList(payload, key: key))
        ))
      }
    }

    for index in adjustedSnips.indices.reversed() {
      var local = adjustedSnips[index]
      let reference = CloudEntityReference(kind: .snip, domainID: local.id)
      if deletedLists.contains(local.listID) {
        let deletedListID = local.listID
        local.listID = SnipList.inboxID
        adjustedSnips[index] = local
        recoveryInputs.append(try Self.modeRecovery(
          transitionID: transitionID,
          namespaceKey: namespaceKey.rawValue,
          sourceID: local.id,
          kind: .modeDeletedListPlacement,
          payload: ICloudSyncRecoveryPayload(sourceID: local.id, deletedListID: deletedListID)
        ))
      }
      guard let base = bases[reference] else {
        // With no base, nothing says which side changed, so a snip that differs keeps both.
        guard let server = accepted[reference] else { continue }
        let serverRecord = try Self.snipRecord(server)
        let serverFields = try Self.snipFields(serverRecord)
        let localFields = Self.snipFields(local, accepted: serverRecord)
        if !CloudThreeWayMerge.differingFields(local: localFields, server: serverFields).isEmpty {
          adjustedSnips.append(Self.recovered(
            local,
            id: SnipLibraryTransferPlanner.derivedUUID(transitionID: transitionID, sourceID: local.id),
            listID: adjustedLists.contains(where: { $0.id == local.listID })
              ? local.listID : SnipList.inbox.id
          ))
        }
        adjustedSnips[index] = Self.snip(serverFields, attachments: local.attachments)
        replacingSnips.insert(local.id)
        continue
      }
      guard let server = accepted[reference], server.identity == base.identity else {
        let baseRecord = try Self.snipRecord(base)
        let baseFields = try Self.snipFields(baseRecord)
        let localFields = Self.snipFields(local, accepted: baseRecord)
        if Self.sameSnipFields(baseFields, localFields), local.attachments.isEmpty {
          adjustedSnips.remove(at: index)
          continue
        }
        let recoveredID = SnipLibraryTransferPlanner.derivedUUID(
          transitionID: transitionID,
          sourceID: local.id
        )
        let recovered = Self.recovered(local, id: recoveredID, listID: SnipList.inbox.id)
        adjustedSnips[index] = recovered
        recoveryInputs.append(try Self.modeRecovery(
          transitionID: transitionID,
          namespaceKey: namespaceKey.rawValue,
          sourceID: local.id,
          kind: .modeRecoveredSnip,
          payload: ICloudSyncRecoveryPayload(sourceID: local.id, recoveredID: recoveredID)
        ))
        continue
      }
      let baseRecord = try Self.snipRecord(base)
      let result = try CloudThreeWayMerge.snip(
        base: try Self.snipFields(baseRecord),
        local: Self.snipFields(local, accepted: baseRecord),
        server: try Self.snipFields(Self.snipRecord(server))
      )
      adjustedSnips[index] = Self.snip(result.merged, attachments: local.attachments)
      replacingSnips.insert(local.id)
      if let payload = result.conflict {
        let key = CloudConflictKey.make(
          namespaceKey: namespaceKey,
          recordID: Self.recordID(server.identity),
          ancestorSystemFields: base.systemFields,
          serverSystemFields: server.systemFields
        )
        let recoveredID = SnipLibraryTransferPlanner.derivedUUID(
          transitionID: transitionID,
          sourceID: local.id
        )
        let recovered = Self.recovered(
          local,
          id: recoveredID,
          listID: adjustedLists.contains(where: { $0.id == local.listID })
            ? local.listID : SnipList.inbox.id
        )
        let review = RecoveredSnip(
          id: recoveredID,
          currentSnipID: local.id,
          recovered: recovered,
          conflictingFields: Set(payload.fields.map { field in
            switch field {
            case .text: .text
            case .source: .source
            case .isDone: .done
            case .placement: .placement
            }
          })
        )
        conflicts.append(CloudConflictInput(
          key: key,
          reference: reference,
          format: .snipMergeV1,
          payload: try encoder.encode(payload),
          recovery: .snip(review)
        ))
        adjustedSnips.append(recovered)
        recoveryInputs.append(try Self.modeRecovery(
          transitionID: transitionID,
          namespaceKey: namespaceKey.rawValue,
          sourceID: local.id,
          kind: .modeRecoveredSnip,
          payload: ICloudSyncRecoveryPayload(sourceID: local.id, recoveredID: recoveredID)
        ))
      }
    }

    let adjusted = SnipLibraryTransferSnapshot(
      revision: source.revision,
      snips: adjustedSnips,
      lists: adjustedLists,
      attachmentData: attachmentEdits.data,
      opaqueSyncStateDigest: source.opaqueSyncStateDigest,
      opaqueSyncStatePayload: source.opaqueSyncStatePayload,
      additionalSeenRequestIDs: source.additionalSeenRequestIDs
    )
    let transfer = try SnipLibraryTransferPlanner.plan(
      source: adjusted,
      target: target,
      transitionID: transitionID,
      replacingTargetSnipIDs: replacingSnips,
      sharedAttachmentIDsBySnip: sharedAttachmentIDs,
      replacingTargetListIDs: replacingLists,
      keepingUnavailableDownloads: true
    )
    return CloudFullReenableApplyPlan(
      namespaceKey: namespaceKey.rawValue,
      transfer: transfer,
      conflicts: conflicts,
      recoveryInputs: recoveryInputs
    )
  }

  private func resolvePeerAttachmentDeletes(
    source: SnipLibraryTransferSnapshot,
    transitionID: UUID,
    bases: [CloudEntityReference: CloudAcceptedEntity],
    accepted: [CloudEntityReference: CloudAcceptedEntity],
    sharedAttachmentDigests: [CloudEntityReference: [UUID: Data]]
  ) async throws -> (snips: [Snip], data: [UUID: Data]) {
    guard payloadZone != nil, !sharedAttachmentDigests.isEmpty else {
      return (source.snips, source.attachmentData)
    }
    let peerAttachments = try await library.acceptedAttachmentMetadataShadows(namespaceKey: namespaceKey)
    let localOwners = source.snips.reduce(into: [UUID: Set<UUID>]()) { owners, snip in
      for attachment in snip.attachments {
        owners[attachment.id, default: []].insert(snip.id)
      }
    }
    var data = source.attachmentData
    var deletedIDs: Set<UUID> = []
    var replacementIDs: [UUID: UUID] = [:]
    // A deleted snip follows its existing recovery path. Only infer attachment
    // deletions from a fully fetched collection with the original parent still present.
    for (reference, digests) in sharedAttachmentDigests where accepted[reference]?.identity == bases[reference]?.identity {
      for (id, sharedDigest) in digests where peerAttachments[id] == nil {
        guard let bytes = data.removeValue(forKey: id) else { continue }
        if localOwners[id] == [reference.domainID], Data(SHA256.hash(data: bytes)) == sharedDigest {
          deletedIDs.insert(id)
        } else {
          let newID = SnipLibraryTransferPlanner.derivedUUID(transitionID: transitionID, sourceID: id)
          replacementIDs[id] = newID
          data[newID] = bytes
        }
      }
    }
    let snips = source.snips.map { original in
      var snip = original
      snip.attachments = original.attachments.compactMap { attachment in
        guard !deletedIDs.contains(attachment.id) else { return nil }
        guard let newID = replacementIDs[attachment.id], let bytes = data[newID] else { return attachment }
        let fileName = URL(fileURLWithPath: attachment.fileName).lastPathComponent
        return SnipAttachment(
          id: newID, fileName: attachment.fileName, relativePath: "\(newID.uuidString)/\(fileName)",
          contentType: attachment.contentType, byteCount: Int64(bytes.count)
        )
      }
      return snip
    }
    return (snips, data)
  }

  package func clearRetryableEvents(_ keys: Set<String>) async throws {
    let retained = try await library.cloudFullRecoveryEvents(namespaceKey: namespaceKey)
      .filter(Self.hasFailedFetchRecords).map(Self.recoveryKey)
    try await library.clearCloudFullRecoveryEvents(namespaceKey: namespaceKey, keys: keys.subtracting(retained))
  }
  private static func recoveryKey(_ input: CloudFullRecoveryInput) -> String {
    "full-recovery-\(input.batchID.uuidString.lowercased())"
  }

  private static func isRetryableRecovery(_ input: CloudFullRecoveryInput) -> Bool {
    input.kind == .retryableFetch || input.kind == .retryableSend
  }
  private static func materializedEntity(_ input: CloudAcceptedEntityInput) -> CloudAcceptedEntity {
    CloudAcceptedEntity(
      reference: input.reference,
      identity: input.identity,
      schemaVersion: input.schemaVersion,
      acceptedData: input.acceptedData,
      presenceData: input.presenceData,
      shadowData: input.shadowData,
      systemFields: input.systemFields,
      dependencyListID: input.dependencyListID,
      isDeferred: false,
      localRevision: 0
    )
  }

  private static func snip(
    _ value: CloudSnipMergeFields,
    attachments: [SnipAttachment]
  ) -> Snip {
    let mutation = localMutation(value)
    return Snip(
      id: mutation.snipID,
      requestID: mutation.requestID,
      createdAt: mutation.createdAt,
      updatedAt: mutation.updatedAt,
      content: mutation.content,
      origin: mutation.origin,
      source: mutation.source,
      listID: mutation.listID,
      isDone: mutation.isDone,
      doneAt: mutation.doneAt,
      pinnedAt: mutation.pinnedAt,
      manualSortKey: mutation.orderKey,
      attachments: attachments
    )
  }

  private static func recovered(_ value: Snip, id: UUID, listID: UUID) -> Snip {
    Snip(
      id: id,
      requestID: SnipLibraryTransferPlanner.derivedUUID(
        transitionID: id,
        sourceID: value.requestID
      ),
      createdAt: value.createdAt,
      updatedAt: value.updatedAt,
      content: value.content,
      origin: value.origin,
      source: value.source,
      listID: listID,
      isDone: value.isDone,
      doneAt: value.doneAt,
      pinnedAt: value.pinnedAt,
      manualSortKey: value.manualSortKey,
      attachments: value.attachments
    )
  }

  private static func modeRecovery(
    transitionID: UUID,
    namespaceKey: String,
    sourceID: UUID,
    kind: CloudFullRecoveryKind,
    payload: ICloudSyncRecoveryPayload
  ) throws -> CloudFullRecoveryInput {
    let salt: UUID = switch kind {
    case .modeRecoveredSnip:
      UUID(uuidString: "11111111-1111-5111-8111-111111111111")!
    case .modeDeletedListPlacement:
      UUID(uuidString: "22222222-2222-5222-8222-222222222222")!
    case .modeRecoveredList:
      UUID(uuidString: "33333333-3333-5333-8333-333333333333")!
    default:
      UUID(uuidString: "44444444-4444-5444-8444-444444444444")!
    }
    return CloudFullRecoveryInput(
      namespaceKey: namespaceKey,
      batchID: SnipLibraryTransferPlanner.derivedUUID(
        transitionID: SnipLibraryTransferPlanner.derivedUUID(
          transitionID: transitionID,
          sourceID: salt
        ),
        sourceID: sourceID
      ),
      kind: kind,
      outboundData: Data(),
      resultData: try JSONEncoder().encode(payload)
    )
  }
}
