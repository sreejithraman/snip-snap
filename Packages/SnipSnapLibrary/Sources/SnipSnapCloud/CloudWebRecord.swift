import CloudKit
import Foundation

enum CloudWebRecord {
  typealias Object = CloudWebZone.Object

  static func lookup(_ id: CloudRecordID, fields: Set<String>? = nil) throws -> Data {
    var request: Object = ["zoneID": try CloudWebZone.id(id.zone), "records": [["recordName": id.name]]]
    if let fields { request["desiredKeys"] = fields.sorted() }
    return try CloudWebZone.encode(request)
  }

  private static func routingKeys(for type: String) throws -> Set<String> {
    switch type {
    case "Snip": ["schemaVersion", "snipID"]
    case "List": ["schemaVersion", "listID"]
    case CloudAttachmentRecordCodec.metadataRecordType, CloudWebAsset.type: ["schemaVersion"]
    case CloudCollectionControlCodec.recordType:
      ["schemaVersion", "generation", "metadataZoneName", "metadataZoneOwner", "payloadZoneName", "payloadZoneOwner"]
    default: throw CloudTransportError.invalidRecord
    }
  }

  // CloudKit can omit field types. In particular a base64 string cannot
  // otherwise be distinguished from user text. Fields this client doesn't
  // understand stay on the server unchanged through partial updates.
  private static func fieldType(_ key: String) -> String? {
    switch key {
    case "schemaVersion", "sourceState", "isDone", "position", "byteCount": "INT64"
    case "createdAt", "updatedAt", "sourceValue", "pinnedAt", "doneAt", "orderKey",
      "color", "colorPreset", "sha256": "BYTES"
    case "snipID", "listID", "requestID", "origin", "text", "desiredName", "systemImage",
      "attachmentID", "fileName", "contentType", "payloadZoneName", "payloadOwnerName",
      "payloadRecordName", "generation", "metadataZoneName", "metadataZoneOwner", "payloadZoneOwner": "STRING"
    default: nil
    }
  }

  static func id(_ row: Object, zone: CloudZoneID, account: String) throws -> CloudRecordID {
    if let returnedZone = row["zoneID"] { try CloudWebZone.validate(returnedZone, in: zone, account: account) }
    guard let name = row["recordName"] as? String, CloudWebZone.validName(name) else {
      throw CloudTransportError.invalidRecord
    }
    return CloudRecordID(zone: zone, name: name)
  }

  static func snapshot(
    _ row: Object, id: CloudRecordID, desiredFields: Set<String>? = nil
  ) throws -> CloudRecordSnapshot {
    guard let type = row["recordType"] as? String,
      let tag = row["recordChangeTag"] as? String, !tag.isEmpty,
      let fields = row["fields"] as? [String: Object]
    else { throw CloudTransportError.invalidRecord }
    var routing: [String: CloudFieldValue] = [:]
    var encrypted: [String: CloudFieldValue] = [:]
    var assets: Set<String> = []
    let keys = try routingKeys(for: type)
    for (key, field) in fields where desiredFields?.contains(key) ?? true {
      if type == CloudWebAsset.type, key == CloudWebAsset.field {
        guard let asset = field["value"] as? Object, try CloudWebZone.integer(asset["size"]) >= 0 else {
          throw CloudRecordError.missingAsset
        }
        assets.insert(key)
        continue
      }
      guard let expected = fieldType(key) else { continue }
      if field["value"] is NSNull, key == "sourceValue" || key == "color" { continue }
      let isRouting = keys.contains(key)
      // CloudKit also returns encrypted BYTES with the encryption marker in the type.
      let encryptedBytes = !isRouting && expected == "BYTES" && field["type"] as? String == "ENCRYPTED_BYTES"
      guard field["type"] == nil || field["type"] as? String == expected || encryptedBytes else {
        throw CloudTransportError.invalidRecord
      }
      // The server may omit isEncrypted on reads. The schema determines the
      // boundary, including listID and snipID which also appear as user fields.
      if let flag = field["isEncrypted"], try CloudWebZone.bool(flag) == isRouting {
        throw CloudTransportError.invalidRecord
      }
      let value: CloudFieldValue
      switch expected {
      case "STRING":
        guard let string = field["value"] as? String else { throw CloudTransportError.invalidRecord }
        value = .string(string)
      case "BYTES":
        guard let base64 = field["value"] as? String, let data = Data(base64Encoded: base64) else {
          throw CloudTransportError.invalidRecord
        }
        value = .data(data)
      case "INT64":
        value = .int64(try CloudWebZone.integer(field["value"]))
      default:
        throw CloudTransportError.invalidRecord
      }
      if isRouting { routing[key] = value } else { encrypted[key] = value }
    }
    if type == CloudWebAsset.type, desiredFields == nil, assets.isEmpty { throw CloudRecordError.missingAsset }
    let version: Int
    if case .int64(let stored)? = routing["schemaVersion"], stored > 0 {
      version = Int(stored)
    } else if desiredFields != nil {
      version = 0
    } else {
      throw CloudTransportError.invalidRecord
    }
    let draft = CloudRecordDraft(id: id, recordType: type, schemaVersion: version,
      routingFields: routing, encryptedFields: encrypted)
    let record = try CloudKitRecordMapper.record(for: draft)
    return CloudRecordSnapshot(
      id: id, recordType: type, schemaVersion: version,
      routingFields: routing, encryptedFields: encrypted, assetFields: assets,
      shadow: try shadow(record, tag: tag), completeness: desiredFields == nil ? .full : .projected
    )
  }

  // Attachment rebases and cleanup can reconstruct a shadow from its archive
  // alone. Keep the Web Services change tag alongside, never inside, the CKRecord.
  private static let tagKey = "SnipSnapWebRecordChangeTag"
  private static func shadow(_ record: CKRecord, tag: String) throws -> CloudRecordShadow {
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode(record, forKey: NSKeyedArchiveRootObjectKey)
    archiver.encode(tag, forKey: tagKey)
    archiver.finishEncoding()
    return try CloudRecordShadow(data: archiver.encodedData, systemFields: Data(tag.utf8))
  }

  static func tag(_ base: CloudRecordShadow, for id: CloudRecordID) throws -> String {
    guard try CloudKitRecordMapper.id(for: base.record().recordID) == id else {
      throw CloudRecordError.mismatchedShadow
    }
    let reader = try NSKeyedUnarchiver(forReadingFrom: base.data)
    reader.requiresSecureCoding = true
    defer { reader.finishDecoding() }
    guard reader.containsValue(forKey: tagKey),
      let tag = reader.decodeObject(of: NSString.self, forKey: tagKey) as? String,
      !tag.isEmpty
    else { throw CloudRecordError.invalidShadow }
    return tag
  }

  static func result(_ data: Data, for expected: CloudRecordID, account: String) throws -> Object {
    let row = try CloudWebZone.single(data, key: "records")
    guard try id(row, zone: expected.zone, account: account) == expected else {
      throw CloudTransportError.invalidRecord
    }
    try CloudWebZone.checkError(row)
    return row
  }

  static func modification(_ operation: CloudOutboundOperation, receipt: Object? = nil) throws -> Data {
    var record: Object = ["recordName": operation.id.name]
    let action: String
    switch operation {
    case .save(let draft):
      let routing = try routingKeys(for: draft.recordType)
      guard routing.isSuperset(of: draft.routingFields.keys),
        routing.isDisjoint(with: draft.encryptedFields.keys) else { throw CloudTransportError.invalidRecord }
      let mapped = try CloudKitRecordMapper.record(for: draft)
      action = draft.base == nil ? "create" : "update"
      if let base = draft.base { record["recordChangeTag"] = try tag(base, for: draft.id) }
      record["recordType"] = draft.recordType
      var fields = draft.routingFields.mapValues { field($0, encrypted: false) }
      let version = mapped["schemaVersion"] as? Int64 ?? Int64(draft.schemaVersion)
      fields["schemaVersion"] = field(.int64(version), encrypted: false)
      for (key, value) in draft.encryptedFields { fields[key] = field(value, encrypted: true) }
      if let base = draft.base {
        let existing = try base.record().encryptedValues.allKeys()
        for key in draft.removedEncryptedFields where existing.contains(key) {
          guard let type = fieldType(key), !routing.contains(key) else { throw CloudTransportError.invalidRecord }
          fields[key] = ["type": type, "isEncrypted": true, "value": NSNull()]
        }
      }
      if let receipt { fields[CloudWebAsset.field] = ["value": receipt] }
      record["fields"] = fields
    case .delete(let id, let base):
      guard let base else { throw CloudRecordError.invalidShadow }
      record["recordChangeTag"] = try tag(base, for: id)
      action = "delete"
    }
    let change: Object = ["operationType": action, "record": record]
    return try CloudWebZone.encode(["zoneID": CloudWebZone.id(operation.id.zone),
      "operations": [change], "atomic": false])
  }

  private static func field(_ value: CloudFieldValue, encrypted: Bool) -> Object {
    var field: Object = switch value {
    case .string(let string): ["type": "STRING", "value": string]
    case .int64(let integer): ["type": "INT64", "value": integer]
    case .data(let data): ["type": "BYTES", "value": data.base64EncodedString()]
    }
    if encrypted { field["isEncrypted"] = true }
    return field
  }
}
