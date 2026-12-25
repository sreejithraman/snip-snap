import CryptoKit
import Foundation
import SwiftData
import XCTest

@testable import SnipSnapCore
@testable import SnipSnapPersistence

/// Throwaway W7 comparison. Applies generated batches and writes what the store then holds.
/// The same seeds run against the old and the new sources, and the two files must be equal.
final class BatchCompare: XCTestCase {
  func testCompare() async throws {
    let environment = ProcessInfo.processInfo.environment
    let out = URL(fileURLWithPath: try XCTUnwrap(environment["BENCH_OUT"]))
    let seeds = Int(environment["BENCH_SEEDS"] ?? "60")!
    FileManager.default.createFile(atPath: out.path, contents: nil)
    let file = try FileHandle(forWritingTo: out)
    var totals: [String: Int] = [:]
    for seed in 0..<seeds {
      var run = CompareRun(seed: UInt64(seed))
      for line in try await run.lines() { file.write(Data((line + "\n").utf8)) }
      totals.merge(run.coverage, uniquingKeysWith: +)
    }
    let text = "COVERAGE " + totals.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    file.write(Data((text + "\n").utf8))
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
  }
}

private struct Random: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
  mutating func below(_ limit: Int) -> Int { Int(next() % UInt64(limit)) }
  mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
  mutating func pick<Value>(_ values: [Value]) -> Value? { values.isEmpty ? nil : values[below(values.count)] }
  mutating func uuid() -> UUID {
    var bytes: [UInt8] = []
    for value in [next(), next()] {
      for index in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(index * 8))) }
    }
    return NSUUID(uuidBytes: bytes) as UUID
  }
}

private struct Expected: Error {}

private extension SwiftDataSnipLibrary {
  func benchEdit(_ edit: @Sendable (ModelContext) throws -> Void) throws {
    let context = Self.makeContext(container: try XCTUnwrap(container))
    try edit(context)
    try context.save()
  }
  func benchPublications() throws -> [(attachmentID: UUID, snipID: UUID, identity: CloudTextStorageIdentity)] {
    let context = Self.makeContext(container: try XCTUnwrap(container))
    return try context.fetch(FetchDescriptor<StoredCloudAttachmentPublication>())
      .map { (attachmentID: $0.attachmentID, snipID: $0.snipID, identity: $0.metadataIdentity) }
      .sorted { $0.attachmentID.uuidString < $1.attachmentID.uuidString }
  }
}

private struct CompareRun {
  let seed: UInt64
  var random: Random
  var coverage: [String: Int] = [:]
  let namespace = CloudSyncNamespaceKey(rawValue: "private|account|compare")
  var missingLists: [UUID] = []
  var sharedRequests: [UUID] = []
  var clock = 0.0

  init(seed: UInt64) {
    self.seed = seed
    random = Random(state: seed &* 7_919 &+ 17)
    missingLists = (0..<3).map { _ in random.uuid() }
    sharedRequests = (0..<3).map { _ in random.uuid() }
  }

  mutating func date() -> Date { clock += 1; return Date(timeIntervalSinceReferenceDate: 700_000_000 + clock) }

  mutating func lines() async throws -> [String] {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("BatchCompare-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("snips.store")
    let store = try SwiftDataSnipLibrary(storeURL: url)
    var lines: [String] = []
    for step in 0..<16 {
      if step > 1 { try await editLocally(store) }
      let (batch, kinds) = try await makeBatch(store, step: step)
      var result: String
      do {
        try await store.stageCloudFullBatch(batch)
        if random.chance(12) {
          let before = try dump(url)
          let failing = try SwiftDataSnipLibrary(storeURL: url, afterMutationBeforeSave: { throw Expected() })
          do { _ = try await failing.commitCloudFullBatch(batch); XCTFail("Expected a failed save") }
          catch is Expected { coverage["failed-save", default: 0] += 1 }
          catch { coverage["failed-before-save", default: 0] += 1 }
          let after = try dump(url)
          XCTAssertEqual(after, before)
        }
        _ = try await store.commitCloudFullBatch(batch)
        result = "applied"
        for kind in kinds { coverage[kind, default: 0] += 1 }
      } catch {
        result = "error \(error)"
      }
      coverage["outcome:\(result)", default: 0] += 1
      let rows = try dump(url)
      let tables = Dictionary(grouping: rows) { String($0.prefix { $0 != " " }) }
      let digests = tables.sorted { $0.key < $1.key }.map { table, rows in
        "\(table):\(rows.count):" + SHA256.hash(data: Data(rows.joined(separator: "\n").utf8)).prefix(6)
          .map { String(format: "%02x", $0) }.joined()
      }
      lines.append("seed=\(seed) step=\(step) items=\(batch.items.count) \(result) \(digests.joined(separator: " "))")
      if step == 15 { lines += rows.map { "seed=\(seed) row \($0)" } }
    }
    return lines
  }

  private func dump(_ url: URL) throws -> [String] {
    try StoreDump.lines(url, blob: { data in
      guard let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed),
        let sorted = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
      else { return data.base64EncodedString() }
      return String(decoding: sorted, as: UTF8.self)
    }).map { line in
      guard line.hasPrefix("ZSTOREDCLOUDFULLBATCHRECEIPT") else { return line }
      return line.split(separator: " ").filter { !$0.hasPrefix("ZCREATEDAT=") }.joined(separator: " ")
    }.sorted()
  }

  /// Edits, deletes and attaches files the way the app would between batches.
  private mutating func editLocally(_ store: SwiftDataSnipLibrary) async throws {
    let snips = try await store.checkedSnapshot(sortedBy: .manual).snips.sorted { $0.id.uuidString < $1.id.uuidString }
    let namespaceKey = namespace.rawValue
    if random.chance(30), let snip = random.pick(snips) {
      let when = date()
      let id = snip.id
      try await store.benchEdit { context in
        for row in try context.fetch(FetchDescriptor<StoredSnipRecord>(predicate: #Predicate { $0.id == id })) {
          row.content += " edited here"
          row.updatedAt = when
        }
      }
    }
    if random.chance(30), let snip = random.pick(snips) {
      let id = snip.id
      try await store.benchEdit { context in
        for row in try context.fetch(FetchDescriptor<StoredSnipRecord>()) where row.id == id { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<StoredLibraryMetadataRecord>())
        where row.domainID == id && row.kind == "snip" { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<StoredSnipAttachmentReference>())
        where row.snipID == id { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<StoredCloudAttachmentPublication>())
        where row.snipID == id { _ = row.lifecycle.removeLocally() }
        try context.setSnipPinnedAt(nil, id: id)
        try context.setSnipDoneAt(nil, id: id)
      }
      coverage["local-delete", default: 0] += 1
    }
    if random.chance(60), let owner = random.pick(snips) {
      let attachmentID = random.uuid()
      let downloaded = random.chance(75)
      let sharer = random.chance(40) ? random.pick(snips.filter { $0.id != owner.id }) : nil
      let payload = CloudTextStorageIdentity(zoneName: "payload", ownerName: "owner", recordName: "p-\(attachmentID)")
      let metadata = CloudTextStorageIdentity(zoneName: "data", ownerName: "owner",
        recordName: "a-\(attachmentID.uuidString.lowercased())")
      let path = downloaded ? "CloudDownloads/\(attachmentID.uuidString)/file" : "\(attachmentID.uuidString)/file"
      try await store.benchEdit { context in
        context.insert(StoredAttachmentRecord(SnipAttachment(id: attachmentID, fileName: "file",
          relativePath: path, contentType: nil, byteCount: 4)))
        context.insert(StoredSnipAttachmentReference(snipID: owner.id, attachmentID: attachmentID,
          position: owner.attachments.count))
        if let sharer {
          context.insert(StoredSnipAttachmentReference(snipID: sharer.id, attachmentID: attachmentID,
            position: sharer.attachments.count))
        }
        let row = StoredCloudAttachmentPublication(namespaceKey: namespaceKey, attachmentID: attachmentID,
          snipID: owner.id, position: owner.attachments.count, fileName: "file", contentType: nil, byteCount: 4,
          sha256: Data("hash".utf8), sourceRelativePath: nil, metadataIdentity: metadata, payloadIdentity: payload)
        row.lifecycle = .remoteAttachment(payloadIdentity: payload,
          metadataRecord: CloudAttachmentAcceptedRecord(shadowData: Data("m".utf8), systemFields: Data("s".utf8)))
        context.insert(row)
      }
      coverage[sharer == nil ? "attached" : "attached-shared", default: 0] += 1
    }
  }

  private mutating func makeBatch(
    _ store: SwiftDataSnipLibrary, step: Int
  ) async throws -> (CloudFullBatchCommit, [String]) {
    let local = try await store.checkedSnapshot(sortedBy: .manual)
    let stored = try await store.cloudFullStorageSnapshot(namespaceKey: namespace)
    let publications = try await store.benchPublications()
    let snips = local.snips.sorted { $0.id.uuidString < $1.id.uuidString }
    let lists = local.lists.sorted { $0.id.uuidString < $1.id.uuidString }
    let entities = (stored.readyEntities + stored.deferredEntities)
      .sorted { $0.identity.key < $1.identity.key }
    let entityByReference = Dictionary(uniqueKeysWithValues: entities.map { ($0.reference, $0) })
    let localIDs = Set(snips.map(\.id))
    var used: Set<UUID> = []
    var items: [CloudFullBatchItem] = []
    var kinds: [String] = []
    var reviews: [CloudRecoveryReviewInput] = []
    var transitions: [CloudAttachmentTransition] = []
    var repairs: [CloudFullGraphRepair] = []
    var arrivingLists: Set<UUID> = []
    var goneLists: Set<UUID> = []

    func input(_ kind: CloudEntityKind, _ id: UUID, list: UUID?, tag: UInt64) -> CloudAcceptedEntityInput {
      let current = entityByReference[CloudEntityReference(kind: kind, domainID: id)]
      return CloudAcceptedEntityInput(
        reference: CloudEntityReference(kind: kind, domainID: id),
        identity: current?.identity ?? CloudTextStorageIdentity(zoneName: "data", ownerName: "owner",
          recordName: "\(kind.rawValue)-\(id.uuidString.lowercased())"),
        schemaVersion: 2, acceptedData: Data("accepted-\(tag)".utf8), presenceData: Data("p".utf8),
        shadowData: Data("shadow-\(tag)".utf8), systemFields: Data("system-\(tag)".utf8), dependencyListID: list)
    }
    func item(
      _ value: CloudAcceptedEntityInput, action: CloudAcceptedAction = .upsert,
      _ precondition: CloudLocalPrecondition, _ mutation: CloudFullLocalMutation,
      conflict: CloudConflictInput? = nil, quarantine: CloudQuarantineInput? = nil
    ) -> CloudFullBatchItem {
      let current = action == .quarantine ? nil : entityByReference[value.reference]
      return CloudFullBatchItem(accepted: value, acceptedAction: action,
        expectedLocalRevision: current?.localRevision, expectedSystemFields: current?.systemFields,
        localPrecondition: precondition, localMutation: mutation, conflict: conflict, quarantine: quarantine)
    }

    let count = step == 0 ? 12 : 1 + random.below(10)
    for _ in 0..<count {
      let tag = random.next()
      let open = snips.filter { !used.contains($0.id) }
      let choice = step == 0 ? (random.chance(25) ? 60 : 0) : random.below(100)
      switch choice {
      case 0..<18:
        let id = random.uuid()
        used.insert(id)
        let list = random.chance(20) ? random.pick(missingLists)! : random.pick(lists)!.id
        let mutation = content(id: id, list: list, tag: tag)
        kinds.append("new-snip")
        items.append(item(input(.snip, id, list: list, tag: tag), .requireMissing, .upsertSnip(mutation)))
      case 18..<36:
        guard let snip = random.pick(open) else { continue }
        used.insert(snip.id)
        let list = random.chance(30) ? random.pick(lists)!.id : snip.listID
        var expected = CloudLocalSnipMutation(snip)
        if random.chance(4) { expected = content(id: snip.id, list: list, tag: 1); kinds.append("stale") }
        var conflict: CloudConflictInput?
        if random.chance(35) {
          let key = "c-\(snip.id)-\(random.below(2))"
          var recovery: SnipRecoveryRecord?
          if random.chance(60) {
            var copy = snip
            copy = Snip(id: random.uuid(), requestID: random.uuid(), createdAt: snip.createdAt,
              content: copy.content, origin: copy.origin)
            recovery = .snip(RecoveredSnip(id: copy.id, currentSnipID: snip.id, recovered: copy, conflictingFields: [.text]))
          }
          conflict = CloudConflictInput(key: key, reference: CloudEntityReference(kind: .snip, domainID: snip.id),
            format: .snipMergeV1, payload: Data("{\"v\":\(random.below(8) == 0 ? 2 : 1)}".utf8), recovery: recovery)
          kinds.append(recovery == nil ? "conflict" : "conflict-review")
        }
        kinds.append("update-snip")
        items.append(item(input(.snip, snip.id, list: list, tag: tag), .exactSnip(expected),
          .upsertSnip(content(id: snip.id, list: list, tag: tag)), conflict: conflict))
      case 36..<44:
        guard let snip = random.pick(open) else { continue }
        used.insert(snip.id)
        kinds.append("acknowledge")
        items.append(item(input(.snip, snip.id, list: snip.listID, tag: tag),
          random.chance(50) ? .none : .exactSnip(CloudLocalSnipMutation(snip)), .none))
      case 44..<52:
        guard let entity = random.pick(entities.filter {
          $0.reference.kind == .snip && !localIDs.contains($0.reference.domainID) && !used.contains($0.reference.domainID)
        }) else { continue }
        let id = entity.reference.domainID
        used.insert(id)
        let list = random.chance(80) ? random.pick(lists)!.id : entity.dependencyListID ?? SnipList.inboxID
        if random.chance(70) {
          kinds.append("restore-snip")
          items.append(item(input(.snip, id, list: list, tag: tag), .requireMissing,
            .upsertSnip(content(id: id, list: list, tag: tag))))
        } else if random.chance(50) {
          kinds.append("keep-missing")
          let marker = CloudConflictInput(key: "d-\(id)", reference: entity.reference, format: .snipMergeV1,
            payload: Data("{\"localWasDeleted\":true}".utf8))
          items.append(item(input(.snip, id, list: list, tag: tag), .requireMissing, .none, conflict: marker))
        } else {
          kinds.append("remove-missing")
          items.append(item(input(.snip, id, list: list, tag: tag), action: .remove, .requireMissing, .none))
        }
      case 52..<60:
        let quarantineID = random.uuid()
        let reference = CloudEntityReference(kind: .snip, domainID: quarantineID)
        let value = input(.snip, quarantineID, list: SnipList.inboxID, tag: tag)
        kinds.append("quarantine")
        items.append(item(value, action: .quarantine, .none, .none, quarantine: CloudQuarantineInput(
          key: "q-\(random.below(40))", reference: reference, identity: value.identity, payload: Data("q".utf8))))
      case 60..<68:
        let absent = missingLists.filter { id in !lists.contains { $0.id == id } && !used.contains(id) }
        let id = random.chance(50) ? random.pick(absent) ?? random.uuid() : random.uuid()
        used.insert(id)
        arrivingLists.insert(id)
        kinds.append("new-list")
        items.append(item(input(.list, id, list: nil, tag: tag), .requireMissing, .upsertList(list(id: id, tag: tag))))
      case 68..<74:
        guard let current = random.pick(lists.filter { $0.id != SnipList.inboxID && !used.contains($0.id) }) else { continue }
        used.insert(current.id)
        arrivingLists.insert(current.id)
        kinds.append("update-list")
        items.append(item(input(.list, current.id, list: nil, tag: tag), .exactList(CloudLocalListMutation(current)),
          .upsertList(list(id: current.id, tag: tag))))
      case 74..<79:
        guard let current = random.pick(lists.filter {
          $0.id != SnipList.inboxID && !used.contains($0.id)
            && entityByReference[CloudEntityReference(kind: .list, domainID: $0.id)] != nil
        }) else { continue }
        let moved = snips.filter { $0.listID == current.id }
        guard used.isDisjoint(with: moved.map(\.id)) || random.chance(20) else { continue }
        used.insert(current.id)
        goneLists.insert(current.id)
        used.formUnion(moved.map(\.id))
        kinds.append(moved.isEmpty ? "remove-list" : "remove-list-moving")
        items.append(item(input(.list, current.id, list: nil, tag: tag), action: .remove, .exactList(CloudLocalListMutation(current)),
          moved.isEmpty ? .removeList(current.id)
            : .removeListAndMoveSnips(list: CloudLocalListMutation(current), snips: moved.map(CloudLocalSnipMutation.init))))
      case 79..<97:
        guard let snip = random.pick(open.filter {
          entityByReference[CloudEntityReference(kind: .snip, domainID: $0.id)] != nil
        }) else { continue }
        used.insert(snip.id)
        let value = input(.snip, snip.id, list: snip.listID, tag: tag)
        if random.chance(30) {
          let recovered = Snip(id: random.uuid(), requestID: random.uuid(), createdAt: snip.createdAt,
            updatedAt: snip.updatedAt, content: snip.content, origin: snip.origin, source: snip.source,
            isDone: snip.isDone, doneAt: snip.doneAt, pinnedAt: snip.pinnedAt, manualSortKey: snip.manualSortKey,
            attachments: snip.attachments)
          kinds.append("recover-snip")
          reviews.append(CloudRecoveryReviewInput(conflictKey: "r-\(snip.id)", recovery: .snip(RecoveredSnip(
            id: recovered.id, currentSnipID: snip.id, recovered: recovered, conflictingFields: [.text], state: .promoted))))
          items.append(item(value, action: .remove, .exactSnip(CloudLocalSnipMutation(snip)), .recoverDeletedSnip(
            original: CloudLocalSnipMutation(snip), recovered: CloudLocalSnipMutation(recovered),
            attachmentIDs: snip.attachments.map(\.id))))
        } else {
          kinds.append(snip.attachments.isEmpty ? "remove-snip" : "remove-snip-attached")
          items.append(item(value, action: .remove, .exactSnip(CloudLocalSnipMutation(snip)), .removeSnip(snip.id)))
        }
      default:
        // Fails after earlier items were applied, or before any was.
        let id = random.uuid()
        if random.chance(50) {
          items.append(item(input(.snip, id, list: nil, tag: tag), .requireMissing,
            .upsertSnip(content(id: id, list: SnipList.inboxID, tag: tag))))
        } else if let first = items.first {
          items.append(first)
        }
      }
    }
    if random.chance(35), let row = random.pick(publications) {
      kinds.append("attachment-deleted")
      transitions.append(.remoteMetadataDeleted(metadataIdentity: row.identity))
    }
    if random.chance(35), let snip = random.pick(snips) {
      let known = random.chance(50) ? random.pick(publications.filter { row in
        !transitions.contains(.remoteMetadataDeleted(metadataIdentity: row.identity))
      }) : nil
      let id = known?.attachmentID ?? random.uuid()
      kinds.append(known == nil ? "attachment-new" : "attachment-moved")
      transitions.append(.remoteMetadataAccepted(
        metadata: CloudAttachmentMetadataValue(attachmentID: id, snipID: snip.id, position: 7, fileName: "fetched",
          contentType: nil, byteCount: 4, sha256: Data("hash".utf8), payloadIdentity: CloudTextStorageIdentity(
            zoneName: "payload", ownerName: "owner", recordName: "p-\(id)")),
        metadataIdentity: known?.identity ?? CloudTextStorageIdentity(zoneName: "data", ownerName: "owner",
          recordName: "a-\(id.uuidString.lowercased())"),
        shadowData: Data("m-\(random.below(1_000))".utf8), systemFields: Data("s2".utf8)))
    }
    for entity in stored.deferredEntities.sorted(by: { $0.identity.key < $1.identity.key }) where random.chance(35) {
      guard case .upsertSnip? = entity.deferredLocalMutation?.mutation, let missing = entity.dependencyListID,
        !used.contains(entity.reference.domainID), !arrivingLists.contains(missing),
        entityByReference[CloudEntityReference(kind: .list, domainID: missing)] == nil || goneLists.contains(missing)
      else { continue }
      kinds.append("graph-repair")
      repairs.append(CloudFullGraphRepair(snipID: entity.reference.domainID, missingListID: missing,
        replacementListID: SnipList.inboxID))
    }
    return (CloudFullBatchCommit(namespaceKey: namespace.rawValue, batchID: random.uuid(), expectedEngineState: nil,
      nextEngineState: nil, recoveryReviews: reviews, graphRepairs: repairs, attachmentTransitions: transitions,
      items: items), kinds)
  }

  private mutating func content(id: UUID, list: UUID, tag: UInt64) -> CloudLocalSnipMutation {
    let done = random.chance(30)
    return CloudLocalSnipMutation(snipID: id, requestID: random.chance(20) ? random.pick(sharedRequests)! : id,
      createdAt: date(), updatedAt: date(), content: "remote \(tag)", origin: random.chance(20) ? .agent : .quickEntry,
      source: random.chance(20) ? SnipSource(applicationName: "App \(tag % 9)", windowTitle: "W", url: nil) : nil,
      listID: list, isDone: done, doneAt: done && random.chance(70) ? date() : nil,
      pinnedAt: random.chance(25) ? date() : nil, orderKey: .legacy(Int64(tag % 100_000)))
  }

  private func list(id: UUID, tag: UInt64) -> SnipList {
    SnipList(id: id, name: "List \(tag % 5)", systemImage: "tray", position: Int(tag % 50) + 1,
      sortKey: .legacy(Int64(tag % 50) + 1))
  }
}
