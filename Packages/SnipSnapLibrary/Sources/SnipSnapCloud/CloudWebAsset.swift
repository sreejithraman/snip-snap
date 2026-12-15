import CloudKit
import Foundation

/// Signed asset links are single-use inputs to the separate asset client.
/// Only a transient record modification carries the private upload receipt.
enum CloudWebAsset {
  typealias Object = CloudWebZone.Object
  static let field = CloudAttachmentRecordCodec.assetField
  static let type = CloudAttachmentRecordCodec.payloadRecordType

  private static func url(_ raw: Any?) throws -> URL {
    guard let raw = raw as? String,
      let url = URL(string: raw.replacingOccurrences(of: "${f}", with: "attachment.bin")),
      url.scheme == "https", url.host != nil
    else { throw CloudTransportError.invalidRecord }
    return url
  }

  static func upload(
    _ draft: CloudRecordDraft, client: any CloudWebRequesting, account: String,
    beforeUpload: @Sendable () async throws -> Void
  ) async throws -> Data {
    guard draft.recordType == type, draft.base == nil, draft.assetFields.count == 1,
      let file = draft.assetFields[field]?.fileURL, file.isFileURL
    else { throw CloudTransportError.invalidRecord }
    guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
      values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize
    else { throw CKError(.assetFileNotFound) }

    let request = ["recordName": draft.id.name, "recordType": type, "fieldName": field]
    let body = try CloudWebZone.encode(["zoneID": CloudWebZone.id(draft.id.zone), "tokens": [request]])
    let reply = try await client.request(.upload, body: body)
    let token = try CloudWebZone.single(reply, key: "tokens")
    try CloudWebZone.checkError(token)
    if let zone = token["zoneID"] { try CloudWebZone.validate(zone, in: draft.id.zone, account: account) }
    for (key, expected) in request where token[key] != nil {
      guard token[key] as? String == expected else { throw CloudTransportError.invalidRecord }
    }
    try await beforeUpload()
    let uploaded = try await client.upload(file: file, to: url(token["url"]))
    guard let receipt = try CloudWebZone.object(uploaded)["singleFile"] as? Object,
      try CloudWebZone.integer(receipt["size"]) == size
    else { throw CloudTransportError.invalidRecord }
    var value: Object = ["size": size]
    for key in ["fileChecksum", "referenceChecksum", "wrappingKey", "receipt"] {
      guard let part = receipt[key] as? String, !part.isEmpty else { throw CloudTransportError.invalidRecord }
      value[key] = part
    }
    return try CloudWebRecord.modification(.save(draft), receipt: value)
  }

  static func download(
    _ id: CloudRecordID, client: any CloudWebRequesting, account: String, destination: CloudAssetDestination
  ) async throws -> CloudAssetReceipt? {
    let row: Object
    do {
      let data = try await client.request(.lookupRecords, body: CloudWebRecord.lookup(id, fields: [field]))
      row = try CloudWebRecord.result(data, for: id, account: account)
    } catch let error as CKError where error.code == .unknownItem { return nil }
    guard row["recordType"] as? String == type,
      let fields = row["fields"] as? [String: Object],
      let asset = fields[field]?["value"] as? Object
    else { throw CloudRecordError.missingAsset }
    let size = try CloudWebZone.integer(asset["size"])
    let file = try await client.download(from: url(asset["downloadURL"]))
    defer { try? FileManager.default.removeItem(at: file) }
    try Task.checkCancellation()
    let result = try CloudAssetFileCopy.copy(recordID: id, field: field, source: file, destination: destination)
    guard result.byteCount == size else {
      try? FileManager.default.removeItem(at: result.fileURL)
      throw CKError(.assetFileModified)
    }
    return result
  }
}
