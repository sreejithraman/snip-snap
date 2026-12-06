import CoreData
import Foundation
import SwiftData
import XCTest

@testable import SnipSnapPersistence

/// Pins the persisted schema of the legacy text record. Computed properties added outside the
/// class body, such as protocol extension members, are not persisted.
final class StoredCloudTextRecordSchemaTests: XCTestCase {
  private static let entityName = "StoredCloudTextRecord"

  func testStoredCloudTextRecordPersistsOnlyItsStoredFields() throws {
    let schema = Schema(versionedSchema: SnipSnapSchemaV10.self)
    let entity = try XCTUnwrap(schema.entitiesByName[Self.entityName])
    let expected: Set<String> = [
      "id", "namespaceKey", "zoneName", "ownerName", "recordName", "snipID", "schemaVersion",
      "acceptedText", "shadowData", "systemFields", "recoveryData",
    ]
    XCTAssertEqual(Set(entity.storedProperties.map { $0.name }), expected)
    XCTAssertFalse(entity.properties.map { $0.name }.contains("hasServerState"))
  }

  func testStoredCloudTextRecordVersionHashIsUnchanged() throws {
    // Main cce6fd62's hash, from its tests-only CI run. Core Data hashes the entity name and
    // uniqueness constraints, and each attribute's name, type, and optional, transient, and
    // read-only flags. Indexes are not part of it. On failure, compare the model source with
    // main under the same toolchain before you update this value.
    let mainHash = "aKAc0Q2WodiUVGCIFZpGhcSUtFfqh3kNyabBEIXL6w4="
    let schema = Schema(versionedSchema: SnipSnapSchemaV10.self)
    let model = try XCTUnwrap(NSManagedObjectModel.makeManagedObjectModel(for: schema))
    let hash = try XCTUnwrap(model.entitiesByName[Self.entityName]?.versionHash)
    XCTAssertEqual(hash.base64EncodedString(), mainHash)
  }
}
