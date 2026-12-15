import CloudKit
import Foundation
@testable import SnipSnapCloud
import SnipSnapPersistence
import XCTest

@MainActor
final class CloudWebAssetTests: XCTestCase {
  private let fixture = CloudWebFixture()
  private let token = #"{"tokens":[{"url":"https://upload.icloud-content.com/file","recordName":"body","fieldName":"payload"}]}"#
  private let payload = """
    {"records":[{"recordName":"body","recordType":"AttachmentPayload","recordChangeTag":"accepted","fields":{
      "schemaVersion":{"value":1,"type":"INT64"},
      "payload":{"type":"ASSET","value":{"size":3,"wrappingKey":"private-asset-marker",
        "downloadURL":"https://download.icloud-content.com/${f}?signature=private-url-marker"}}
    }}]}
    """

  private func draft(_ file: URL) -> CloudRecordDraft {
    CloudRecordDraft(id: CloudRecordID(zone: fixture.descriptor.payloadZone, name: "body"),
      recordType: "AttachmentPayload", schemaVersion: 1, routingFields: ["schemaVersion": .int64(1)],
      encryptedFields: [:], assetFields: ["payload": CloudAssetUpload(fileURL: file)])
  }

  func testUploadPublishesPrivateReceiptButKeepsKeysAndURLsOutOfTheConfirmedBatch() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data([1, 2, 3]).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let client = CloudWebTestClient([
      CloudWebFixture.empty,
      #"{"zones":[{"zoneID":{"zoneName":"files"}}]}"#,
      token,
      """
      {"singleFile":{"size":3,"receipt":"private-receipt-marker","wrappingKey":"private-asset-marker",
        "referenceChecksum":"reference","fileChecksum":"file"}}
      """,
      payload,
    ])
    let transport = fixture.transport(client)
    try await transport.start(state: nil)
    let fetch = try await transport.fetch(scope: .all)
    try await transport.confirmApplied(fetch.id)
    let sent = try await transport.send(.init(operations: [.save(draft(file))],
      zonesToSave: [fixture.descriptor.payloadZone]))
    XCTAssertEqual(sent.databaseEvents, [.zoneSaved(fixture.descriptor.payloadZone)])
    guard case .saved(let saved) = sent.items.first else { return XCTFail("Missing payload acknowledgement") }
    XCTAssertEqual(saved.assetFields, ["payload"])
    XCTAssertNil(try saved.shadow.record()["payload"])
    let encoded = try JSONEncoder().encode(sent)
    for value in ["private-asset-marker", "private-url-marker", "private-receipt-marker"] {
      XCTAssertNil(saved.shadow.data.range(of: Data(value.utf8)))
      XCTAssertNil(encoded.range(of: Data(value.utf8)))
    }
    let uploaded = await client.uploaded
    XCTAssertEqual(uploaded, Data([1, 2, 3]))
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.changes, .modifyZones, .upload, .modifyRecords])
    let request = try CloudWebFixture.object(calls[2].1)
    XCTAssertEqual(request["zoneID"] as? [String: String], ["zoneName": "files"])
    XCTAssertEqual(request["tokens"] as? [[String: String]], [
      ["recordName": "body", "recordType": "AttachmentPayload", "fieldName": "payload"],
    ])
    let body = try CloudWebFixture.object(calls[3].1)
    let operation = try XCTUnwrap((body["operations"] as? [[String: Any]])?.first)
    let record = try XCTUnwrap(operation["record"] as? [String: Any])
    let fields = try XCTUnwrap(record["fields"] as? [String: [String: Any]])
    let asset = try XCTUnwrap(fields["payload"]?["value"] as? [String: Any])
    XCTAssertEqual(asset["receipt"] as? String, "private-receipt-marker")
    XCTAssertEqual(asset["wrappingKey"] as? String, "private-asset-marker")
  }

  func testOnDemandFetchStagesExactBytesAndRemovesTheDownload() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("temporary")
    try Data([3, 7, 9]).write(to: file)
    let client = CloudWebTestClient([payload], temporaryFile: file)
    let transport = fixture.transport(client)
    let id = CloudRecordID(zone: fixture.descriptor.payloadZone, name: "body")
    let result = try await transport.fetchAsset(id, field: "payload", destination: .init(validating: root))
    let receipt = try XCTUnwrap(result)
    XCTAssertEqual(receipt.recordID, id)
    XCTAssertEqual(receipt.byteCount, 3)
    XCTAssertEqual(try Data(contentsOf: receipt.fileURL), Data([3, 7, 9]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    let name = await client.downloadName
    XCTAssertEqual(name, "attachment.bin")
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.lookupRecords])
    let lookup = try CloudWebFixture.object(calls[0].1)
    XCTAssertEqual(lookup["zoneID"] as? [String: String], ["zoneName": "files"])
    XCTAssertEqual(lookup["desiredKeys"] as? [String], ["payload"])
  }

  func testMetadataKeepsRoutingIDsEncryptedAndRefusesReferencesOutsideThePayloadZone() async throws {
    let metadata = """
      {"recordName":"metadata","recordType":"AttachmentMetadata","recordChangeTag":"tag","fields":{
        "schemaVersion":{"type":"INT64","value":1},
        "attachmentID":{"type":"STRING","value":"85ab1f67-4249-465a-96be-4cbe7b73005e"},
        "snipID":{"type":"STRING","value":"451059bc-f7b1-41af-b84d-2be8a7f8a3f9"},
        "fileName":{"type":"STRING","value":"report.txt"},
        "byteCount":{"type":"INT64","value":42},"position":{"type":"INT64","value":0},
        "sha256":{"type":"BYTES","value":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="},
        "payloadZoneName":{"type":"STRING","value":"files"},
        "payloadOwnerName":{"type":"STRING","value":"\(CKCurrentUserDefaultName)"},
        "payloadRecordName":{"type":"STRING","value":"body"}
      }}
      """
    let client = CloudWebTestClient([
      """
      {"zones":[{"zoneID":{"zoneName":"library"},"records":[\(metadata)],"moreComing":false,"syncToken":"last"}]}
      """,
      #"{"records":[\#(metadata)]}"#,
    ])
    let transport = fixture.transport(client)
    try await transport.start(state: nil)
    let fetch = try await transport.fetch(scope: .all)
    guard case .record(let value) = fetch.items.first else { return XCTFail("Missing metadata") }
    let accepted = try CloudAttachmentRecordCodec.metadata(from: value,
      metadataZone: fixture.descriptor.metadataZone, payloadZone: fixture.descriptor.payloadZone)
    XCTAssertEqual(accepted.fileName, "report.txt")
    XCTAssertEqual(accepted.sha256, Data(repeating: 0, count: 32))
    XCTAssertNil(value.routingFields["snipID"])
    try await transport.confirmApplied(fetch.id)
    let publication = CloudAttachmentPublication(metadata: accepted,
      metadataIdentity: CloudAttachmentRecordCodec.identity(value.id), sourceURL: nil,
      payloadAccepted: true, payloadShadowData: nil, metadataAccepted: false,
      metadataShadowData: value.shadow.data, lastFailure: nil, revision: 1)
    let draft = try CloudAttachmentRecordCodec.metadataDraft(publication)
    var fields = draft.encryptedFields
    fields["payloadZoneName"] = .string("old generation")
    let invalid = CloudRecordDraft(id: draft.id, recordType: draft.recordType, schemaVersion: 1,
      routingFields: draft.routingFields, encryptedFields: fields, base: draft.base)
    do {
      _ = try await transport.send(.init(operations: [.save(invalid)]))
      XCTFail("Accepted metadata from another generation")
    } catch CloudTransportError.stateNamespaceMismatch {}
    let sent = try await transport.send(.init(operations: [.save(draft)]))
    guard case .saved = sent.items.first else { return XCTFail("Lost saved metadata") }
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.changes, .modifyRecords])
    let request = try CloudWebFixture.object(calls[1].1)
    let operation = try XCTUnwrap((request["operations"] as? [[String: Any]])?.first)
    let record = try XCTUnwrap(operation["record"] as? [String: Any])
    XCTAssertEqual(record["recordChangeTag"] as? String, "tag")
    let saved = try XCTUnwrap(record["fields"] as? [String: [String: Any]])
    for key in draft.encryptedFields.keys {
      XCTAssertEqual(saved[key]?["isEncrypted"] as? Bool, true)
    }
  }

  func testUploadRequiresPrivateReceiptMatchingTheLocalFile() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data([3, 7, 9]).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let client = CloudWebTestClient([
      CloudWebFixture.empty, token, #"{"singleFile":{"size":3,"receipt":"incomplete"}}"#,
      token, #"{"singleFile":{"size":2,"receipt":"r","wrappingKey":"k","fileChecksum":"a","referenceChecksum":"b"}}"#,
    ])
    let transport = fixture.transport(client)
    try await transport.start(state: nil)
    let fetch = try await transport.fetch(scope: .all)
    try await transport.confirmApplied(fetch.id)
    let payload = draft(file)
    for _ in 0..<2 {
      let sent = try await transport.send(.init(operations: [.save(payload)]))
      XCTAssertEqual(sent.items, [.failed(payload.id, .invalidRecord)])
      try await transport.confirmApplied(sent.id)
    }
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.changes, .upload, .upload])
  }

  func testResetBeforeAnUploadTokenArrivesDoesNotStartSendingFileBytes() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data([4, 5, 6]).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let client = CloudWebTestClient([CloudWebFixture.empty, token, "{}"])
    let transport = fixture.transport(client)
    try await transport.start(state: nil)
    let fetch = try await transport.fetch(scope: .all)
    try await transport.confirmApplied(fetch.id)
    await client.beforeNextReply { await transport.reset() }
    do {
      _ = try await transport.send(.init(operations: [.save(draft(file))]))
      XCTFail("A reset transport accepted an upload")
    } catch CloudTransportError.notStarted {}
    let bytes = await client.uploaded
    XCTAssertNil(bytes)
  }
}
