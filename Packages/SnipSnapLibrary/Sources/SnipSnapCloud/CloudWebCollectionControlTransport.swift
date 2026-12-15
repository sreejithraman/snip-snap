import CloudKit
import Foundation

struct CloudWebCollectionControlTransport: CloudCollectionControlTransport {
  let client: any CloudWebRequesting
  let controlID: CloudRecordID
  let account: String
  // A disposable test collection cannot follow a control record to real data.
  var fixedDescriptor: CloudCollectionDescriptor?
  private let retry = CloudKitOperationRetry()

  func fetchControl() async throws -> CloudCollectionControlRecord? {
    do {
      return try await retry.run(operationName: "control fetch") {
        try decode(await client.request(.lookupRecords, body: CloudWebRecord.lookup(controlID)))
      }
    } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
      return nil
    }
  }

  func saveControl(
    _ descriptor: CloudCollectionDescriptor, replacing version: Data?
  ) async throws -> CloudCollectionControlSaveResult {
    try validate(descriptor)
    let record = try CloudCollectionControlCodec.record(descriptor, id: controlID, replacing: version)
    let mapped = try CloudKitRecordMapper.snapshot(record)
    let draft = CloudRecordDraft(id: controlID, recordType: mapped.recordType,
      schemaVersion: mapped.schemaVersion, routingFields: mapped.routingFields,
      encryptedFields: [:], base: try version.map(CloudRecordShadow.init(data:)))
    let body = try CloudWebRecord.modification(.save(draft))
    do {
      let saved = try await retry.run(operationName: "control save") {
        try decode(await client.request(.modifyRecords, body: body))
      }
      guard saved.descriptor == descriptor else { throw CloudCollectionError.invalidDescriptor }
      return .accepted(saved)
    } catch let error as CKError where error.code == .serverRecordChanged {
      guard let current = try await fetchControl() else { throw error }
      return .conflict(current)
    }
  }

  private func decode(_ data: Data) throws -> CloudCollectionControlRecord {
    let row = try CloudWebRecord.result(data, for: controlID, account: account)
    let snapshot = try CloudWebRecord.snapshot(row, id: controlID)
    let decoded = try CloudCollectionControlCodec.decode(snapshot.shadow.record(), expectedID: controlID)
    try validate(decoded.descriptor)
    return CloudCollectionControlRecord(descriptor: decoded.descriptor, version: snapshot.shadow.data)
  }

  private func validate(_ descriptor: CloudCollectionDescriptor) throws {
    if let fixedDescriptor, descriptor != fixedDescriptor { throw CloudCollectionError.invalidDescriptor }
    guard CloudWebZone.validName(controlID.name) else { throw CloudCollectionError.invalidDescriptor }
    _ = try CloudWebZone.id(controlID.zone)
    try descriptor.validate(ownerName: CKCurrentUserDefaultName, reservedZones: [controlID.zone])
    for zone in descriptor.zones { _ = try CloudWebZone.id(zone) }
  }

  func createZones(_ zones: Set<CloudZoneID>) async throws {
    try await modify(zones.union([controlID.zone]), create: true)
  }

  func deleteZones(_ zones: Set<CloudZoneID>) async throws {
    guard !zones.contains(controlID.zone) else { throw CloudCollectionError.invalidDescriptor }
    try await modify(zones, create: false)
  }

  private func modify(_ zones: Set<CloudZoneID>, create: Bool) async throws {
    if let fixedDescriptor, !zones.isSubset(of: fixedDescriptor.zones.union([controlID.zone])) {
      throw CloudCollectionError.invalidDescriptor
    }
    for zone in zones { _ = try CloudWebZone.id(zone) }
    for zone in zones.sorted(by: { $0.name < $1.name }) {
      try await retry.run(operationName: create ? "control create zones" : "control delete zones") {
        try await CloudWebZone.modify(zone, create: create, client: client, account: account)
      }
    }
  }
}
