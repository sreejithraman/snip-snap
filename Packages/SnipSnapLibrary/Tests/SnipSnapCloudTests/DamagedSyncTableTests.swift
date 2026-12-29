import Foundation
import SnipSnapCore
import SnipSnapTestSupport
import SwiftData
import Synchronization
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// The iCloud sync tables of a damaged store.
enum SyncTable: String, CaseIterable {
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

  var uuids: Set<String> { Set(ids).intersection(["ZSNIPID", "ZBATCHID", "ZDOMAINID", "ZATTACHMENTID"]) }

  func addRowIfEmpty(
    to library: SwiftDataSnipLibrary, at storeURL: URL, namespaceKey: CloudSyncNamespaceKey, snipID: UUID
  ) async throws {
    guard try StoreDump.strings(storeURL, "SELECT COUNT(*) FROM \(rawValue)") == ["0"] else { return }
    let container = await library.container
    let context = SwiftDataSnipLibrary.makeContext(container: try XCTUnwrap(container))
    context.insert(try newRow(namespaceKey: namespaceKey.rawValue, snipID: snipID))
    try context.save()
  }

  private func newRow(namespaceKey: String, snipID: UUID) throws -> any PersistentModel {
    let snip = CloudEntityReference(kind: .snip, domainID: snipID)
    let identity = CloudTextStorageIdentity(
      zoneName: CloudAttachmentTransferTests.dataZone.name,
      ownerName: CloudAttachmentTransferTests.dataZone.ownerName, recordName: "damaged")
    let batchID = UUID()
    return switch self {
    case .text: StoredCloudTextRecord(namespaceKey: namespaceKey, identity: identity, snipID: snipID)
    case .engine: StoredCloudEngineState(namespaceKey: namespaceKey, envelopeData: Data())
    case .staged: StoredCloudStagedBatch(namespaceKey: namespaceKey, batchID: batchID,
      payload: try SwiftDataSnipLibrary.fullBatchData(CloudFullBatchCommit(namespaceKey: namespaceKey,
        batchID: batchID, expectedEngineState: nil, nextEngineState: nil, items: [])))
    case .recovery: StoredCloudRecoveryEvent(namespaceKey: namespaceKey,
      eventKey: SwiftDataSnipLibrary.fullRecoveryEventKey(batchID),
      payload: try CloudWirePayloadEnvelope(format: .fullRecordV1, payload: JSONEncoder().encode(
        CloudFullRecoveryInput(namespaceKey: namespaceKey, batchID: batchID, kind: .deletedListPlacement,
          outboundData: Data(), resultData: Data()))).encoded())
    case .namespace: StoredCloudNamespaceState(namespaceKey: namespaceKey, phase: "active",
      approvedSnipIDs: Data(), excludedSnipIDs: Data(), zoneCreationPending: false)
    case .entity: StoredCloudEntityRecord(namespaceKey: namespaceKey, value: CloudAcceptedEntityInput(
      reference: snip, identity: identity, schemaVersion: 1, acceptedData: Data(), presenceData: Data(),
      shadowData: Data(), systemFields: Data(), dependencyListID: nil), isDeferred: false)
    case .conflict: StoredCloudFullConflict(namespaceKey: namespaceKey, key: "conflict", reference: snip,
      format: .snipMergeV1, payload: Data())
    case .enrollment: StoredCloudFullEnrollment(namespaceKey: namespaceKey, referencesData: Data())
    case .dormant: StoredCloudDormantBaseRecord(namespaceKey: namespaceKey,
      reference: CloudEntityReference(kind: .snip, domainID: UUID()), identity: identity, payload: Data())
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
      let checked = Set(StoredLibraryReader.requiredValues(of: entity).map { "Z" + $0.uppercased() })
      XCTAssertTrue(checked.isSuperset(of: table.ids), table.rawValue)
    }
  }

  func testSyncRefusesARepeatedRowInEverySyncTable() async throws {
    for table in SyncTable.allCases where table != .recovery {
      let client = try await makeClientWithARow(in: table)
      try StoreSQL.duplicateFirstRow(of: table.rawValue, on: client.storeURL)
      try await assertSyncRefused(client, "\(table)")

      // Snips and their files stay usable.
      let edited = try await client.library.perform(.add(
        content: "Added here", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
        attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
      XCTAssertEqual(edited.snapshot.snips.count, 2, "\(table)")
      let attachment = try XCTUnwrap(edited.snapshot.snips.flatMap(\.attachments).first)
      let opened = try await downloads(for: client).prepare(attachmentID: attachment.id, for: .open)
      XCTAssertEqual(try Data(contentsOf: opened).count, Int(attachment.byteCount), "\(table)")
      _ = try await client.library.transferSnapshot(revision: 0)
      print("Repeated row checked: \(table)")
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
        let shown = try await client.library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(shown.snips.map(\.id), [client.snipID], "\(table) \(id): view")
        _ = try await client.library.recoverySnapshot(
          in: SnipRecoveryScope(client.namespace.namespaceKey.rawValue))
        let exported = try await client.library.archive()
        XCTAssertEqual(exported.snips, shown.snips, "\(table) \(id): export")
        // SwiftData crashes on a missing UUID, so an edit that reads that table stops too.
        let delete = { _ = try await client.library.perform(.delete(ids: [client.snipID]), sortedBy: .manual) }
        if table.uuids.contains(id), [.staged, .publication].contains(table) {
          try await assertRefused(client, "\(table) \(id): edit", delete)
        } else {
          try await delete()
        }
        print("Missing ID checked: \(table) \(id)")
        try? FileManager.default.removeItem(at: client.root)
      }
    }
  }

  func testSyncRefusesASecondLinkBetweenASnipAndItsFile() async throws {
    let (creator, client) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let table = "ZSTOREDSNIPATTACHMENTREFERENCE"
    try StoreSQL.duplicateFirstRow(of: table, on: client.storeURL)
    try StoreSQL.run([
      "UPDATE \(table) SET ZID = 'other' WHERE Z_PK = (SELECT MAX(Z_PK) FROM \(table))"
    ], on: client.storeURL)
    try await assertSyncRefused(client, "second link")
  }

  /// A check that can't finish says nothing about the other tables, so nothing may be deleted.
  func testSyncStopsWhenAStoreCannotBeChecked() async throws {
    let client = try await makeClientWithARow(in: .cache)
    defer { try? FileManager.default.removeItem(at: client.root) }
    try StoreSQL.duplicateFirstRow(of: SyncTable.cache.rawValue, on: client.storeURL)
    try StoreSQL.run(["DROP TABLE \(SyncTable.text.rawValue)"], on: client.storeURL)
    let key = client.namespace.namespaceKey
    try await assertRefused(client, "clear downloads", with: .storeUnavailable) {
      try await client.library.clearCloudAttachmentCache(namespaceKey: key)
    }
    try await assertRefused(client, "clear checkpoint", with: .storeUnavailable) {
      try await client.library.clearCloudEngineState(namespaceKey: key)
    }
    try await assertRefused(client, "copy", with: .storeUnavailable) {
      _ = try await client.library.transferSnapshot(revision: 0)
    }
    let shown = try await client.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(shown.snips.map(\.id), [client.snipID])

    let (creator, uncached) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try StoreSQL.run(["DROP TABLE \(SyncTable.text.rawValue)"], on: uncached.storeURL)
    let snips = try await uncached.library.checkedSnapshot(sortedBy: .manual).snips
    let attachment = try XCTUnwrap(snips.first?.attachments.first)
    let opened = try await downloads(for: uncached).prepare(attachmentID: attachment.id, for: .open)
    XCTAssertEqual(try Data(contentsOf: opened).count, Int(attachment.byteCount))
  }

  func testUndoingADeleteIsRefusedWhenARecordItReadsMissesItsID() async throws {
    for table in [SyncTable.entity, .pendingDelete] {
      let client = try await makeClientWithARow(in: table)
      defer { try? FileManager.default.removeItem(at: client.root) }
      try await SyncTable.enrollment.addRowIfEmpty(to: client.library, at: client.storeURL,
        namespaceKey: client.namespace.namespaceKey, snipID: client.snipID)
      let before = try await client.library.checkedSnapshot(sortedBy: .manual)
      _ = try await client.library.perform(.delete(ids: [client.snipID]), sortedBy: .manual)
      try StoreSQL.run(["UPDATE \(table.rawValue) SET ZDOMAINID = NULL"], on: client.storeURL)
      try await assertRefused(client, "\(table): undo") {
        _ = try await client.library.perform(.undoDelete(snips: before.snips), sortedBy: .manual)
      }
      print("Undo checked: \(table)")
    }
  }

  /// A transport that sends only when asked has no gate of its own.
  func testAStoreDamagedJustBeforeAnExplicitSendIsNotSent() async throws {
    var damagedBeforeSending = 0
    for call in 1...4 {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent("ExplicitSend-\(UUID().uuidString)")
      defer { try? FileManager.default.removeItem(at: root) }
      let collection = CloudCollectionDescriptor.fresh(ownerName: "owner")
      let namespace = collection.namespace(cloudScope: "private", accountLineage: "account")
      let persistence = try SwiftDataSyncModePersistence(rootURL: root)
      try await persistence.seedEmptyActiveStore(namespace: namespace.binding)
      let store = try await persistence.snapshot().activeStore
      let storeURL = await persistence.storeFileURL(store)
      try await CloudFullSyncPersistence(
        library: try await persistence.libraryForTransition(storeID: store.id), namespace: namespace,
        dataZone: collection.metadataZone, payloadZone: collection.payloadZone
      ).approveEnrollment(references: [CloudEntityReference(kind: .list, domainID: SnipList.inbox.id)])
      let transport = FakeCloudRecordTransport(server: FakeCloudServer(), namespace: namespace)
      let sends = { @Sendable in
        await transport.events().filter { if case .sent = $0 { true } else { false } }.count
      }
      let callsLeft = Mutex<Int?>(nil)
      let sentAtDamage = Mutex<Int?>(nil)
      let driver = CloudFullRecordCollectionSyncDriver(
        persistence: persistence, makeTransport: { _ in transport },
        beforeRecordWork: { _ in
          let isDue = callsLeft.withLock { left in
            left = left.map { $0 - 1 }
            return left == 0
          }
          guard isDue else { return }
          let sent = await sends()
          sentAtDamage.withLock { $0 = sent }
          try StoreSQL.duplicateFirstRow(of: "ZSTOREDSNIPRECORD", on: storeURL)
        })
      let context = CloudCollectionSyncContext(
        namespace: namespace, metadataZone: collection.metadataZone, payloadZone: collection.payloadZone)
      _ = try await driver.fetch(context)
      _ = try await persistence.activeLibrary().perform(.add(
        content: "Queued", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
        attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
      callsLeft.withLock { $0 = call }
      _ = try? await driver.send(context)
      guard let sent = sentAtDamage.withLock({ $0 }) else { continue }
      let sentAfter = await sends()
      XCTAssertEqual(sentAfter, sent, "Damaged at check \(call)")
      if sent == 0 { damagedBeforeSending += 1 }
    }
    XCTAssertGreaterThan(damagedBeforeSending, 0)
    print("Explicit send checked: \(damagedBeforeSending)")
  }

  /// Backups download files that aren't on this device yet.
  func testAFileStillDownloadsWhenAnotherTableMissesAnID() async throws {
    for table in [SyncTable.entity, .pendingDelete, .conflict] {
      let (creator, client) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      try await table.addRowIfEmpty(to: client.library, at: client.storeURL,
        namespaceKey: client.namespace.namespaceKey, snipID: client.snipID)
      try StoreSQL.run(["UPDATE \(table.rawValue) SET ZDOMAINID = NULL"], on: client.storeURL)
      let shown = try await client.library.checkedSnapshot(sortedBy: .manual)
      let attachment = try XCTUnwrap(shown.snips.first?.attachments.first)
      XCTAssertNil(shown.attachmentURLs[attachment.id], "\(table): the file must need downloading")
      let opened = try await downloads(for: client).prepare(attachmentID: attachment.id, for: .open)
      XCTAssertEqual(try Data(contentsOf: opened).count, Int(attachment.byteCount), "\(table)")
      print("Download checked: \(table)")
    }
  }

  func testQueuedChangesAreNotSentFromAStoreDamagedLater() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("QueuedSend-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let collection = CloudCollectionDescriptor.fresh(ownerName: "owner")
    let namespace = collection.namespace(cloudScope: "private", accountLineage: "account")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: namespace.binding)
    let transport = LifecycleAutomaticTransportProbe(namespace: namespace)
    let driver = CloudFullRecordCollectionSyncDriver(
      persistence: persistence, makeTransport: { _ in transport })
    // The probe can't confirm its own fetch. Only the send gate it is given matters here.
    _ = try? await driver.fetch(CloudCollectionSyncContext(
      namespace: namespace, metadataZone: collection.metadataZone, payloadZone: collection.payloadZone))
    _ = try await persistence.activeLibrary().perform(.add(
      content: "Queued", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
      attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
    let configured = await transport.hasSendGate()
    XCTAssertTrue(configured)
    try await transport.authorizeSend()

    let storeURL = await persistence.storeFileURL(try await persistence.snapshot().activeStore)
    try StoreSQL.duplicateFirstRow(of: "ZSTOREDSNIPRECORD", on: storeURL)
    do {
      try await transport.authorizeSend()
      XCTFail("A damaged store must not send")
    } catch { XCTAssertEqual(error as? SnipLibraryError, .invalidStore, "\(error)") }

    try StoreSQL.removeLastRow(of: "ZSTOREDSNIPRECORD", on: storeURL)
    try await transport.authorizeSend()
  }

  /// Damage that appears while sync runs. Removing it lets the same store sync again.
  func testAFetchedListDeletionRefusesALibraryDamagedAfterItWasStaged() async throws {
    let damages = [
      "ZSTOREDSNIPRECORD", "ZSTOREDLISTRECORD", "ZSTOREDLIBRARYMETADATARECORD", "ZSTOREDSNIPPINRECORD",
    ]
    for table in damages {
      let client = try await makeAttachmentClient(fileNames: ["original"])
      defer { try? FileManager.default.removeItem(at: client.root) }
      let first = try await client.sync.sendPendingUntilSettled()
      XCTAssertTrue(first.settled, table)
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

  /// Reads leave such a row out, so sync would take it for deleted and delete it everywhere.
  func testSyncRefusesARowWithoutARequiredValue() async throws {
    let damages = [
      ("ZSTOREDSNIPRECORD", "ZCONTENT", true), ("ZSTOREDSNIPRECORD", "ZORIGIN", true),
      ("ZSTOREDSNIPRECORD", "ZCREATEDAT", false), ("ZSTOREDLISTRECORD", "ZNAME", true),
      ("ZSTOREDLISTRECORD", "ZSYSTEMIMAGE", true), ("ZSTOREDATTACHMENTRECORD", "ZFILENAME", true),
      ("ZSTOREDSNIPATTACHMENTREFERENCE", "ZID", true), ("ZSTOREDLIBRARYMETADATARECORD", "ZID", false),
      (SyncTable.entity.rawValue, "ZRECORDNAME", false), (SyncTable.publication.rawValue, "ZFILENAME", false),
    ]
    for (table, column, copyIsRefused) in damages {
      let name = "\(table) \(column)"
      let client = try await makeAttachmentClient(fileNames: ["original"])
      defer { try? FileManager.default.removeItem(at: client.root) }
      let created = try await client.library.perform(
        .createList(name: "Work", systemImage: "folder", color: nil), sortedBy: .manual)
      guard case .listCreated(let list) = created.outcome else { return XCTFail("No list") }
      _ = try await client.library.perform(.add(
        content: "In Work", origin: .quickEntry, source: nil, listID: list.id,
        attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
      _ = try await client.library.perform(
        .createList(name: "Empty", systemImage: "folder", color: nil), sortedBy: .manual)
      let sent = try await client.sync.sendPendingUntilSettled()
      XCTAssertTrue(sent.settled, name)
      let before = try await client.library.checkedSnapshot(sortedBy: .manual)

      let row = "Z_PK = (SELECT MAX(Z_PK) FROM \(table))"
      let value = try XCTUnwrap(StoreDump.strings(
        client.storeURL, "SELECT quote(\(column)) FROM \(table) WHERE \(row)").first)
      try StoreSQL.run(["UPDATE \(table) SET \(column) = NULL WHERE \(row)"], on: client.storeURL)
      try await assertSyncRefused(client, name)
      if copyIsRefused {
        try await assertRefused(client, "\(name): copy") {
          _ = try await client.library.transferSnapshot(revision: 0)
        }
      } else {
        let copy = try await client.library.transferSnapshot(revision: 0)
        XCTAssertEqual(copy.snips.map(\.id), before.snips.map(\.id), name)
      }
      // Opening a store replaces a missing order row, so that value could not be put back here.
      let relaunched = copyIsRefused ? try? reopened(client) : nil
      if let relaunched { try await assertSyncRefused(relaunched, "\(name), relaunched") }

      try StoreSQL.run(["UPDATE \(table) SET \(column) = \(value) WHERE \(row)"], on: client.storeURL)
      let resent = try await client.sync.sendPendingUntilSettled()
      XCTAssertTrue(resent.settled, name)
      let deletions = await client.server.acceptedDeletionCount()
      XCTAssertEqual(deletions, 0, name)
      let after = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(after.snips, before.snips, name)
      XCTAssertEqual(after.lists, before.lists, name)
      print("Missing value checked: \(name), reopened: \(relaunched != nil)")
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

  /// The app opens the library again for each edit, which forgets what was checked.
  func testEditsDoNotCheckTheWholeStore() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("EditChecks-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    let library = try await persistence.activeLibrary()
    let checks = Mutex(0)
    try await SnipStoreUse.$observer.withValue({ use in
      if use == .rowCheck { checks.withLock { $0 += 1 } }
    }) {
      for text in ["one", "two", "three"] {
        _ = try await library.perform(.add(
          content: text, origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
          attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
      }
    }
    XCTAssertEqual(checks.withLock { $0 }, 0)
    let shown = try await library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(shown.snips.count, 3)
  }

  /// The command-line tool, another copy of the app or an older version can write to a store this
  /// library has already checked.
  func testAStoreWrittenElsewhereIsCheckedAgain() async throws {
    let (creator, client) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let checks = Mutex(0)
    try await SnipStoreUse.$observer.withValue({ use in
      if use == .rowCheck { checks.withLock { $0 += 1 } }
    }) {
      _ = try await client.store.pendingChanges()
      let first = checks.withLock { $0 }
      _ = try await client.store.pendingChanges()
      XCTAssertEqual(checks.withLock { $0 }, first, "Nothing was written")

      let other = try reopened(client)
      _ = try await other.library.perform(.add(
        content: "Added elsewhere", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
        attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
      let afterWrite = checks.withLock { $0 }
      let pending = try await client.store.pendingChanges()
      XCTAssertFalse(pending.operations.isEmpty)
      XCTAssertEqual(checks.withLock { $0 }, afterWrite + 1, "A healthy write elsewhere")
    }

    try StoreSQL.duplicateFirstRow(of: SyncTable.entity.rawValue, on: client.storeURL)
    try await assertSyncRefused(client, "damaged elsewhere")
    try StoreSQL.removeLastRow(of: SyncTable.entity.rawValue, on: client.storeURL)
    let sent = try await client.sync.sendPendingUntilSettled()
    XCTAssertTrue(sent.settled)
  }

  // MARK: Helpers

  private func downloads(for client: AttachmentClient) -> CloudAttachmentTransferCoordinator {
    CloudAttachmentTransferCoordinator(
      library: client.library, namespace: client.namespace, payloadZone: Self.payloadZone,
      transport: client.transport, maximumCacheBytes: 1_024)
  }

  /// A device that synced a snip and downloaded its file, with an upload folder no row names.
  private func makeClientWithARow(in table: SyncTable) async throws -> AttachmentClient {
    let (_, client) = try await makeSyncedAttachmentClients()
    let snips = try await client.library.checkedSnapshot(sortedBy: .manual).snips
    let attachment = try XCTUnwrap(snips.first?.attachments.first)
    _ = try await downloads(for: client).prepare(attachmentID: attachment.id, for: .open)
    let uploads = try await client.library.cloudAttachmentUploadRoot(
      namespaceKey: client.namespace.namespaceKey.rawValue)
    let unused = uploads.appendingPathComponent(UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: unused, withIntermediateDirectories: true)
    try Data("unused".utf8).write(to: unused.appendingPathComponent("payload"))

    try await table.addRowIfEmpty(
      to: client.library, at: client.storeURL, namespaceKey: client.namespace.namespaceKey, snipID: client.snipID)
    return client
  }

  private func assertSyncRefused(_ client: AttachmentClient, _ name: String) async throws {
    let library = client.library, key = client.namespace.namespaceKey
    let steps: [(String, () async throws -> Void)] = [
      ("plan", { _ = try await client.store.pendingChanges() }),
      ("fetch", { try await client.sync.fetchRemote() }),
      ("records", { _ = try await library.cloudFullStorageSnapshot(namespaceKey: key) }),
      ("reconcile files", { _ = try await library.reconcileCloudAttachments(
        namespaceKey: key, metadataZoneName: Self.dataZone.name, metadataOwnerName: Self.dataZone.ownerName,
        payloadZoneName: Self.payloadZone.name, payloadOwnerName: Self.payloadZone.ownerName) }),
      ("file changes", { try await library.commitCloudAttachmentTransitions(namespaceKey: key, transitions: []) }),
      ("sweep downloads", { try await library.sweepCloudAttachmentCache(namespaceKey: key, maximumBytes: 0) }),
      ("clear downloads", { try await library.clearCloudAttachmentCache(namespaceKey: key) }),
      ("queue deletions", { try await library.stageCloudPendingDeletes(namespaceKey: key, values: []) }),
      ("clear checkpoint", { try await library.clearCloudEngineState(namespaceKey: key) }),
    ]
    for (step, run) in steps { try await assertRefused(client, "\(name): \(step)", run) }
  }

  private func assertRefused(
    _ client: AttachmentClient, _ name: String, with expected: SnipLibraryError = .invalidStore,
    _ operation: () async throws -> Void
  ) async throws {
    let rows = try StoreDump.lines(client.storeURL)
    let files = try files(beside: client)
    do {
      try await operation()
      XCTFail("\(name) must be refused")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, expected, "\(name): \(error)")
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
