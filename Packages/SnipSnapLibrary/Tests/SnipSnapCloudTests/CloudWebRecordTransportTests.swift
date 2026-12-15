import CloudKit
import Foundation
@testable import SnipSnapCloud
import XCTest

actor CloudWebTestClient: CloudWebRequesting {
  private var replies: [Data]
  private(set) var calls: [(CloudWebEndpoint, Data)] = []
  private var temporaryFile: URL?
  private(set) var uploaded: Data?
  private(set) var downloadName: String?
  private var beforeReply: (@Sendable () async -> Void)?

  init(_ replies: [String], temporaryFile: URL? = nil) {
    self.replies = replies.map { Data($0.utf8) }
    self.temporaryFile = temporaryFile
  }

  func beforeNextReply(_ operation: @escaping @Sendable () async -> Void) { beforeReply = operation }

  func request(_ endpoint: CloudWebEndpoint, body: Data) async throws -> Data {
    calls.append((endpoint, body))
    guard !replies.isEmpty else { throw CloudTransportError.fetchFailed }
    let reply = replies.removeFirst()
    if let beforeReply {
      self.beforeReply = nil
      await beforeReply()
    }
    return reply
  }

  func upload(file: URL, to url: URL) throws -> Data {
    guard !replies.isEmpty, url.host == "upload.icloud-content.com" else {
      throw CloudTransportError.sendFailed
    }
    uploaded = try Data(contentsOf: file)
    return replies.removeFirst()
  }

  func download(from url: URL) throws -> URL {
    guard let temporaryFile else { throw CloudTransportError.fetchFailed }
    downloadName = url.lastPathComponent
    return temporaryFile
  }
}

struct CloudWebFixture {
  let descriptor = CloudCollectionDescriptor(
    generation: UUID(),
    metadataZone: CloudZoneID(name: "library", ownerName: CKCurrentUserDefaultName),
    payloadZone: CloudZoneID(name: "files", ownerName: CKCurrentUserDefaultName)
  )

  var namespace: CloudSyncNamespace {
    descriptor.namespace(cloudScope: "development", accountLineage: "additional")
  }

  func transport(_ client: CloudWebTestClient) -> CloudWebRecordTransport {
    CloudWebRecordTransport(client: client, namespace: namespace, metadataZone: descriptor.metadataZone)
  }

  static let empty = #"{"zones":[{"zoneID":{"zoneName":"library"},"records":[],"moreComing":false,"syncToken":"last"}]}"#

  static func object(_ data: Data) throws -> [String: Any] {
    try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  }
}

@MainActor
final class CloudWebRecordTransportTests: XCTestCase {
  private let fixture = CloudWebFixture()

  func testFetchCombinesMetadataPagesBeforeConfirmingTheLastToken() async throws {
    let client = CloudWebTestClient([
      """
      {"zones":[{"zoneID":{"zoneName":"library"},"moreComing":true,"syncToken":"first","records":[
        {"recordType":"Snip","recordName":"s-one","recordChangeTag":"t1","fields":{
          "schemaVersion":{"type":"INT64","value":3},"snipID":{"type":"STRING","value":"one"},
          "text":{"type":"STRING","value":"Hello ☁️"},"sourceState":{"type":"INT64","value":0},
          "orderKey":{"type":"ENCRYPTED_BYTES","value":"gA=="}
        }}
      ]}]}
      """,
      """
      {"zones":[{"zoneID":{"zoneName":"library"},"moreComing":false,"syncToken":"last","records":[
        {"recordType":"FutureType","recordName":"future","recordChangeTag":"v1","fields":{}},
        {"recordName":"old","deleted":true}
      ]}]}
      """,
      CloudWebFixture.empty, CloudWebFixture.empty,
    ])
    let transport = fixture.transport(client)
    try await transport.start(state: nil)
    let batch = try await transport.fetch(scope: .all)
    XCTAssertTrue(batch.isInitialFetch)
    XCTAssertEqual(batch.zoneEvents, [.fetched(fixture.descriptor.metadataZone)])
    XCTAssertEqual(batch.items.count, 2)
    guard case .record(let snip) = batch.items.first else { return XCTFail("Missing snip") }
    XCTAssertEqual(snip.routingFields, ["schemaVersion": .int64(3), "snipID": .string("one")])
    XCTAssertEqual(snip.encryptedFields, [
      "text": .string("Hello ☁️"), "sourceState": .int64(0), "orderKey": .data(Data([128])),
    ])
    let record = try snip.shadow.record()
    XCTAssertNil(record["text"])
    XCTAssertEqual(record.encryptedValues["text"] as? String, "Hello ☁️")
    XCTAssertEqual(batch.items.last, .deleted(CloudRecordID(zone: fixture.descriptor.metadataZone, name: "old")))

    do {
      try await transport.confirmApplied(UUID())
      XCTFail("Wrong batch advanced the cursor")
    } catch CloudTransportError.wrongBatchConfirmation {}
    let repeated = try await transport.fetch(scope: .all)
    XCTAssertEqual(repeated, batch)
    try await transport.confirmApplied(batch.id)
    let next = try await transport.fetch(scope: .all)
    XCTAssertFalse(next.isInitialFetch)
    let restored = fixture.transport(client)
    try await restored.start(state: batch.engineState)
    _ = try await restored.fetch(scope: .all)

    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.changes, .changes, .changes, .changes])
    let tokens = try calls.map { _, body -> String? in
      let zones = try XCTUnwrap(try CloudWebFixture.object(body)["zones"] as? [[String: Any]])
      XCTAssertEqual(zones.count, 1)
      XCTAssertEqual(zones.first?["zoneID"] as? [String: String], ["zoneName": "library"])
      return zones.first?["syncToken"] as? String
    }
    XCTAssertEqual(tokens, [nil, "first", "last", "last"])
  }

  func testExpiredZoneTokenSignalsFullRefetchAndAuthenticationErrorsKeepTheCursor() async throws {
    let client = CloudWebTestClient([
      CloudWebFixture.empty,
      #"{"zones":[{"zoneID":{"zoneName":"library"},"serverErrorCode":"AUTHENTICATION_REQUIRED"}]}"#,
      #"{"zones":[{"zoneID":{"zoneName":"library"},"serverErrorCode":"CHANGE_TOKEN_EXPIRED"}]}"#,
      CloudWebFixture.empty,
    ])
    let transport = fixture.transport(client)
    try await transport.start(state: nil)
    let first = try await transport.fetch(scope: .all)
    try await transport.confirmApplied(first.id)
    let auth = try await transport.fetch(scope: .all)
    XCTAssertEqual(auth.zoneEvents, [.failed(fixture.descriptor.metadataZone, .authenticationRequired)])
    XCTAssertEqual(auth.engineState, first.engineState)
    try await transport.confirmApplied(auth.id)
    let expired = try await transport.fetch(scope: .all)
    XCTAssertEqual(expired.zoneEvents, [.failed(fixture.descriptor.metadataZone, .changeTokenExpired)])
    XCTAssertNil(expired.engineState)
    try await transport.confirmApplied(expired.id)
    let recovery = try await transport.fetch(scope: .all)
    XCTAssertTrue(recovery.isInitialFetch)
    let calls = await client.calls
    let request = try CloudWebFixture.object(XCTUnwrap(calls.last?.1))
    let zones = try XCTUnwrap(request["zones"] as? [[String: Any]])
    XCTAssertNil(zones.first?["syncToken"])
  }

  func testFetchRejectsMismatchedOrIncompletePagesWithoutSavingACheckpoint() async throws {
    let client = CloudWebTestClient([
      #"{"zones":[{"zoneID":{"zoneName":"library","ownerRecordName":"different"},"records":[],"syncToken":"bad","moreComing":false}]}"#,
      #"{"zones":[{"zoneID":{"zoneName":"files"},"records":[],"syncToken":"bad","moreComing":false}]}"#,
      #"{"zones":[{"zoneID":{"zoneName":"library"},"syncToken":"bad","moreComing":false}]}"#,
      #"{"zones":[{"zoneID":{"zoneName":"library"},"records":[],"syncToken":"same","moreComing":true}]}"#,
      #"{"zones":[{"zoneID":{"zoneName":"library"},"records":[],"syncToken":"same","moreComing":true}]}"#,
      CloudWebFixture.empty,
    ])
    let transport = fixture.transport(client)
    try await transport.start(state: nil)
    for _ in 0..<4 {
      do {
        _ = try await transport.fetch(scope: .all)
        XCTFail("Accepted an incomplete or unrelated zone")
      } catch is CloudTransportError {}
      let event = await transport.pendingEvent()
      XCTAssertNil(event)
    }
    let recovered = try await transport.fetch(scope: .all)
    XCTAssertTrue(recovered.isInitialFetch)
  }

  func testUpdatesAndDeletesUseTheConfirmedTagEvenAfterRestoringJustTheArchive() async throws {
    let client = CloudWebTestClient([
      CloudWebFixture.empty,
      """
      {"records":[{"recordType":"Snip","recordName":"s-one","recordChangeTag":"tag1","fields":{
        "schemaVersion":{"type":"INT64","value":9},"text":{"type":"STRING","value":"a"},
        "sourceValue":{"type":"BYTES","value":"eA=="},"future":{"type":"STRING","value":"kept"}
      }}]}
      """,
      """
      {"records":[{"recordType":"Snip","recordName":"s-one","recordChangeTag":"tag2","fields":{
        "schemaVersion":{"type":"INT64","value":9},"text":{"type":"STRING","value":"b"}
      }}]}
      """,
      #"{"records":[{"recordName":"s-one","deleted":true}]}"#,
    ])
    let transport = fixture.transport(client)
    try await transport.start(state: nil)
    let id = CloudRecordID(zone: fixture.descriptor.metadataZone, name: "s-one")
    let new = CloudRecordDraft(id: id, recordType: "Snip", schemaVersion: 3, routingFields: [:],
      encryptedFields: ["text": .string("a"), "sourceState": .int64(1), "sourceValue": .data(Data([120]))])
    let create = CloudOutboundBatch(operations: [.save(new)])
    let fetched = try await transport.fetch(scope: .all)
    do {
      _ = try await transport.send(create)
      XCTFail("Wrote before the initial fetch committed")
    } catch is CloudTransportError {}
    try await transport.confirmApplied(fetched.id)
    let created = try await transport.send(create)
    guard case .saved(let original) = created.items.first else { return XCTFail("Missing saved snip") }
    try await transport.confirmApplied(created.id)
    let edited = CloudRecordDraft(id: id, recordType: "Snip", schemaVersion: 3, routingFields: [:],
      encryptedFields: ["text": .string("b"), "sourceState": .int64(0)],
      removedEncryptedFields: ["sourceValue"], base: try CloudRecordShadow(data: original.shadow.data))
    let updated = try await transport.send(CloudOutboundBatch(operations: [.save(edited)]))
    guard case .saved(let current) = updated.items.first else { return XCTFail("Missing updated snip") }
    XCTAssertNotEqual(original.shadow.systemFields, current.shadow.systemFields)
    try await transport.confirmApplied(updated.id)
    let remove = CloudOutboundBatch(operations: [
      .delete(id, base: try CloudRecordShadow(data: current.shadow.data)),
    ])
    let deleted = try await transport.send(remove)
    XCTAssertEqual(deleted.items, [.deleted(id)])
    let replay = try await transport.send(remove)
    XCTAssertEqual(replay, deleted)

    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.changes, .modifyRecords, .modifyRecords, .modifyRecords])
    let operations = try calls.dropFirst().map { _, data in
      let body = try CloudWebFixture.object(data)
      XCTAssertEqual(body["zoneID"] as? [String: String], ["zoneName": "library"])
      return try XCTUnwrap((body["operations"] as? [[String: Any]])?.first)
    }
    XCTAssertEqual(operations.compactMap { $0["operationType"] as? String }, ["create", "update", "delete"])
    let records = try operations.map { try XCTUnwrap($0["record"] as? [String: Any]) }
    XCTAssertEqual(records.map { $0["recordChangeTag"] as? String }, [nil, "tag1", "tag2"])
    let initial = try XCTUnwrap(records[0]["fields"] as? [String: [String: Any]])
    XCTAssertEqual(initial["text"]?["isEncrypted"] as? Bool, true)
    XCTAssertEqual(initial["sourceState"]?["type"] as? String, "INT64")
    XCTAssertEqual(initial["sourceValue"]?["type"] as? String, "BYTES")
    XCTAssertEqual(initial["sourceValue"]?["value"] as? String, "eA==")
    XCTAssertNil(initial["schemaVersion"]?["isEncrypted"])
    let changed = try XCTUnwrap(records[1]["fields"] as? [String: [String: Any]])
    XCTAssertEqual(changed["schemaVersion"]?["value"] as? Int, 9)
    XCTAssertTrue(changed["sourceValue"]?["value"] is NSNull)
    XCTAssertEqual(changed["sourceValue"]?["type"] as? String, "BYTES")
    XCTAssertEqual(changed["sourceValue"]?["isEncrypted"] as? Bool, true)
    XCTAssertNil(changed["future"])
  }

  func testConflictsFetchCurrentServerStateAndMixedFailuresKeepTheirRecordIdentity() async throws {
    let client = CloudWebTestClient([
      CloudWebFixture.empty,
      #"{"records":[{"recordName":"one","serverErrorCode":"CONFLICT"}]}"#,
      """
      {"records":[{"recordType":"Snip","recordName":"one","recordChangeTag":"newest","fields":{
        "schemaVersion":{"type":"INT64","value":1},"text":{"type":"STRING","value":"server"}
      }}]}
      """,
      #"{"records":[{"recordName":"two","serverErrorCode":"QUOTA_EXCEEDED"}]}"#,
      #"{"records":[{"recordName":"three","serverErrorCode":"NOT_FOUND"}]}"#,
    ])
    let transport = fixture.transport(client)
    try await transport.start(state: nil)
    let fetch = try await transport.fetch(scope: .all)
    try await transport.confirmApplied(fetch.id)
    let ids = ["one", "two", "three"].map { CloudRecordID(zone: fixture.descriptor.metadataZone, name: $0) }
    let outbound = CloudOutboundBatch(operations: ids.map {
      .save(.text(id: $0, snipID: UUID(), text: "local"))
    })
    let sent = try await transport.send(outbound)
    guard case .conflict(let id, let server) = sent.items.first else { return XCTFail("Missing conflict") }
    XCTAssertEqual(id, ids[0])
    XCTAssertEqual(server.encryptedFields["text"], .string("server"))
    XCTAssertEqual(server.completeness, .full)
    XCTAssertEqual(Array(sent.items.dropFirst()), [.failed(ids[1], .quotaExceeded), .unknownItem(ids[2])])
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.changes, .modifyRecords, .lookupRecords, .modifyRecords, .modifyRecords])
  }

  func testRejectsWritesToPayloadOrUnrelatedZonesAndDurableAdmissionBlocksBeforeAnyRequest() async throws {
    let client = CloudWebTestClient([CloudWebFixture.empty])
    let transport = fixture.transport(client)
    let blocked = CloudRecordID(zone: fixture.descriptor.metadataZone, name: "blocked")
    let other = CloudZoneID(name: "other", ownerName: CKCurrentUserDefaultName)
    try await transport.start(state: nil)
    let fetch = try await transport.fetch(scope: .all)
    try await transport.confirmApplied(fetch.id, outboundAdmission: .init(blockedRecordIDs: [blocked]))
    for id in [blocked, CloudRecordID(zone: other, name: "one"),
      CloudRecordID(zone: fixture.descriptor.payloadZone, name: "two")] {
      let draft = CloudRecordDraft.text(id: id, snipID: UUID(), text: "private")
      do {
        _ = try await transport.send(CloudOutboundBatch(operations: [.save(draft)]))
        XCTFail("A forbidden record was sent")
      } catch is CloudTransportError {}
    }
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.changes])
  }

  func testProjectedReadsRespectMetadataScopeAndSchemaWithoutEchoedTypeOrEncryptionFlags() async throws {
    let client = CloudWebTestClient([
      """
      {"records":[{"recordType":"Snip","recordName":"s-one","recordChangeTag":"projected","fields":{
        "text":{"value":"server"},"sourceState":{"value":0},"orderKey":{"value":"gA=="},
        "unrequested":{"value":"skip"}
      }}]}
      """,
      #"{"records":[{"recordName":"s-one","serverErrorCode":"UNKNOWN_ITEM"}]}"#,
      #"{"records":[{"recordName":"somebody-else","serverErrorCode":"UNKNOWN_ITEM"}]}"#,
    ])
    let transport = fixture.transport(client)
    let id = CloudRecordID(zone: fixture.descriptor.metadataZone, name: "s-one")
    let projected = try await transport.fetchRecord(id, fields: ["text", "sourceState", "orderKey"])
    XCTAssertEqual(projected?.completeness, .projected)
    XCTAssertEqual(projected?.encryptedFields, [
      "text": .string("server"), "sourceState": .int64(0), "orderKey": .data(Data([128])),
    ])
    let missing = try await transport.fetchRecord(id, fields: ["text"])
    XCTAssertNil(missing)
    do {
      _ = try await transport.fetchRecord(id, fields: ["text"])
      XCTFail("Wrong ID was treated as an absent record")
    } catch CloudTransportError.invalidRecord {}
    do {
      let other = CloudZoneID(name: "another-account", ownerName: CKCurrentUserDefaultName)
      _ = try await transport.fetchRecord(CloudRecordID(zone: other, name: id.name), fields: ["text"])
      XCTFail("Read outside the namespace")
    } catch CloudTransportError.stateNamespaceMismatch {}
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.lookupRecords, .lookupRecords, .lookupRecords])
    let body = try CloudWebFixture.object(calls[0].1)
    XCTAssertEqual(body["desiredKeys"] as? [String], ["orderKey", "sourceState", "text"])
  }

  func testInvalidFieldValuesDoNotAdvanceTheCursorOrEnterAShadow() async throws {
    let rows = [
      #""text":{"type":"STRING","value":"private","isEncrypted":false}"#,
      #""sourceState":{"type":"INT64","value":true}"#,
      #""orderKey":{"type":"BYTES","value":"bad base64"}"#,
      #""orderKey":{"type":"ENCRYPTED_BYTES","value":"gA==","isEncrypted":false}"#,
      #""orderKey":{"type":"STRING","value":"gA=="}"#,
      #""text":{"type":"ENCRYPTED_BYTES","value":"gA=="}"#,
      #""text":{"type":"INT64","value":9}"#,
    ]
    let client = CloudWebTestClient(rows.map { field in
      """
      {"zones":[{"zoneID":{"zoneName":"library"},"records":[{
        "recordType":"Snip","recordName":"s-one","recordChangeTag":"bad","fields":{
          "schemaVersion":{"type":"INT64","value":3},\(field)
        }
      },{"recordName":"old","deleted":true}],"moreComing":false,"syncToken":"bad"}]}
      """
    })
    let transport = fixture.transport(client)
    try await transport.start(state: nil)
    for _ in rows {
      let batch = try await transport.fetch(scope: .all)
      XCTAssertEqual(batch.items, [
        .failed(CloudRecordID(zone: fixture.descriptor.metadataZone, name: "s-one"), .invalidRecord),
        .deleted(CloudRecordID(zone: fixture.descriptor.metadataZone, name: "old")),
      ])
      XCTAssertNil(batch.engineState)
      try await transport.confirmApplied(batch.id)
    }
    let event = await transport.pendingEvent()
    XCTAssertNil(event)
  }

  func testSessionAuthenticationFailureStopsRemainingSendsWithoutDroppingTheirIDs() async throws {
    let client = CloudWebTestClient([
      CloudWebFixture.empty, #"{"records":[{"recordName":"one","serverErrorCode":"AUTHENTICATION_FAILED"}]}"#,
    ])
    let transport = fixture.transport(client)
    try await transport.start(state: nil)
    let fetch = try await transport.fetch(scope: .all)
    try await transport.confirmApplied(fetch.id)
    let ids = ["one", "two"].map { CloudRecordID(zone: fixture.descriptor.metadataZone, name: $0) }
    let sent = try await transport.send(.init(operations: ids.map {
      .save(.text(id: $0, snipID: UUID(), text: "kept on device"))
    }))
    XCTAssertEqual(sent.items, ids.map { .failed($0, .authenticationRequired) })
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.changes, .modifyRecords])
  }

  func testAnItemReportingLostAuthorizationBlocksTheWholeFetch() async throws {
    let client = CloudWebTestClient([
      """
      {"zones":[{"zoneID":{"zoneName":"library"},"syncToken":"unsafe","moreComing":false,"records":[
        {"recordName":"s-one","serverErrorCode":"AUTHENTICATION_REQUIRED"}
      ]}]}
      """,
    ])
    let transport: any CloudRecordTransport = fixture.transport(client)
    try await transport.start(state: nil)
    let fetch = try await transport.fetch(scope: .all)
    XCTAssertEqual(fetch.zoneEvents, [.failed(fixture.descriptor.metadataZone, .authenticationRequired)])
    XCTAssertNil(fetch.engineState)
    let event = await transport.pendingEvent()
    guard case .batch(let pending) = event else { return XCTFail("No pending event") }
    XCTAssertEqual(pending.batch.id, fetch.id)
    await transport.reset()
    let cleared = await transport.pendingEvent()
    XCTAssertNil(cleared)
  }

  func testRestoringACursorRequiresTheSameAccountGenerationAndValidMetadataZone() async throws {
    let client = CloudWebTestClient([CloudWebFixture.empty])
    let first = fixture.transport(client)
    try await first.start(state: nil)
    let fetched = try await first.fetch(scope: .all)
    let checkpoint = try XCTUnwrap(fetched.engineState)
    let otherAccount = fixture.descriptor.namespace(cloudScope: "development", accountLineage: "different")
    let untrusted = CloudWebRecordTransport(client: client, namespace: otherAccount,
      metadataZone: fixture.descriptor.metadataZone)
    do {
      try await untrusted.start(state: checkpoint)
      XCTFail("Restored another account's cursor")
    } catch CloudTransportError.stateNamespaceMismatch {}
    let fresh = fixture.transport(client)
    do {
      try await fresh.start(state: .init(namespace: fixture.namespace, serialization: Data("bad".utf8)))
      XCTFail("Restored an unreadable cursor")
    } catch CloudTransportError.invalidEngineState {}
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.changes])
  }
}
