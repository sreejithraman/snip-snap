import Foundation
import SnipSnapCore
import SnipSnapPersistence
@testable import SnipSnapCloud
import XCTest

final class CloudWebRecordPersistenceTests: XCTestCase {
  func testDeferredSnipStillSendsAgainstTheAcceptedWebVersionAfterListArrivalAndRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("store")
    let fixture = CloudWebFixture()
    let zone = fixture.descriptor.metadataZone
    let destination = UUID().uuidString.lowercased()
    let snipID = UUID()
    let name = snipID.uuidString.lowercased()
    func snip(list: String, tag: String) -> String {
      """
      {"recordName":"s-\(name)","recordType":"Snip","recordChangeTag":"\(tag)","fields":{
        "schemaVersion":{"type":"INT64","value":3},"snipID":{"type":"STRING","value":"\(name)"},
        "text":{"type":"STRING","value":"work"},"listID":{"type":"STRING","value":"\(list)"},
        "orderKey":{"type":"BYTES","value":"gA=="}
      }}
      """
    }
    let list = """
      {"recordName":"l-\(destination)","recordType":"List","recordChangeTag":"new-list","fields":{
        "schemaVersion":{"type":"INT64","value":3},"listID":{"type":"STRING","value":"\(destination)"},
        "desiredName":{"type":"STRING","value":"Work"},"systemImage":{"type":"STRING","value":"folder"},
        "orderKey":{"type":"BYTES","value":"gA=="}
      }}
      """
    func changes(_ row: String, token: String) -> String {
      """
      {"zones":[{"zoneID":{"zoneName":"library"},"records":[\(row)],"moreComing":false,"syncToken":"\(token)"}]}
      """
    }
    let client = CloudWebTestClient([
      changes(snip(list: SnipList.inbox.id.uuidString, tag: "first"), token: "one"),
      changes(snip(list: destination, tag: "remote-move"), token: "two"),
      changes(list, token: "three"),
      #"{"records":[\#(snip(list: destination, tag: "updated"))]}"#,
    ])
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let store = CloudFullSyncPersistence(library: library, namespace: fixture.namespace, dataZone: zone)
    let coordinator = CloudFullSyncCoordinator(store: store, transport: fixture.transport(client))
    try await coordinator.fetchRemote()
    try await coordinator.fetchRemote()
    let deferred = try await library.cloudFullStorageSnapshot(namespaceKey: fixture.namespace.namespaceKey)
    XCTAssertEqual(deferred.deferredEntities.map(\.reference.domainID), [snipID])
    _ = try await library.perform(.setDone(ids: [snipID], done: true), sortedBy: .manual)
    try await coordinator.fetchRemote()

    let reopened = try SwiftDataSnipLibrary(storeURL: url)
    let pendingStore = CloudFullSyncPersistence(library: reopened, namespace: fixture.namespace, dataZone: zone)
    let pending = try await pendingStore.pendingChanges()
    let operation = try XCTUnwrap(pending.operations.first { $0.id == .snip(snipID, in: zone) })
    let transport = fixture.transport(client)
    try await transport.start(state: pendingStore.loadEngineState())
    let sent = try await transport.send(.init(operations: [operation]))
    guard case .saved = sent.items.first else { return XCTFail("Lost the snip's change tag on replan") }
    let calls = await client.calls
    let request = try CloudWebFixture.object(XCTUnwrap(calls.last?.1))
    let update = try XCTUnwrap((request["operations"] as? [[String: Any]])?.first)
    XCTAssertEqual(update["operationType"] as? String, "update")
    let body = try XCTUnwrap(update["record"] as? [String: Any])
    XCTAssertEqual(body["recordChangeTag"] as? String, "remote-move")
    let fields = try XCTUnwrap(body["fields"] as? [String: [String: Any]])
    XCTAssertEqual(fields["isDone"]?["value"] as? Int, 1)
    XCTAssertEqual(fields["listID"]?["value"] as? String, destination)
  }
}
