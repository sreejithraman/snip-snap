import CloudKit
import Foundation

/// Private-database requests always address the authenticated user's zone.
/// Keep untrusted JSON, including error text and signed URLs, at this boundary.
enum CloudWebZone {
  typealias Object = [String: Any]

  // Check Web Services input before handing identifiers to CKRecord.ID or
  // CKRecordZone.ID, whose initializers can raise Objective-C exceptions.
  static func validName(_ name: String) -> Bool {
    !name.isEmpty && !name.hasPrefix("_") && name.utf8.count <= 255 && name.utf8.allSatisfy { $0 < 128 }
  }

  static func id(_ zone: CloudZoneID) throws -> [String: String] {
    guard zone.ownerName == CKCurrentUserDefaultName, validName(zone.name),
      !zone.name.hasPrefix("SnipSnapClipboard-")
    else { throw CloudTransportError.stateNamespaceMismatch }
    return ["zoneName": zone.name]
  }

  static func validate(_ value: Any?, in zone: CloudZoneID, account: String) throws {
    guard let object = value as? Object, object["zoneName"] as? String == zone.name,
      object["ownerRecordName"] == nil || object["ownerRecordName"] as? String == account
        || object["ownerRecordName"] as? String == zone.ownerName
    else {
      throw CloudTransportError.stateNamespaceMismatch
    }
  }

  static func encode(_ object: Object) throws -> Data {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else {
      throw CloudTransportError.invalidRecord
    }
    return data
  }

  static func object(_ data: Data) throws -> Object {
    guard let result = try? JSONSerialization.jsonObject(with: data) as? Object else {
      throw CloudTransportError.invalidRecord
    }
    try checkError(result)
    return result
  }

  static func single(_ data: Data, key: String) throws -> Object {
    guard let rows = try object(data)[key] as? [Object], rows.count == 1, let row = rows.first else {
      throw CloudTransportError.invalidRecord
    }
    return row
  }

  static func checkError(_ row: Object) throws {
    guard let code = row["serverErrorCode"] else { return }
    let error = CloudWebFailure.error(code as? String)
    guard CloudKitRetryPolicy.isTransient(error.code),
      let delay = row["retryAfter"] as? Double, delay.isFinite, delay >= 0 else { throw error }
    throw CKError(error.code, userInfo: [CKErrorRetryAfterKey: delay])
  }

  static func stopsTransfer(_ error: CKError) -> Bool {
    CloudKitRetryPolicy.isTransient(error.code) || error.code == .notAuthenticated
      || error.code == .accountTemporarilyUnavailable || error.code == .changeTokenExpired
  }

  static func modify(
    _ zone: CloudZoneID, create: Bool, client: any CloudWebRequesting, account: String
  ) async throws {
    let action: Object = ["operationType": create ? "create" : "delete", "zone": ["zoneID": try id(zone)]]
    do {
      let data = try await client.request(.modifyZones, body: encode(["operations": [action]]))
      let result = try single(data, key: "zones")
      try validate(result["zoneID"], in: zone, account: account)
      try checkError(result)
    } catch let error as CKError where error.code == (create ? .serverRecordChanged : .zoneNotFound) {
      // Repeated creation and cleanup requests are idempotent.
    }
  }

  static func bool(_ value: Any?) throws -> Bool {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
      throw CloudTransportError.invalidRecord
    }
    return number.boolValue
  }

  static func integer(_ value: Any?) throws -> Int64 {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
      let integer = Int64(exactly: number)
    else { throw CloudTransportError.invalidRecord }
    return integer
  }
}
