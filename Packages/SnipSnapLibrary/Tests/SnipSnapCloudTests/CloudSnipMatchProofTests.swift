import CloudKit
import Foundation
import SnipSnapCore
import SwiftData
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// A plan skips the records an earlier plan proved unchanged. These tests pin that a skip can hide
/// no change, no damage, and no other account's records.
final class CloudSnipMatchProofTests: XCTestCase {
  func testPlansEqualThoseOfAStoreThatRemembersNothing() async throws {
    var planned = 0, settled = 0
    for seed in UInt64(1)...6 {
      var random = SeededRandom(state: seed)
      let fixture = try await MatchFixture(snipCount: 8)
      defer { fixture.remove() }
      for step in 0..<25 {
        let change = try await fixture.randomChange(using: &random)
        let kept = try await fixture.store.pendingChanges()
        let fresh = try await fixture.makeStore().pendingChanges()
        XCTAssertEqual(kept, fresh, "seed \(seed), step \(step), \(change)")
        planned += kept.operations.count
        settled += kept.operations.isEmpty ? 1 : 0
      }
      let proofs = await fixture.store.snipMatches.count
      let accepted = try await fixture.stored().readyEntities.count
      XCTAssertLessThanOrEqual(proofs, accepted, "seed \(seed)")
      XCTAssertGreaterThan(proofs, 0, "seed \(seed)")
    }
    XCTAssertGreaterThan(planned, 0)
    XCTAssertGreaterThan(settled, 0)
  }

  func testOnlyAChangedSnipIsDecodedAgain() async throws {
    let fixture = try await MatchFixture(snipCount: 6)
    defer { fixture.remove() }
    let snip = fixture.snips[2]
    try await assertDecodes(1, by: fixture.store, in: fixture, "nothing changed: only the Inbox list")

    try await fixture.edit(snip.id, "changed here")
    try await assertDecodes(2, by: fixture.store, in: fixture, "one local change")
    let local = try await fixture.store.pendingChanges()
    XCTAssertEqual(local.operations.map(\.id), [.snip(snip.id, in: fixture.zone)])

    try await fixture.edit(snip.id, snip.content)
    let undone = try await fixture.store.pendingChanges()
    XCTAssertEqual(undone.operations.count, 0)
    try await assertDecodes(1, by: fixture.store, in: fixture, "the change was undone")

    var remote = snip
    remote.content = "changed elsewhere"
    try await fixture.accept(remote)
    try await assertDecodes(2, by: fixture.store, in: fixture, "one accepted change")
    let accepted = try await fixture.store.pendingChanges()
    XCTAssertEqual(accepted.operations.map(\.id), [.snip(snip.id, in: fixture.zone)])
  }

  func testAChangeToAMatchedAgentSourceIsUploaded() async throws {
    var snip = Snip(content: "from an agent", origin: .agent, source: SnipSource(applicationName: "",
      agentContext: SnipAgentContext(sessionTitle: "Before", branchName: "main")))
    let fixture = try await MatchFixture(snips: [snip])
    defer { fixture.remove() }

    try await fixture.changeStoredSnip(snip.id) { $0.sourceWindowTitle = "After" }
    snip.source?.agentContext = SnipAgentContext(sessionTitle: "After", branchName: "main")
    let renamed = try await fixture.onlySave(of: snip.id)
    guard case .data(let value)? = renamed.encryptedFields["sourceValue"] else {
      return XCTFail("The renamed session has no source")
    }
    XCTAssertEqual(try JSONDecoder().decode(SnipSource.self, from: value), snip.source)
    XCTAssertEqual(renamed.encryptedFields["sourceState"], .int64(1))

    try await fixture.accept(snip)
    let settled = try await fixture.store.pendingChanges()
    let matched = await fixture.store.snipMatches[snip.id]
    XCTAssertEqual(settled.operations.count, 0)
    XCTAssertNotNil(matched)

    try await fixture.changeStoredSnip(snip.id) {
      $0.sourceApplicationName = nil
      $0.sourceWindowTitle = nil
      $0.sourceURL = nil
    }
    let cleared = try await fixture.onlySave(of: snip.id)
    XCTAssertEqual(cleared.encryptedFields["sourceState"], .int64(0))
    XCTAssertNil(cleared.encryptedFields["sourceValue"])
    XCTAssertTrue(cleared.removedEncryptedFields.contains("sourceValue"))
  }

  func testDamageToAMatchedRecordIsQuarantinedOnTheNextPlan() async throws {
    let fixture = try await MatchFixture(snipCount: 3)
    defer { fixture.remove() }
    for snip in fixture.snips.prefix(2) {
      _ = try await fixture.store.pendingChanges()
      let matched = await fixture.store.snipMatches[snip.id]
      XCTAssertNotNil(matched)
      try await fixture.changeAcceptedRow(snip.id) { $0.shadowData = Data("damaged".utf8) }
      await XCTAssertThrowsErrorAsync { _ = try await fixture.store.pendingChanges() }
      let stored = try await fixture.stored()
      XCTAssertFalse(stored.readyEntities.contains { $0.reference.domainID == snip.id })
      XCTAssertTrue(stored.quarantines.contains { $0.reference.domainID == snip.id })
      // The set-aside record leaves nothing to compare with, so later plans hold the snip. A match
      // must not change that.
      for _ in 1...2 {
        let kept = try await fixture.store.pendingChanges()
        let fresh = try await fixture.makeStore().pendingChanges()
        XCTAssertEqual(kept, fresh)
        XCTAssertFalse(kept.operations.contains { $0.id == .snip(snip.id, in: fixture.zone) })
        let proof = await fixture.store.snipMatches[snip.id]
        XCTAssertNil(proof)
      }
      let later = try await fixture.stored()
      XCTAssertEqual(later.quarantines, stored.quarantines)
    }
  }

  func testARecordThatCannotBeComparedIsHeldAfterThePlanThatFindsIt() async throws {
    let fixture = try await MatchFixture(snipCount: 3)
    defer { fixture.remove() }
    let snip = fixture.snips[0]
    _ = try await fixture.store.pendingChanges()
    let record = try CloudKitRecordMapper.record(for: CloudFullRecordCodec.snipDraft(snip, in: fixture.zone))
    record.encryptedValues["text"] = nil
    let shadow = try CloudRecordShadow.archive(record)
    try await fixture.changeAcceptedRow(snip.id) {
      $0.shadowData = shadow.data
      $0.systemFields = shadow.systemFields
    }
    await XCTAssertThrowsErrorAsync { _ = try await fixture.store.pendingChanges() }
    let stored = try await fixture.stored()
    XCTAssertEqual(stored.quarantines.map(\.reference.domainID), [snip.id])
    for _ in 1...2 {
      let plan = try await fixture.store.pendingChanges()
      XCTAssertFalse(plan.operations.contains { $0.id == .snip(snip.id, in: fixture.zone) })
    }
  }

  func testProofsEndWithTheStoreTheAccountAndTheEngineState() async throws {
    let fixture = try await MatchFixture(snipCount: 4)
    defer { fixture.remove() }
    try await assertDecodes(1, by: fixture.store, in: fixture, "same store")

    let replacement = fixture.makeStore()
    try await assertDecodes(5, by: replacement, in: fixture, "a sync-mode change makes a new store")
    try await assertDecodes(1, by: replacement, in: fixture, "the new store's second plan")

    let account = CloudSyncNamespace(cloudScope: "private", accountLineage: "other account",
      generation: UUID(), zones: [fixture.zone])
    try await fixture.copyAcceptedRows(to: account)
    let other = fixture.makeStore(namespace: account)
    try await assertDecodes(5, by: other, in: fixture, "the same records under another account")
    try await assertDecodes(1, by: other, in: fixture, "the other account's second plan")

    try await fixture.store.clearEngineState()
    try await assertDecodes(5, by: fixture.store, in: fixture, "an engine reset")
  }

  func testAnICloudDataResetDropsEveryProof() async throws {
    let fixture = try await MatchFixture(snipCount: 2)
    defer { fixture.remove() }
    let before = await fixture.store.snipMatches.count
    XCTAssertEqual(before, 2)
    let reset = CloudFetchedBatch(id: UUID(), items: [],
      databaseEvents: [.zoneDeleted(fixture.zone, reason: .purged)], engineState: nil)
    try await fixture.store.stage(.fetched(reset))
    try await fixture.store.applyStaged(reset.id)
    let plan = try await fixture.store.pendingChanges()
    let after = await fixture.store.snipMatches.count
    XCTAssertEqual(plan.operations.count, 0)
    XCTAssertEqual(after, 0)
  }

  func testADeletedSnipLeavesNoProof() async throws {
    let fixture = try await MatchFixture(snipCount: 3)
    defer { fixture.remove() }
    _ = try await fixture.library.perform(.delete(ids: [fixture.snips[0].id]), sortedBy: .manual)
    let plan = try await fixture.store.pendingChanges()
    let proofs = await fixture.store.snipMatches
    XCTAssertEqual(plan.operations.map(\.id), [.snip(fixture.snips[0].id, in: fixture.zone)])
    XCTAssertEqual(Set(proofs.keys), Set(fixture.snips.dropFirst().map(\.id)))
  }

  func testAFileAddedToAMatchedSnipIsUploaded() async throws {
    let fixture = try await MatchFixture(snipCount: 2, syncsFiles: true)
    defer { fixture.remove() }
    let snip = fixture.snips[0]
    let file = fixture.root.appendingPathComponent("note.txt")
    try Data("attached".utf8).write(to: file)
    _ = try await fixture.library.perform(.update(id: snip.id, content: snip.content,
      attachmentURLs: [file], expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)

    let plan = try await fixture.store.pendingChanges()
    XCTAssertEqual(plan.operations.map(\.id.zone), [fixture.payload])
    let fresh = try await fixture.makeStore().pendingChanges()
    XCTAssertEqual(plan, fresh)
    try await assertDecodes(1, by: fixture.store, in: fixture, "the snip itself is unchanged")
  }

  /// A field missing from the proof would hide its edits. Extend the proof when this list changes.
  func testTheProofCoversEveryFieldAPlanCompares() throws {
    var base = CloudSnipMergeFields(
      id: UUID(), requestID: UUID(), createdAt: Date(timeIntervalSince1970: 1), originRaw: "agent",
      text: "text", source: SnipSource(applicationName: "app", windowTitle: "window", url: "url",
        agentContext: SnipAgentContext(sessionTitle: "session", branchName: "branch")),
      isDone: false, pinnedAt: Date(timeIntervalSince1970: 3),
      placement: CloudSnipPlacement(listID: UUID(), orderKey: .legacy(4)),
      updatedAt: Date(timeIntervalSince1970: 5))
    // The initializer never keeps this beside a pin, but every field needs a value to lose.
    base.doneAt = Date(timeIntervalSince1970: 2)
    let source = try XCTUnwrap(base.source), context = try XCTUnwrap(source.agentContext)
    XCTAssertEqual(labels(base), ["id", "requestID", "createdAt", "originRaw", "text", "source",
      "isDone", "doneAt", "pinnedAt", "placement", "updatedAt"])
    XCTAssertEqual(labels(source), ["applicationName", "windowTitle", "url", "agentContext"])
    XCTAssertEqual(labels(context), ["sessionTitle", "branchName"])
    XCTAssertEqual(labels(base.placement), ["listID", "orderKey"])

    let edits: [(String, (inout CloudSnipMergeFields) -> Void)] = [
      ("id", { $0.id = UUID() }),
      ("requestID", { $0.requestID = UUID() }),
      ("createdAt", { $0.createdAt += 0.001 }),
      ("originRaw", { $0.originRaw = "share" }),
      ("text", { $0.text += " " }),
      ("source", { $0.source = nil }),
      ("applicationName", { $0.source?.applicationName = "other" }),
      ("windowTitle", { $0.source?.windowTitle = nil }),
      ("empty windowTitle", { $0.source?.windowTitle = "" }),
      ("url", { $0.source?.url = nil }),
      ("text moved between fields", { $0.originRaw = "agentt"; $0.text = "ext" }),
      ("agentContext", { $0.source?.agentContext = nil }),
      ("sessionTitle", { $0.source?.agentContext?.sessionTitle = "other" }),
      ("branchName", { $0.source?.agentContext?.branchName = nil }),
      ("isDone", { $0.isDone = true }),
      ("doneAt", { $0.doneAt = nil }),
      ("pinnedAt", { $0.pinnedAt = nil }),
      ("listID", { $0.placement.listID = UUID() }),
      ("orderKey", { $0.placement.orderKey = .legacy(5) }),
    ]
    let accepted = acceptedEntity(shadow: "shadow", systemFields: "fields")
    let proof = CloudSnipMatchProof(accepted: accepted, local: base)
    XCTAssertEqual(CloudSnipMatchProof(accepted: accepted, local: base), proof)
    for (name, edit) in edits {
      var changed = base
      edit(&changed)
      XCTAssertNotEqual(CloudSnipMatchProof(accepted: accepted, local: changed), proof, name)
    }
    var titled = base, linked = base
    titled.source = SnipSource(applicationName: "app", windowTitle: "same")
    linked.source = SnipSource(applicationName: "app", url: "same")
    XCTAssertNotEqual(CloudSnipMatchProof(accepted: accepted, local: titled),
      CloudSnipMatchProof(accepted: accepted, local: linked), "a value moved to a missing field")
    for changed in [
      acceptedEntity(shadow: "shadoW", systemFields: "fields"),
      acceptedEntity(shadow: "shadow", systemFields: "fieldS"),
      acceptedEntity(shadow: "shadowf", systemFields: "ields"),
    ] {
      XCTAssertNotEqual(CloudSnipMatchProof(accepted: changed, local: base), proof)
    }
  }

  private func labels(_ value: Any) -> [String] {
    Mirror(reflecting: value).children.compactMap(\.label)
  }

  private func acceptedEntity(shadow: String, systemFields: String) -> CloudAcceptedEntity {
    CloudAcceptedEntity(
      reference: CloudEntityReference(kind: .snip, domainID: SnipList.inboxID),
      identity: CloudTextStorageIdentity(zoneName: "zone", ownerName: "owner", recordName: "record"),
      schemaVersion: 3, acceptedData: Data(), presenceData: Data(), shadowData: Data(shadow.utf8),
      systemFields: Data(systemFields.utf8), dependencyListID: nil, isDeferred: false, localRevision: 1)
  }

  /// Counts the records one plan decodes. The Inbox list is always one of them.
  private func assertDecodes(
    _ expected: Int, by store: CloudFullSyncPersistence, in fixture: MatchFixture, _ message: String
  ) async throws {
    CloudRecordArchiveCounter.start(zoneName: fixture.zone.name)
    _ = try await store.pendingChanges()
    let counts = CloudRecordArchiveCounter.counts(zoneName: fixture.zone.name)
    XCTAssertEqual(counts.decodes, expected, message)
  }
}

private struct SeededRandom: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
  }
}

/// A library that has fetched every record, and a store whose last plan matched them all.
private struct MatchFixture {
  static let now = Date(timeIntervalSince1970: 1_700_000_000)

  let root: URL
  let zone: CloudZoneID
  let payload: CloudZoneID
  let namespace: CloudSyncNamespace
  let syncsFiles: Bool
  let snips: [Snip]
  let library: SwiftDataSnipLibrary
  let store: CloudFullSyncPersistence

  init(snipCount: Int, syncsFiles: Bool = false) async throws {
    try await self.init(
      snips: (0..<snipCount).map { Snip(content: "synced snip \($0)", origin: .quickEntry) },
      syncsFiles: syncsFiles)
  }

  init(snips: [Snip], syncsFiles: Bool = false) async throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSnipMatch-\(UUID())")
    let zone = CloudZoneID(name: "match-\(UUID())", ownerName: "owner")
    let payload = CloudZoneID(name: "payload-\(UUID())", ownerName: "owner")
    let namespace = CloudSyncNamespace(cloudScope: "private", accountLineage: "account",
      generation: UUID(), zones: [zone, payload])
    self.zone = zone
    self.payload = payload
    self.namespace = namespace
    self.syncsFiles = syncsFiles
    self.snips = snips
    library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    store = Self.store(library, namespace, zone, syncsFiles ? payload : nil)
    let server = FakeCloudServer()
    let writer = FakeCloudRecordTransport(server: server, namespace: namespace)
    try await writer.start(state: nil)
    let drafts = try snips.map { try CloudFullRecordCodec.snipDraft($0, in: zone) }
      + [CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: zone)]
    let seeded = try await writer.send(CloudOutboundBatch(
      operations: drafts.map { .save($0) }, zonesToSave: [zone, payload]))
    try await writer.confirmApplied(seeded.id)
    try await CloudFullSyncCoordinator(store: store,
      transport: FakeCloudRecordTransport(server: server, namespace: namespace)).fetchRemote()
    let plan = try await store.pendingChanges()
    let matched = await store.snipMatches.count
    XCTAssertEqual(plan.operations.count, 0)
    XCTAssertEqual(matched, snips.count)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  func makeStore(namespace: CloudSyncNamespace? = nil) -> CloudFullSyncPersistence {
    Self.store(library, namespace ?? self.namespace, zone, syncsFiles ? payload : nil)
  }

  private static func store(
    _ library: SwiftDataSnipLibrary, _ namespace: CloudSyncNamespace, _ zone: CloudZoneID,
    _ payload: CloudZoneID?
  ) -> CloudFullSyncPersistence {
    CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone,
      payloadZone: payload, now: { now })
  }

  func stored() async throws -> CloudFullStorageSnapshot {
    try await library.cloudFullStorageSnapshot(namespaceKey: namespace.namespaceKey)
  }

  /// The one upload the next plan makes, which must be what a store with no memory plans, against the
  /// version iCloud last accepted.
  func onlySave(of id: UUID) async throws -> CloudRecordDraft {
    let kept = try await store.pendingChanges()
    let fresh = try await makeStore().pendingChanges()
    XCTAssertEqual(kept, fresh)
    XCTAssertEqual(kept.operations.map(\.id), [.snip(id, in: zone)])
    guard case .save(let draft)? = kept.operations.first else { throw SnipLibraryError.snipNotFound }
    let accepted = try await stored().readyEntities.first { $0.reference.domainID == id }
    XCTAssertEqual(draft.base?.data, try XCTUnwrap(accepted).shadowData)
    return draft
  }

  func changeStoredSnip(_ id: UUID, _ change: (StoredSnipRecord) -> Void) async throws {
    let context = try await makeContext()
    let row = try context.fetch(FetchDescriptor<StoredSnipRecord>()).first { $0.id == id }
    change(try XCTUnwrap(row))
    try context.save()
  }

  func edit(_ id: UUID, _ content: String) async throws {
    _ = try await library.perform(.update(id: id, content: content, attachmentURLs: nil,
      expectedUpdatedAt: nil, now: Self.now), sortedBy: .manual)
  }

  /// Stores `snip` as the version iCloud last accepted. Does nothing if iCloud has none yet.
  func accept(_ snip: Snip) async throws {
    let snapshot = try CloudKitRecordMapper.snapshot(
      CloudKitRecordMapper.record(for: CloudFullRecordCodec.snipDraft(snip, in: zone)))
    let value = try CloudFullBatchPlanner.acceptedInput(
      CloudFullRecordCodec.snip(from: snapshot), snapshot: snapshot)
    try await changeAcceptedRow(snip.id) { $0.replace(with: value, isDeferred: false) }
  }

  func changeAcceptedRow(
    _ id: UUID, _ change: (StoredCloudEntityRecord) throws -> Void
  ) async throws {
    let context = try await makeContext()
    guard let row = try context.fetch(FetchDescriptor<StoredCloudEntityRecord>())
      .first(where: { $0.domainID == id })
    else { return }
    try change(row)
    try context.save()
  }

  func copyAcceptedRows(to account: CloudSyncNamespace) async throws {
    let accepted = try await stored().readyEntities
    let context = try await makeContext()
    let key = account.namespaceKey.rawValue
    for entity in accepted {
      context.insert(StoredCloudEntityRecord(namespaceKey: key,
        value: CloudFullSyncPersistence.acceptedInput(entity), isDeferred: false))
    }
    let enrollment = try XCTUnwrap(try context.fetch(FetchDescriptor<StoredCloudFullEnrollment>()).first)
    context.insert(StoredCloudFullEnrollment(namespaceKey: key, referencesData: enrollment.referencesData))
    try context.save()
  }

  private func makeContext() async throws -> ModelContext {
    let container = await library.container
    return ModelContext(try XCTUnwrap(container))
  }

  /// One edit here, one change accepted from iCloud, or nothing. Returns its name.
  func randomChange(using random: inout SeededRandom) async throws -> String {
    let local = try await library.checkedSnapshot(sortedBy: .manual)
    guard let snip = local.snips.randomElement(using: &random) else { return "empty library" }
    let texts = ["synced snip 0", "synced snip 1", "other", "another"]
    let text = texts.randomElement(using: &random)!
    let flag = Bool.random(using: &random)
    let command: SnipLibraryCommand
    switch Int.random(in: 0..<11, using: &random) {
    case 0, 1:
      try await edit(snip.id, text)
      return "edit"
    case 2, 3, 4:
      try await accept(snip)
      return "accept the local version"
    case 5:
      var remote = snip
      remote.content = text
      try await accept(remote)
      return "accept another version"
    case 6: command = .setDone(ids: [snip.id], done: flag)
    case 7: command = .setPinned(ids: [snip.id], pinned: flag)
    case 8:
      command = local.snips.count > 3 ? .delete(ids: [snip.id])
        : .add(content: text, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
          attachmentURLs: [], requestID: UUID(), now: Self.now)
    case 9:
      let list = local.lists.randomElement(using: &random)?.id ?? SnipList.inboxID
      command = local.lists.count < 3
        ? .createList(name: "List \(local.lists.count)", systemImage: "folder")
        : .place(ids: [snip.id], in: list, before: nil, basedOn: .manual)
    default: return "nothing"
    }
    _ = try await library.perform(command, sortedBy: .manual)
    return "\(command)"
  }
}
