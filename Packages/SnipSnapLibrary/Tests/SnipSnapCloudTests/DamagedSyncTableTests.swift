import Foundation
import SnipSnapCore
import SnipSnapTestSupport
import SwiftData
import Synchronization
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// The iCloud sync tables of a damaged store.
private enum SyncTable: String, CaseIterable {
  case text = "ZSTOREDCLOUDTEXTRECORD"
  case engine = "ZSTOREDCLOUDENGINESTATE"
  case staged = "ZSTOREDCLOUDSTAGEDBATCH"
  case recovery = "ZSTOREDCLOUDRECOVERYEVENT"
  case namespace = "ZSTOREDCLOUDNAMESPACESTATE"
  case entity = "ZSTOREDCLOUDENTITYRECORD"
  case conflict = "ZSTOREDCLOUDFULLCONFLICT"
  case enrollment = "ZSTOREDCLOUDFULLENROLLMENT"
  case dormant = "ZSTOREDCLOUDDORMANTBASERECORD"
  case quarantine = "ZSTOREDCLOUDMAPPINGQUARANTINE"
  case receipt = "ZSTOREDCLOUDFULLBATCHRECEIPT"
  case pendingDelete = "ZSTOREDCLOUDPENDINGDELETE"
  case publication = "ZSTOREDCLOUDATTACHMENTPUBLICATION"
  case cleanup = "ZSTOREDCLOUDATTACHMENTCLEANUP"
  case cache = "ZSTOREDCLOUDATTACHMENTCACHEENTRY"

  /// The columns a row can't be found without.
  var ids: [String] {
    switch self {
    case .text: ["ZID", "ZSNIPID"]
    case .engine, .namespace, .enrollment: ["ZNAMESPACEKEY"]
    case .staged, .receipt: ["ZID", "ZBATCHID"]
    case .recovery, .cleanup: ["ZID"]
    case .conflict, .quarantine: ["ZID", "ZDOMAINID"]
    case .entity, .dormant, .pendingDelete: ["ZID", "ZIDENTITYID", "ZDOMAINID"]
    case .publication: ["ZID", "ZATTACHMENTID", "ZSNIPID"]
    case .cache: ["ZID", "ZATTACHMENTID"]
    }
  }

  func newRow(namespaceKey: String, snipID: UUID) -> any PersistentModel {
    let snip = CloudEntityReference(kind: .snip, domainID: snipID)
    let identity = CloudTextStorageIdentity(zoneName: "data", ownerName: "owner", recordName: "damaged")
    return switch self {
    case .text: StoredCloudTextRecord(namespaceKey: namespaceKey, identity: identity, snipID: snipID)
    case .engine: StoredCloudEngineState(namespaceKey: namespaceKey, envelopeData: Data())
    case .staged: StoredCloudStagedBatch(namespaceKey: namespaceKey, batchID: UUID(), payload: Data())
    case .recovery: StoredCloudRecoveryEvent(namespaceKey: namespaceKey, eventKey: "event", payload: Data())
    case .namespace: StoredCloudNamespaceState(namespaceKey: namespaceKey, phase: "active",
      approvedSnipIDs: Data(), excludedSnipIDs: Data(), zoneCreationPending: false)
    case .entity: StoredCloudEntityRecord(namespaceKey: namespaceKey, value: CloudAcceptedEntityInput(
      reference: snip, identity: identity, schemaVersion: 1, acceptedData: Data(), presenceData: Data(),
      shadowData: Data(), systemFields: Data(), dependencyListID: nil), isDeferred: false)
    case .conflict: StoredCloudFullConflict(namespaceKey: namespaceKey, key: "conflict", reference: snip,
      format: .snipMergeV1, payload: Data())
    case .enrollment: StoredCloudFullEnrollment(namespaceKey: namespaceKey, referencesData: Data())
    case .dormant: StoredCloudDormantBaseRecord(namespaceKey: namespaceKey, reference: snip,
      identity: identity, payload: Data())
    case .quarantine: StoredCloudMappingQuarantine(namespaceKey: namespaceKey, value: CloudQuarantineInput(
      key: "quarantine", reference: snip, identity: identity, payload: Data()))
    case .receipt: StoredCloudFullBatchReceipt(namespaceKey: namespaceKey,
      operation: .committedBatch(UUID()), digest: Data())
    case .pendingDelete: StoredCloudPendingDelete(namespaceKey: namespaceKey,
      value: CloudPendingDelete(reference: snip, identity: identity))
    case .publication: StoredCloudAttachmentPublication(namespaceKey: namespaceKey, attachmentID: UUID(),
      snipID: snipID, position: 0, fileName: "file", contentType: nil, byteCount: 0, sha256: Data(),
      sourceRelativePath: nil, metadataIdentity: identity, payloadIdentity: identity)
    case .cleanup: StoredCloudAttachmentCleanup(namespaceKey: namespaceKey, identity: identity, shadowData: nil)
    case .cache: StoredCloudAttachmentCacheEntry(namespaceKey: namespaceKey, attachmentID: UUID(),
      payloadIdentity: identity, relativePath: "file", byteCount: 0, lastAccessedAt: Date())
    }
  }
}

/// Sync refuses a store that holds a row twice or a row without its ID, and changes nothing in it
/// or beside it.
extension CloudAttachmentTransferTests {
  func testEveryStoredTableHasItsIDsChecked() throws {
    let entities = try XCTUnwrap(StoredLibraryReader.makeFixedModel()).entities
    XCTAssertEqual(entities.count, SnipSnapSchemaV10.models.count)
    for entity in entities {
      XCTAssertFalse(StoredLibraryReader.uniqueKeys(of: entity).isEmpty, entity.name ?? "")
    }
    for table in SyncTable.allCases {
      let entity = try XCTUnwrap(entities.first { "Z" + ($0.name ?? "").uppercased() == table.rawValue })
      XCTAssertEqual(
        Set(StoredLibraryReader.requiredKeys(of: entity).map { "Z" + $0.uppercased() }), Set(table.ids),
        table.rawValue)
    }
  }

  func testSyncRefusesARepeatedRowInEverySyncTable() async throws {
    for table in SyncTable.allCases where table != .recovery {
      let client = try await makeClientWithARow(in: table)
      try StoreSQL.duplicateFirstRow(of: table.rawValue, on: client.storeURL)
      try await assertSyncRefused(client, "\(table)")

      // Snips stay usable, and so does turning sync off.
      let edited = try await client.library.perform(.add(
        content: "Added here", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
        attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
      XCTAssertEqual(edited.snapshot.snips.count, 2, "\(table)")
      _ = try await client.library.transferSnapshot(revision: 0)
      try? FileManager.default.removeItem(at: client.root)
    }
  }

  func testSyncRefusesARowWithoutAnIDInEverySyncTable() async throws {
    for table in SyncTable.allCases {
      for id in table.ids {
        let client = try await makeClientWithARow(in: table)
        try StoreSQL.run([
          "UPDATE \(table.rawValue) SET \(id) = NULL WHERE Z_PK = (SELECT MIN(Z_PK) FROM \(table.rawValue))"
        ], on: client.storeURL)
        try await assertSyncRefused(client, "\(table) \(id)")
        try await assertRefused(client, "\(table) \(id): edit") {
          _ = try await client.library.perform(.delete(ids: [client.snipID]), sortedBy: .manual)
        }
        try? FileManager.default.removeItem(at: client.root)
      }
    }
  }

  /// Damage that appears while sync runs. Removing it lets the same store sync again.
  func testAFetchedListDeletionRefusesALibraryDamagedAfterItWasStaged() async throws {
    let damages = [
      "ZSTOREDSNIPRECORD", "ZSTOREDLISTRECORD", "ZSTOREDLIBRARYMETADATARECORD", "ZSTOREDSNIPPINRECORD",
    ]
    for table in damages {
      let client = try await makeAttachmentClient(fileNames: ["original"])
      defer { try? FileManager.default.removeItem(at: client.root) }
      let created = try await client.library.perform(
        .createList(name: "Work", systemImage: "folder", color: nil), sortedBy: .manual)
      guard case .listCreated(let list) = created.outcome else { return XCTFail("No list") }
      _ = try await client.library.perform(
        .place(ids: [client.snipID], in: list.id, before: nil, basedOn: .manual), sortedBy: .manual)
      _ = try await client.library.perform(.setPinned(ids: [client.snipID], pinned: true), sortedBy: .manual)
      let sent = try await client.sync.sendPendingUntilSettled()
      XCTAssertTrue(sent.settled, table)
      let deletion = CloudFetchedBatch(
        id: UUID(), items: [.deleted(.list(list.id, in: Self.dataZone))], engineState: nil)
      try await client.store.stage(.fetched(deletion))

      try StoreSQL.duplicateFirstRow(of: table, on: client.storeURL)
      try await assertRefused(client, "\(table): apply") { try await client.store.applyStaged(deletion.id) }
      try await assertRefused(client, "\(table): checkpoint") {
        try await client.library.clearCloudEngineState(namespaceKey: client.namespace.namespaceKey)
      }

      try StoreSQL.removeLastRow(of: table, on: client.storeURL)
      try await client.store.applyStaged(deletion.id)
      let read = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(read.snips.map(\.listID), [SnipList.inbox.id], table)
      XCTAssertFalse(read.lists.contains { $0.id == list.id }, table)
    }
  }

  /// SwiftData crashes on the missing ID, so an unreadable value in another row must not send the
  /// read there.
  func testAMissingIDIsFoundBesideAnotherUnreadableRow() async throws {
    let (creator, client) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let table = SyncTable.entity.rawValue
    try StoreSQL.run([
      "UPDATE \(table) SET ZDEFERREDMUTATIONDATA = x'7B'",
      "UPDATE \(table) SET ZDOMAINID = NULL WHERE Z_PK = (SELECT MAX(Z_PK) FROM \(table))",
    ], on: client.storeURL)
    try await assertRefused(client, "accepted records") {
      _ = try await client.library.cloudFullStorageSnapshot(namespaceKey: client.namespace.namespaceKey)
    }
  }

  /// Checking reads every key, so a healthy store is checked once and not again after each save.
  func testAHealthyStoreIsCheckedOnce() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let client = try reopened(peer)
    let checks = Mutex(0)
    try await SnipStoreUse.$observer.withValue({ use in
      if use == .rowCheck { checks.withLock { $0 += 1 } }
    }) {
      for text in ["one", "two", "three"] {
        _ = try await client.library.perform(.update(id: client.snipID, content: text,
          attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
        try await client.sync.fetchRemote()
        let sent = try await client.sync.sendPendingUntilSettled()
        XCTAssertTrue(sent.settled)
      }
    }
    XCTAssertEqual(checks.withLock { $0 }, 1)
  }

  // MARK: Helpers

  /// A device that synced a snip and downloaded its file, with an upload folder no row names.
  private func makeClientWithARow(in table: SyncTable) async throws -> AttachmentClient {
    let (_, client) = try await makeSyncedAttachmentClients()
    let snips = try await client.library.checkedSnapshot(sortedBy: .manual).snips
    let attachment = try XCTUnwrap(snips.first?.attachments.first)
    let downloads = CloudAttachmentTransferCoordinator(
      library: client.library, namespace: client.namespace, payloadZone: Self.payloadZone,
      transport: client.transport, maximumCacheBytes: 1_024)
    _ = try await downloads.prepare(attachmentID: attachment.id, for: .open)
    let uploads = try await client.library.cloudAttachmentUploadRoot(
      namespaceKey: client.namespace.namespaceKey.rawValue)
    let unused = uploads.appendingPathComponent(UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: unused, withIntermediateDirectories: true)
    try Data("unused".utf8).write(to: unused.appendingPathComponent("payload"))

    let count = try StoreDump.strings(client.storeURL, "SELECT COUNT(*) FROM \(table.rawValue)")
    if count == ["0"] {
      let container = await client.library.container
      let context = SwiftDataSnipLibrary.makeContext(container: try XCTUnwrap(container))
      context.insert(table.newRow(
        namespaceKey: client.namespace.namespaceKey.rawValue, snipID: client.snipID))
      try context.save()
    }
    return client
  }

  private func assertSyncRefused(_ client: AttachmentClient, _ name: String) async throws {
    let library = client.library, key = client.namespace.namespaceKey
    let steps: [(String, () async throws -> Void)] = [
      ("plan", { _ = try await client.store.pendingChanges() }),
      ("fetch", { try await client.sync.fetchRemote() }),
      ("records", { _ = try await library.cloudFullStorageSnapshot(namespaceKey: key) }),
      ("files", { _ = try await library.cloudAttachmentStorageSnapshot(namespaceKey: key) }),
      ("reconcile files", { _ = try await library.reconcileCloudAttachments(
        namespaceKey: key, metadataZoneName: "data", metadataOwnerName: "owner",
        payloadZoneName: "payload", payloadOwnerName: "owner") }),
      ("file changes", { try await library.commitCloudAttachmentTransitions(namespaceKey: key, transitions: []) }),
      ("sweep downloads", { try await library.sweepCloudAttachmentCache(namespaceKey: key, maximumBytes: 0) }),
      ("clear downloads", { try await library.clearCloudAttachmentCache(namespaceKey: key) }),
      ("queue deletions", { try await library.stageCloudPendingDeletes(namespaceKey: key, values: []) }),
      ("clear checkpoint", { try await library.clearCloudEngineState(namespaceKey: key) }),
    ]
    for (step, run) in steps { try await assertRefused(client, "\(name): \(step)", run) }
  }

  private func assertRefused(
    _ client: AttachmentClient, _ name: String, _ operation: () async throws -> Void
  ) async throws {
    let rows = try StoreDump.lines(client.storeURL)
    let files = try files(beside: client)
    do {
      try await operation()
      XCTFail("\(name) must be refused")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, .invalidStore, "\(name): \(error)")
    }
    XCTAssertEqual(try StoreDump.lines(client.storeURL), rows, "\(name) changed the store")
    XCTAssertEqual(try self.files(beside: client), files, "\(name) changed files")
  }

  private func files(beside client: AttachmentClient) throws -> [String: Data] {
    let store = client.storeURL.lastPathComponent
    var files: [String: Data] = [:]
    for path in try FileManager.default.subpathsOfDirectory(atPath: client.root.path) {
      let url = client.root.appendingPathComponent(path)
      guard !url.lastPathComponent.hasPrefix(store),
        try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
      else { continue }
      files[path] = try Data(contentsOf: url)
    }
    return files
  }
}
