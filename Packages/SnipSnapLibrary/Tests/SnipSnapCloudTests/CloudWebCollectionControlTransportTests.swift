import CloudKit
import Foundation
@testable import SnipSnapCloud
import XCTest

@MainActor
final class CloudWebCollectionControlTransportTests: XCTestCase {
  private let fixture = CloudWebFixture()
  private let control = CloudRecordID(
    zone: CloudZoneID(name: "control", ownerName: CKCurrentUserDefaultName), name: "active"
  )

  private func reply(_ descriptor: CloudCollectionDescriptor, tag: String) -> String {
    """
    {"records":[{"recordName":"active","recordType":"SnipSnapCollectionControl","recordChangeTag":"\(tag)","fields":{
      "generation":{"type":"STRING","value":"\(descriptor.generation.uuidString)"},
      "metadataZoneName":{"type":"STRING","value":"\(descriptor.metadataZone.name)"},
      "metadataZoneOwner":{"type":"STRING","value":"\(descriptor.metadataZone.ownerName)"},
      "payloadZoneName":{"type":"STRING","value":"\(descriptor.payloadZone.name)"},
      "payloadZoneOwner":{"type":"STRING","value":"\(descriptor.payloadZone.ownerName)"},
      "schemaVersion":{"type":"INT64","value":2}
    }}]}
    """
  }

  func testControlSaveUsesFetchedVersionAndReturnsTheConcurrentGenerationWithoutOverwriting() async throws {
    let current = CloudCollectionDescriptor.fresh(ownerName: CKCurrentUserDefaultName)
    let client = CloudWebTestClient([
      #"{"records":[{"recordName":"active","serverErrorCode":"NOT_FOUND"}]}"#,
      reply(fixture.descriptor, tag: "created"), reply(fixture.descriptor, tag: "read"),
      #"{"records":[{"recordName":"active","serverErrorCode":"CONFLICT"}]}"#,
      reply(current, tag: "concurrent"),
    ])
    let transport = CloudWebCollectionControlTransport(client: client, controlID: control, account: "additional")
    let missing = try await transport.fetchControl()
    XCTAssertNil(missing)
    let initial = try await transport.saveControl(fixture.descriptor, replacing: nil)
    guard case .accepted(let saved) = initial else { return XCTFail("Missing save") }
    XCTAssertEqual(saved.descriptor, fixture.descriptor)
    let read = try await transport.fetchControl()
    let next = CloudCollectionDescriptor.fresh(ownerName: CKCurrentUserDefaultName)
    let result = try await transport.saveControl(next, replacing: try XCTUnwrap(read?.version))
    guard case .conflict(let latest) = result else { return XCTFail("Lost control conflict") }
    XCTAssertEqual(latest.descriptor, current)
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.lookupRecords, .modifyRecords, .lookupRecords, .modifyRecords, .lookupRecords])
    let body = try CloudWebFixture.object(calls[3].1)
    XCTAssertEqual(body["zoneID"] as? [String: String], ["zoneName": "control"])
    let operation = try XCTUnwrap((body["operations"] as? [[String: Any]])?.first)
    XCTAssertEqual(operation["operationType"] as? String, "update")
    let record = try XCTUnwrap(operation["record"] as? [String: Any])
    XCTAssertEqual(record["recordChangeTag"] as? String, "read")
    let fields = try XCTUnwrap(record["fields"] as? [String: [String: Any]])
    XCTAssertEqual(fields["schemaVersion"]?["value"] as? Int, 2)
    XCTAssertEqual(fields["generation"]?["value"] as? String, next.generation.uuidString.lowercased())
    XCTAssertNil(fields["metadataZoneName"]?["isEncrypted"])
  }

  func testCreationIncludesControlAndMissingZonesAreSafeToCleanUp() async throws {
    let client = CloudWebTestClient([
      #"{"zones":[{"zoneID":{"zoneName":"control"},"serverErrorCode":"CONFLICT"}]}"#,
      #"{"zones":[{"zoneID":{"zoneName":"files"}}]}"#,
      #"{"zones":[{"zoneID":{"zoneName":"library"}}]}"#,
      #"{"zones":[{"zoneID":{"zoneName":"files"},"serverErrorCode":"ZONE_NOT_FOUND"}]}"#,
    ])
    let transport = CloudWebCollectionControlTransport(client: client, controlID: control, account: "additional")
    try await transport.createZones(fixture.descriptor.zones)
    try await transport.deleteZones([fixture.descriptor.payloadZone])
    do {
      try await transport.deleteZones([control.zone])
      XCTFail("Deleted the control zone")
    } catch is CloudCollectionError {}
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.modifyZones, .modifyZones, .modifyZones, .modifyZones])
    let names = try calls.map { _, data -> String in
      let body = try CloudWebFixture.object(data)
      let operation = try XCTUnwrap((body["operations"] as? [[String: Any]])?.first)
      let zone = try XCTUnwrap(operation["zone"] as? [String: [String: String]])
      return try XCTUnwrap(operation["operationType"] as? String) + " " + XCTUnwrap(zone["zoneID"]?["zoneName"])
    }
    XCTAssertEqual(names, ["create control", "create files", "create library", "delete files"])
  }

  func testControlCannotDirectTheLibraryToReservedOrInvalidZones() async throws {
    for unusable in [
      control.zone, CloudZoneID(name: "_defaultZone", ownerName: CKCurrentUserDefaultName),
      CloudZoneID(name: "SnipSnapClipboard-history", ownerName: CKCurrentUserDefaultName),
      CloudZoneID(name: "wrong", ownerName: "someone else"),
      CloudZoneID(name: String(repeating: "x", count: 256), ownerName: CKCurrentUserDefaultName),
    ] {
      let invalid = CloudCollectionDescriptor(generation: UUID(), metadataZone: unusable,
        payloadZone: fixture.descriptor.payloadZone)
      let client = CloudWebTestClient([reply(invalid, tag: "invalid")])
      let transport = CloudWebCollectionControlTransport(client: client, controlID: control, account: "additional")
      do {
        _ = try await transport.fetchControl()
        XCTFail("Accepted unsafe control")
      } catch CloudTransportError.stateNamespaceMismatch {
      } catch CloudCollectionError.invalidDescriptor {}
    }
  }

  func testIsolatedCollectionRejectsRedirectAndCannotModifyUnrelatedZones() async throws {
    let other = CloudCollectionDescriptor.fresh(ownerName: CKCurrentUserDefaultName)
    let client = CloudWebTestClient([reply(other, tag: "other")])
    let transport = CloudWebCollectionControlTransport(client: client, controlID: control,
      account: "additional", fixedDescriptor: fixture.descriptor)
    do {
      _ = try await transport.fetchControl()
      XCTFail("Accepted a redirect out of the test collection")
    } catch CloudCollectionError.invalidDescriptor {}
    do {
      try await transport.createZones(other.zones)
      XCTFail("Created unrelated zones")
    } catch CloudCollectionError.invalidDescriptor {}
    do {
      try await transport.deleteZones(other.zones)
      XCTFail("Deleted unrelated zones")
    } catch CloudCollectionError.invalidDescriptor {}
    let calls = await client.calls
    XCTAssertEqual(calls.map(\.0), [.lookupRecords])
  }
}
