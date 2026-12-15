import CloudKit
import Foundation
import SnipSnapCore

/// Explicit transfers share the full-sync coordinator's stage/apply/confirm
/// sequence. Only the metadata zone participates in change tracking.
actor CloudWebRecordTransport: CloudRecordTransport {
  private struct Cursor: Codable {
    let zone: CloudZoneID
    let token: String
  }

  private let client: any CloudWebRequesting
  private let namespace: CloudSyncNamespace
  private let metadataZone: CloudZoneID
  private let gate = AsyncOperationGate()
  private let retry = CloudKitOperationRetry()
  private var session: UUID?
  private var checkpoint: CloudEngineStateEnvelope?
  private var pending: CloudPendingBatch?
  private var admission = CloudRecordOutboundAdmission.open

  init(client: any CloudWebRequesting, namespace: CloudSyncNamespace, metadataZone: CloudZoneID) {
    self.client = client
    self.namespace = namespace
    self.metadataZone = metadataZone
  }

  func start(state: CloudEngineStateEnvelope?) async throws {
    try await start(state: state, initialOutbound: nil, outboundAdmission: .open)
  }

  func start(
    state: CloudEngineStateEnvelope?, initialOutbound: CloudOutboundBatch?,
    outboundAdmission: CloudRecordOutboundAdmission
  ) async throws {
    guard session == nil else { return }
    guard namespace.zones.contains(metadataZone), namespace.zones.count <= 2 else {
      throw CloudTransportError.stateNamespaceMismatch
    }
    for zone in namespace.zones { _ = try CloudWebZone.id(zone) }
    if let state {
      guard state.namespace == namespace else { throw CloudTransportError.stateNamespaceMismatch }
      if !state.requiresInitialFetch {
        _ = try token(state)
        checkpoint = state
      }
    }
    admission = outboundAdmission
    session = UUID()
  }

  private func token(_ state: CloudEngineStateEnvelope) throws -> String {
    guard let cursor = try? JSONDecoder().decode(Cursor.self, from: state.serialization),
      cursor.zone == metadataZone, !cursor.token.isEmpty
    else { throw CloudTransportError.invalidEngineState }
    return cursor.token
  }

  func reset() async {
    session = nil
    checkpoint = nil
    pending = nil
  }

  func pendingEvent() async -> CloudRecordTransportEvent? { pending.map(CloudRecordTransportEvent.batch) }

  func confirmApplied(_ batchID: UUID) async throws {
    try await confirmApplied(batchID, outboundAdmission: admission)
  }

  func confirmApplied(_ batchID: UUID, outboundAdmission: CloudRecordOutboundAdmission) async throws {
    guard let pending else { return }
    guard pending.batch.id == batchID else { throw CloudTransportError.wrongBatchConfirmation }
    if case .fetched(let fetched) = pending.batch { checkpoint = fetched.engineState }
    self.pending = nil
    admission = outboundAdmission
  }

  func fetch(scope: CloudFetchScope) async throws -> CloudFetchedBatch {
    guard let session else { throw CloudTransportError.notStarted }
    return try await gate.withLease { try await self.fetchSerially(scope, session: session) }
  }

  private func requireCurrent(_ session: UUID) throws {
    try Task.checkCancellation()
    guard self.session == session else { throw CloudTransportError.notStarted }
  }

  private func fetchSerially(_ scope: CloudFetchScope, session: UUID) async throws -> CloudFetchedBatch {
    try requireCurrent(session)
    if case .zones(let requested) = scope,
      !requested.contains(metadataZone) || !requested.isSubset(of: namespace.zones) {
      throw CloudTransportError.stateNamespaceMismatch
    }
    if let pending {
      guard case .fetched(let batch) = pending.batch else { throw CloudTransportError.wrongBatchConfirmation }
      return batch
    }
    let batch: CloudFetchedBatch
    do {
      batch = try await retry.run(operationName: "record fetch") {
        try await self.fetchChanges(session: session)
      }
    } catch let error as CKError {
      batch = CloudFetchedBatch(id: UUID(), items: [],
        zoneEvents: [.failed(metadataZone, CloudKitRecordTransport.failure(error))],
        engineState: error.code == .changeTokenExpired ? nil : checkpoint, isInitialFetch: checkpoint == nil)
    }
    try requireCurrent(session)
    pending = CloudPendingBatch(batch: .fetched(batch), outbound: nil)
    return batch
  }

  private func fetchChanges(session: UUID) async throws -> CloudFetchedBatch {
    var cursor = try checkpoint.map(token)
    var requested: Set<String> = []
    var order: [CloudRecordID] = []
    var changes: [CloudRecordID: CloudFetchItemResult] = [:]
    repeat {
      try requireCurrent(session)
      var request: CloudWebZone.Object = ["zoneID": try CloudWebZone.id(metadataZone)]
      if let cursor {
        guard requested.insert(cursor).inserted else { throw CloudTransportError.invalidEngineState }
        request["syncToken"] = cursor
      }
      let data = try await client.request(.changes, body: CloudWebZone.encode(["zones": [request]]))
      try requireCurrent(session)
      let page = try CloudWebZone.single(data, key: "zones")
      try CloudWebZone.validate(page["zoneID"], in: metadataZone, account: namespace.accountLineage)
      try CloudWebZone.checkError(page)
      guard let rows = page["records"] as? [CloudWebZone.Object],
        let next = page["syncToken"] as? String, !next.isEmpty
      else { throw CloudTransportError.invalidRecord }
      for row in rows {
        let id = try CloudWebRecord.id(row, zone: metadataZone, account: namespace.accountLineage)
        let change: CloudFetchItemResult
        do {
          try CloudWebZone.checkError(row)
          if try row["deleted"].map(CloudWebZone.bool) == true {
            change = .deleted(id)
          } else if let type = row["recordType"] as? String, CloudWebZone.validName(type),
                    CloudWebRecord.routingKeys(for: type) == nil {
            // A newer client may own other record types. Never construct a
            // CKRecord for one or apply an earlier version of the same ID.
            if changes.removeValue(forKey: id) != nil { order.removeAll { $0 == id } }
            continue
          } else {
            change = .record(try snapshot(row, id: id))
          }
        } catch CloudTransportError.invalidRecord {
          change = .failed(id, .invalidRecord)
        } catch let error as CKError {
          if CloudWebZone.stopsTransfer(error) { throw error }
          change = .failed(id, CloudKitRecordTransport.failure(error))
        }
        if changes[id] == nil { order.append(id) }
        changes[id] = change
      }
      cursor = next
      if try !CloudWebZone.bool(page["moreComing"]) { break }
    } while true
    guard let cursor else { throw CloudTransportError.invalidEngineState }
    let state = CloudEngineStateEnvelope(namespace: namespace,
      serialization: try JSONEncoder().encode(Cursor(zone: metadataZone, token: cursor)))
    let failed = changes.values.contains { if case .failed = $0 { true } else { false } }
    return CloudFetchedBatch(id: UUID(), items: order.compactMap { changes[$0] },
      zoneEvents: [.fetched(metadataZone)], engineState: failed ? checkpoint : state,
      isInitialFetch: checkpoint == nil)
  }

  func send(_ batch: CloudOutboundBatch) async throws -> CloudSentBatch {
    guard let session else { throw CloudTransportError.notStarted }
    return try await gate.withLease { try await self.sendSerially(batch, session: session) }
  }

  private func validate(_ id: CloudRecordID, type: String? = nil) throws {
    guard CloudWebZone.validName(id.name), namespace.zones.contains(id.zone),
      namespace.zones.contains(metadataZone), namespace.zones.count <= 2 else {
      throw CloudTransportError.stateNamespaceMismatch
    }
    if let type {
      guard type != CloudCollectionControlCodec.recordType else { throw CloudTransportError.invalidRecord }
      let payload = type == CloudWebAsset.type
      guard (id.zone != metadataZone) == payload else { throw CloudTransportError.stateNamespaceMismatch }
    }
  }

  private func snapshot(
    _ row: CloudWebZone.Object, id: CloudRecordID, fields: Set<String>? = nil
  ) throws -> CloudRecordSnapshot {
    try validate(id, type: row["recordType"] as? String)
    let snapshot = try CloudWebRecord.snapshot(row, id: id, desiredFields: fields)
    if snapshot.completeness == .full {
      try validatePayloadZone(type: snapshot.recordType, fields: snapshot.encryptedFields)
    }
    return snapshot
  }

  private func validatePayloadZone(type: String, fields: [String: CloudFieldValue]) throws {
    guard type == CloudAttachmentRecordCodec.metadataRecordType else { return }
    guard let payloadZone = namespace.zones.first(where: { $0 != metadataZone }),
      fields["payloadZoneName"] == .string(payloadZone.name),
      fields["payloadOwnerName"] == .string(payloadZone.ownerName)
    else { throw CloudTransportError.stateNamespaceMismatch }
  }

  private func lookup(_ id: CloudRecordID, fields: Set<String>? = nil) async throws -> CloudRecordSnapshot? {
    try validate(id)
    do {
      let data = try await client.request(.lookupRecords, body: CloudWebRecord.lookup(id, fields: fields))
      let row = try CloudWebRecord.result(data, for: id, account: namespace.accountLineage)
      if try row["deleted"].map(CloudWebZone.bool) == true { return nil }
      return try snapshot(row, id: id, fields: fields)
    } catch let error as CKError where error.code == .unknownItem { return nil }
  }

  func fetchRecord(_ id: CloudRecordID, fields: Set<String>) async throws -> CloudRecordSnapshot? {
    try await retry.run(operationName: "record lookup") { try await self.lookup(id, fields: fields) }
  }

  func fetchAsset(
    _ id: CloudRecordID, field: String, destination: CloudAssetDestination
  ) async throws -> CloudAssetReceipt? {
    try validate(id, type: CloudWebAsset.type)
    guard field == CloudWebAsset.field else { throw CloudRecordError.missingAsset }
    return try await retry.run(operationName: "attachment fetch") { [client, namespace] in
      try await CloudWebAsset.download(id, client: client, account: namespace.accountLineage, destination: destination)
    }
  }

  private func sendSerially(_ batch: CloudOutboundBatch, session: UUID) async throws -> CloudSentBatch {
    try requireCurrent(session)
    if let pending {
      guard case .sent(let sent) = pending.batch, pending.outbound == batch else {
        throw CloudTransportError.wrongBatchConfirmation
      }
      return sent
    }
    let ids = Set(batch.operations.map(\.id))
    guard ids.count == batch.operations.count else { throw CloudTransportError.invalidRecord }
    guard batch.zonesToSave.isSubset(of: namespace.zones) else { throw CloudTransportError.stateNamespaceMismatch }
    for operation in batch.operations {
      switch operation {
      case .save(let draft):
        try validate(draft.id, type: draft.recordType)
        try validatePayloadZone(type: draft.recordType, fields: draft.encryptedFields)
      case .delete(let id, let base): try validate(id, type: base?.record().recordType)
      }
    }
    guard !admission.blocksAll, admission.blockedRecordIDs.isDisjoint(with: ids),
      ids.isEmpty || checkpoint != nil else { throw CloudTransportError.sendFailed }

    var events: [CloudDatabaseEvent] = []
    for zone in batch.zonesToSave.sorted(by: { $0.name < $1.name }) {
      try await retry.run(operationName: "record create zone") { [client, namespace] in
        try await self.requireCurrent(session)
        try await CloudWebZone.modify(zone, create: true, client: client, account: namespace.accountLineage)
      }
      events.append(.zoneSaved(zone))
    }
    var items: [CloudSendItemResult] = []
    var sessionFailure: CloudOperationFailure?
    for operation in batch.operations {
      try requireCurrent(session)
      if let sessionFailure {
        items.append(.failed(operation.id, sessionFailure))
        continue
      }
      do {
        let item = try await retry.run(operationName: "record send") {
          try await self.modify(operation, session: session)
        }
        items.append(item)
      } catch let error as CKError {
        let failure = CloudKitRecordTransport.failure(error)
        items.append(.failed(operation.id, failure))
        if CloudWebZone.stopsTransfer(error) { sessionFailure = failure }
      } catch CloudTransportError.invalidRecord, is CloudRecordError {
        items.append(.failed(operation.id, .invalidRecord))
      }
    }
    try requireCurrent(session)
    let sent = CloudSentBatch(id: UUID(), items: items, databaseEvents: events, engineState: checkpoint)
    pending = CloudPendingBatch(batch: .sent(sent), outbound: batch)
    return sent
  }

  private func modify(_ operation: CloudOutboundOperation, session: UUID) async throws -> CloudSendItemResult {
    try requireCurrent(session)
    // A cleanup may be queued without an accepted payload. Rebase on a
    // verified server copy before allowing any deletion.
    if case .delete(let id, nil) = operation { return try await conflict(id) }
    let body: Data
    if case .save(let draft) = operation, draft.recordType == CloudWebAsset.type || !draft.assetFields.isEmpty {
      body = try await CloudWebAsset.upload(draft, client: client, account: namespace.accountLineage) {
        try await self.requireCurrent(session)
      }
    } else {
      body = try CloudWebRecord.modification(operation)
    }
    try requireCurrent(session)
    let row: CloudWebZone.Object
    do {
      let reply = try await client.request(.modifyRecords, body: body)
      row = try CloudWebRecord.result(reply, for: operation.id, account: namespace.accountLineage)
    } catch let error as CKError where error.code == .unknownItem {
      return .unknownItem(operation.id)
    } catch let error as CKError where error.code == .serverRecordChanged {
      try requireCurrent(session)
      return try await conflict(operation.id)
    }
    let deleted = try row["deleted"].map(CloudWebZone.bool) == true
    switch operation {
    case .delete(let id, _) where deleted: return .deleted(id)
    case .save(let draft) where !deleted && row["recordType"] as? String == draft.recordType:
      return .saved(try snapshot(row, id: draft.id))
    default: throw CloudTransportError.invalidRecord
    }
  }

  private func conflict(_ id: CloudRecordID) async throws -> CloudSendItemResult {
    guard let current = try await lookup(id) else { return .unknownItem(id) }
    return .conflict(id, server: current)
  }
}
