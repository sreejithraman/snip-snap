import Foundation
import SnipSnapTestSupport
import SwiftData
import XCTest

@testable import SnipSnapCore
@testable import SnipSnapPersistence

/// A batch reads each table once for all of its records, and still behaves as if every record
/// had read the tables for itself.
final class CloudFullRecordBatchRowsTests: XCTestCase {
  func testABatchMakesTheSameFetchesHoweverManyRecordsItHas() async throws {
    var fetches: [Int: [String: Int]] = [:]
    for count in [10, 60] {
      let world = try World()
      defer { world.remove() }
      let ids = (0..<count).map { _ in UUID() }
      let first = ids.map { world.snip($0, "first") }
      let second = ids.map { world.snip($0, "second") }

      fetches[count, default: [:]]["new"] = try await world.fetches {
        try await world.apply(first.map { world.item($0, .requireMissing, .upsertSnip($0)) })
      }
      fetches[count]?["acknowledged"] = try await world.fetches {
        try await world.apply(first.map { world.item($0, .none, .none, revision: 1) })
      }
      fetches[count]?["changed, with a conflict to review"] = try await world.fetches {
        try await world.apply(zip(first, second).map { old, new in
          world.item(new, .exactSnip(old), .upsertSnip(new), revision: 1, conflict: world.conflict(new, key: "\(new.snipID)"))
        })
      }
      fetches[count]?["removed"] = try await world.fetches {
        try await world.apply(second.map {
          world.item($0, action: .remove, .exactSnip($0), .removeSnip($0.snipID), revision: 1)
        })
      }
      let after = try await world.store.checkedSnapshot(sortedBy: .manual)
      XCTAssertTrue(after.snips.isEmpty)
      XCTAssertEqual(try world.rows("ZSTOREDCLOUDFULLCONFLICT").count, count)
    }
    let small = try XCTUnwrap(fetches[10])
    XCTAssertEqual(small.count, 4)
    XCTAssertTrue(small.values.allSatisfy { $0 > 0 })
    XCTAssertEqual(small, fetches[60])
  }

  func testATableReadsAKeyOnceAndFollowsTheRowsChangedThroughIt() async throws {
    let world = try World()
    defer { world.remove() }
    let stored = UUID(), unsaved = UUID()
    try await world.store.insertRequest(stored)

    let fetches = try await world.fetches {
      let found = try await world.store.requestsFound(stored: stored, unsaved: unsaved)
      XCTAssertEqual(found, [true, false, false, true, false])
    }

    XCTAssertEqual(fetches, 2)
  }

  func testARecordSeesTheConflictAnEarlierRecordInItsBatchStored() async throws {
    let world = try World()
    defer { world.remove() }
    let snips = [world.snip(UUID(), "one"), world.snip(UUID(), "two")]
    let before = try world.rows()

    await world.assertFails(.invalidConflictReplay, snips.map {
      world.item($0, .requireMissing, .upsertSnip($0), conflict: world.conflict($0, key: "same key"))
    })

    XCTAssertEqual(try world.rowsWithoutStagedBatches(), before)
  }

  func testRemovingEverySnipThatSharesADownloadRemovesItOnce() async throws {
    let world = try World()
    defer { world.remove() }
    let snips = (0..<3).map { world.snip(UUID(), "\($0)") }
    try await world.apply(snips.map { world.item($0, .requireMissing, .upsertSnip($0)) })
    let attachment = UUID()
    try await world.store.attach(attachment, to: snips.map(\.snipID))
    func remove(_ snip: CloudLocalSnipMutation) -> CloudFullBatchItem {
      world.item(snip, action: .remove, .exactSnip(snip), .removeSnip(snip.snipID), revision: 1)
    }

    try await world.apply([remove(snips[0])])
    XCTAssertEqual(try world.rows("ZSTOREDATTACHMENTRECORD").count, 1)
    XCTAssertEqual(try world.rows("ZSTOREDSNIPATTACHMENTREFERENCE").count, 2)

    try await world.apply([remove(snips[1]), remove(snips[2])])
    XCTAssertEqual(try world.rows("ZSTOREDATTACHMENTRECORD"), [])
    XCTAssertEqual(try world.rows("ZSTOREDSNIPATTACHMENTREFERENCE"), [])
  }

  /// The attachment's own deletion arrives with the batch and changes the links that decide
  /// whether the last snip to leave takes the download with it.
  func testSnipDeletionsReadAttachmentLinksAfterTheBatchChangesThem() async throws {
    let world = try World()
    defer { world.remove() }
    let early = world.snip(UUID(), "early"), late = world.snip(UUID(), "late")
    let owner = world.snip(UUID(), "owner")
    try await world.apply([early, late, owner].map { world.item($0, .requireMissing, .upsertSnip($0)) })
    let attachment = UUID()
    try await world.store.attach(attachment, to: [early, late, owner].map(\.snipID))
    let metadata = try await world.store.publish(attachment, on: owner.snipID, namespaceKey: world.namespace.rawValue)

    try await world.apply(
      [
        world.item(early, .exactSnip(early), .removeSnip(early.snipID), revision: 1),
        world.item(late, action: .remove, .exactSnip(late), .removeSnip(late.snipID), revision: 1),
      ],
      transitions: [.remoteMetadataDeleted(metadataIdentity: metadata)]
    )

    XCTAssertEqual(try world.rows("ZSTOREDSNIPATTACHMENTREFERENCE"), [])
    XCTAssertEqual(try world.rows("ZSTOREDATTACHMENTRECORD"), [])
  }

  func testAFailurePartwayThroughABatchChangesNothingAndLeavesNothingBehind() async throws {
    let world = try World()
    defer { world.remove() }
    let kept = world.snip(UUID(), "kept"), removed = world.snip(UUID(), "removed")
    try await world.apply([kept, removed].map { world.item($0, .requireMissing, .upsertSnip($0)) })
    let before = try world.rows()
    let edited = world.snip(kept.snipID, "edited"), added = world.snip(UUID(), "added")
    let changes = [
      world.item(edited, .exactSnip(kept), .upsertSnip(edited), revision: 1),
      world.item(added, .requireMissing, .upsertSnip(added), conflict: world.conflict(added, key: "added")),
      world.item(removed, action: .remove, .exactSnip(removed), .removeSnip(removed.snipID), revision: 1),
    ]
    let unplaced = world.snip(UUID(), "no list")

    // The last record is refused only once the others have been applied.
    await world.assertFails(.missingListDependency,
      changes + [world.item(unplaced, .requireMissing, .upsertSnip(unplaced), hasList: false)])
    XCTAssertEqual(try world.rowsWithoutStagedBatches(), before)

    try await world.apply(changes)
    let after = try await world.store.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(Set(after.snips.map(\.content)), ["edited", "added"])
  }

  func testAReviewWhoseStoredIDIsDamagedIsNotStoredAgain() async throws {
    let world = try World()
    defer { world.remove() }
    let snip = world.snip(UUID(), "one")
    let conflict = world.conflict(snip, key: "review")
    let replay = [world.item(snip, .none, .none, revision: 1, conflict: conflict)]
    try await world.apply([world.item(snip, .requireMissing, .upsertSnip(snip), conflict: conflict)])
    try StoreDump.execute(world.url, ["UPDATE ZSTOREDCLOUDRECOVERYEVENT SET ZID = 'damaged'"])
    let events = try world.rows("ZSTOREDCLOUDRECOVERYEVENT")
    XCTAssertEqual(events.count, 1)

    try await world.apply(replay)
    XCTAssertEqual(try world.rows("ZSTOREDCLOUDRECOVERYEVENT"), events)

    // Identical copies are the same review. Copies that differ leave no way to tell which is meant.
    try world.copyRecoveryEvents()
    let copies = try world.rows("ZSTOREDCLOUDRECOVERYEVENT")
    XCTAssertEqual(copies.count, 2)
    try await world.apply(replay)
    XCTAssertEqual(try world.rows("ZSTOREDCLOUDRECOVERYEVENT"), copies)
    try world.changeOneRecoveryEvent()
    let before = try world.rows()
    await world.assertFails(.invalidConflictReplay, replay)
    XCTAssertEqual(try world.rowsWithoutStagedBatches(), before)
  }

  func testAFailedFetchStoredTwiceClearsOnlyWhenEveryCopyIsAccountedFor() async throws {
    let world = try World()
    defer { world.remove() }
    let failed = CloudFullRecoveryInput(namespaceKey: world.namespace.rawValue, batchID: UUID(),
      kind: .retryableFetch, outboundData: Data(), resultData: Data("failed".utf8))
    try await world.store.recordCloudFullRecovery(failed)
    try world.copyRecoveryEvents()
    let copies = try world.rows("ZSTOREDCLOUDRECOVERYEVENT")
    XCTAssertEqual(copies.count, 2)
    try await world.apply([], batchID: failed.batchID, recoveryInputs: [failed])
    XCTAssertEqual(try world.rows("ZSTOREDCLOUDRECOVERYEVENT"), copies)
    let before = try world.rows()
    let snip = world.snip(UUID(), "new")
    let items = [world.item(snip, .requireMissing, .upsertSnip(snip))]
    let removal = CloudFullRecoveryChange(expected: failed, replacement: nil)

    await world.assertFails(.invalidBatchReplay, items, recoveryChanges: [removal])
    XCTAssertEqual(try world.rowsWithoutStagedBatches(), before)

    try world.changeOneRecoveryEvent()
    let differing = try world.rows("ZSTOREDCLOUDRECOVERYEVENT")
    await world.assertFails(.invalidBatchReplay, items, recoveryChanges: [removal, removal])
    XCTAssertEqual(try world.rows("ZSTOREDCLOUDRECOVERYEVENT"), differing)
    XCTAssertEqual(try world.rows("ZSTOREDSNIPRECORD"), [])
  }

  func testTwoStoredRowsForOneListStillStopABatch() async throws {
    let world = try World()
    defer { world.remove() }
    let list = SnipList(id: UUID(), name: "Work", systemImage: "tray", position: 1)
    try await world.apply([world.item(list, .requireMissing, .upsertList(list))])
    let indexes = try StoreDump.strings(world.url,
      "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'ZSTOREDLISTRECORD' AND sql IS NOT NULL")
    XCTAssertFalse(indexes.isEmpty)
    try StoreDump.execute(world.url, indexes.map { "DROP INDEX \"\($0)\"" } + [
      "CREATE TEMP TABLE copies AS SELECT * FROM ZSTOREDLISTRECORD",
      "UPDATE copies SET Z_PK = Z_PK + 1000",
      "INSERT INTO ZSTOREDLISTRECORD SELECT * FROM copies",
    ])
    let before = try world.rows()
    XCTAssertEqual(try world.rows("ZSTOREDLISTRECORD").count, 4)

    let snip = world.snip(UUID(), "new")
    do {
      try await world.apply([world.item(snip, .requireMissing, .upsertSnip(snip))])
      XCTFail("Expected the damaged library to be refused")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, .invalidStore)
    }
    XCTAssertEqual(try world.rowsWithoutStagedBatches(), before)
  }
}

private struct World {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("BatchRows-\(UUID().uuidString)")
  let url: URL
  let store: SwiftDataSnipLibrary
  let namespace = CloudSyncNamespaceKey(rawValue: "private|account-a|batch-rows")

  init() throws {
    url = root.appendingPathComponent("snips.store")
    store = try SwiftDataSnipLibrary(storeURL: url)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  func snip(_ id: UUID, _ content: String) -> CloudLocalSnipMutation {
    CloudLocalSnipMutation(
      snipID: id, requestID: id, createdAt: Date(timeIntervalSince1970: 1),
      updatedAt: Date(timeIntervalSince1970: 2), content: content, origin: .quickEntry, source: nil,
      listID: SnipList.inboxID, isDone: false, pinnedAt: Date(timeIntervalSince1970: 3), orderKey: .legacy(1)
    )
  }

  func item(
    _ snip: CloudLocalSnipMutation, action: CloudAcceptedAction = .upsert,
    _ precondition: CloudLocalPrecondition, _ mutation: CloudFullLocalMutation, revision: UInt64? = nil,
    conflict: CloudConflictInput? = nil, hasList: Bool = true
  ) -> CloudFullBatchItem {
    item(.snip, snip.snipID, list: hasList ? snip.listID : nil, action: action, precondition, mutation,
      revision: revision, conflict: conflict)
  }

  func item(
    _ list: SnipList, _ precondition: CloudLocalPrecondition, _ mutation: CloudFullLocalMutation
  ) -> CloudFullBatchItem {
    item(.list, list.id, list: nil, action: .upsert, precondition, mutation, revision: nil, conflict: nil)
  }

  private func item(
    _ kind: CloudEntityKind, _ id: UUID, list: UUID?, action: CloudAcceptedAction,
    _ precondition: CloudLocalPrecondition, _ mutation: CloudFullLocalMutation, revision: UInt64?,
    conflict: CloudConflictInput?
  ) -> CloudFullBatchItem {
    let systemFields = Data("system".utf8)
    return CloudFullBatchItem(
      accepted: CloudAcceptedEntityInput(
        reference: CloudEntityReference(kind: kind, domainID: id),
        identity: CloudTextStorageIdentity(zoneName: "data", ownerName: "owner", recordName: id.uuidString),
        schemaVersion: 2, acceptedData: Data("accepted".utf8), presenceData: Data(), shadowData: Data("shadow".utf8),
        systemFields: systemFields, dependencyListID: list),
      acceptedAction: action,
      expectedLocalRevision: revision, expectedSystemFields: revision == nil ? nil : systemFields,
      localPrecondition: precondition, localMutation: mutation, conflict: conflict, quarantine: nil
    )
  }

  func conflict(_ snip: CloudLocalSnipMutation, key: String) -> CloudConflictInput {
    let recovered = Snip(content: "kept here", origin: .quickEntry)
    return CloudConflictInput(
      key: key, reference: CloudEntityReference(kind: .snip, domainID: snip.snipID), format: .snipMergeV1,
      payload: Data("conflict".utf8),
      recovery: .snip(RecoveredSnip(id: recovered.id, currentSnipID: snip.snipID, recovered: recovered,
        conflictingFields: [.text])))
  }

  func apply(
    _ items: [CloudFullBatchItem], batchID: UUID = UUID(), recoveryInputs: [CloudFullRecoveryInput] = [],
    recoveryChanges: [CloudFullRecoveryChange] = [], transitions: [CloudAttachmentTransition] = []
  ) async throws {
    let batch = CloudFullBatchCommit(
      namespaceKey: namespace.rawValue, batchID: batchID, expectedEngineState: nil, nextEngineState: nil,
      recoveryInputs: recoveryInputs, recoveryChanges: recoveryChanges, attachmentTransitions: transitions, items: items)
    try await store.stageCloudFullBatch(batch)
    let result = try await store.commitCloudFullBatch(batch)
    XCTAssertEqual(result, .applied)
  }

  func assertFails(
    _ expected: CloudFullStorageError, _ items: [CloudFullBatchItem],
    recoveryChanges: [CloudFullRecoveryChange] = [], line: UInt = #line
  ) async {
    do {
      try await apply(items, recoveryChanges: recoveryChanges)
      XCTFail("Expected \(expected)", line: line)
    } catch {
      XCTAssertEqual(error as? CloudFullStorageError, expected, line: line)
    }
  }

  func copyRecoveryEvents() throws {
    try StoreDump.execute(url, [
      "CREATE TEMP TABLE copies AS SELECT * FROM ZSTOREDCLOUDRECOVERYEVENT",
      "UPDATE copies SET Z_PK = Z_PK + 1000, ZID = ZID || ' copy'",
      "INSERT INTO ZSTOREDCLOUDRECOVERYEVENT SELECT * FROM copies",
    ])
  }

  func changeOneRecoveryEvent() throws {
    try StoreDump.execute(url, ["UPDATE ZSTOREDCLOUDRECOVERYEVENT SET ZPAYLOAD = x'00' WHERE Z_PK > 1000"])
  }

  func fetches(_ work: () async throws -> Void) async throws -> Int {
    try await StoreFetchCounter.count(url, during: work)
  }

  func rows(_ table: String? = nil) throws -> [String] {
    try StoreDump.lines(url).filter { line in table.map { line.hasPrefix("\($0) ") } ?? true }
  }

  /// A refused batch stays staged so that it can be planned again.
  func rowsWithoutStagedBatches() throws -> [String] {
    try rows().filter { !$0.hasPrefix("ZSTOREDCLOUDSTAGEDBATCH ") }
  }
}

private extension SwiftDataSnipLibrary {
  func attach(_ id: UUID, to snipIDs: [UUID]) throws {
    let context = Self.makeContext(container: try XCTUnwrap(container))
    context.insert(StoredAttachmentRecord(SnipAttachment(
      id: id, fileName: "note.txt", relativePath: "CloudDownloads/note.txt", contentType: nil, byteCount: 4)))
    for snipID in snipIDs {
      context.insert(StoredSnipAttachmentReference(snipID: snipID, attachmentID: id, position: 0))
    }
    try context.save()
  }

  func insertRequest(_ id: UUID) throws {
    let context = Self.makeContext(container: try XCTUnwrap(container))
    context.insert(StoredRequestRecord(id: id))
    try context.save()
  }

  /// Looks up a stored key, deletes it, then looks up a new key before, during and after it exists.
  func requestsFound(stored: UUID, unsaved: UUID) throws -> [Bool] {
    let context = Self.makeContext(container: try XCTUnwrap(container))
    let requests = CloudFullBatchRows(context: context, namespaceKey: "none").requests
    var found = [try requests.first(stored) != nil]
    try requests.deleteAll(stored)
    found.append(try requests.first(stored) != nil)
    found.append(try requests.first(unsaved) != nil)
    requests.insert(StoredRequestRecord(id: unsaved))
    found.append(try requests.first(unsaved) != nil)
    try requests.deleteAll(unsaved)
    found.append(try requests.first(unsaved) != nil)
    return found
  }

  func publish(_ id: UUID, on snipID: UUID, namespaceKey: String) throws -> CloudTextStorageIdentity {
    let context = Self.makeContext(container: try XCTUnwrap(container))
    let metadata = CloudTextStorageIdentity(zoneName: "data", ownerName: "owner", recordName: "a-\(id)")
    let payload = CloudTextStorageIdentity(zoneName: "payload", ownerName: "owner", recordName: "p-\(id)")
    let row = StoredCloudAttachmentPublication(
      namespaceKey: namespaceKey, attachmentID: id, snipID: snipID, position: 0, fileName: "note.txt",
      contentType: nil, byteCount: 4, sha256: Data("hash".utf8), sourceRelativePath: nil,
      metadataIdentity: metadata, payloadIdentity: payload)
    row.lifecycle = .remoteAttachment(
      payloadIdentity: payload,
      metadataRecord: CloudAttachmentAcceptedRecord(shadowData: Data("m".utf8), systemFields: Data("s".utf8)))
    context.insert(row)
    try context.save()
    return metadata
  }
}
