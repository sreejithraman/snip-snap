import Foundation
import SnipSnapCore
import SnipSnapTestSupport
import SwiftData
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// Another device edits a snip and moves it to a new list that this device can't read yet. The
/// change waits for the list, but its review can be settled before the list arrives.
final class CloudReviewWaitingForListTests: XCTestCase {
  private enum Arrival { case listAlone, listAndSnip, listMissing }

  private let namespace = CloudSyncNamespace(
    cloudScope: "private", accountLineage: "account",
    generation: UUID(uuidString: "cdcdcdcd-cdcd-cdcd-cdcd-cdcdcdcdcdcd")!,
    zones: [CloudZoneID(name: "SnipSnap", ownerName: "owner")]
  )
  private var zone: CloudZoneID { namespace.zones.first! }
  private var scope: SnipRecoveryScope { SnipRecoveryScope(rawValue: namespace.namespaceKey.rawValue) }
  private let mine = "typed on this device"
  private let theirs = "typed on the first device"

  private struct Device {
    let url: URL
    let library: SwiftDataSnipLibrary
    let store: CloudFullSyncPersistence
    let transport: FakeCloudRecordTransport
    let coordinator: CloudFullSyncCoordinator
  }

  private struct Waiting {
    let server: FakeCloudServer
    let first: Device
    let second: Device
    let snipID: UUID
    let listID: UUID
    let listRecord: CloudRecordSnapshot
    let review: RecoveredSnip
    var sharedListID: UUID?
  }

  func testUseRecoveredSurvivesTheListArrivingAlone() async throws {
    try await assertChoice(.useRecovered, arrival: .listAlone, keeps: [mine])
  }

  func testUseRecoveredSurvivesTheListAndSnipArrivingTogether() async throws {
    try await assertChoice(.useRecovered, arrival: .listAndSnip, keeps: [mine])
  }

  func testUseRecoveredSurvivesAFullFetchWithoutTheList() async throws {
    try await assertChoice(.useRecovered, arrival: .listMissing, keeps: [mine])
  }

  func testAnEditedVersionSurvivesTheListArriving() async throws {
    var edited = Snip(content: "both, combined", origin: .quickEntry)
    edited.listID = SnipList.inbox.id
    try await assertChoice(.editSnip(edited), arrival: .listAlone, keeps: ["both, combined"])
  }

  func testKeepCurrentKeepsTheOtherDevicesVersion() async throws {
    try await assertChoice(.keepCurrent, arrival: .listAlone, keeps: [theirs])
  }

  func testKeepBothKeepsBothVersions() async throws {
    try await assertChoice(.keepBoth, arrival: .listAlone, keeps: [theirs, mine])
  }

  func testTheReviewShowsTheVersionThatWaitsForTheList() async throws {
    let waiting = try await makeWaitingReview()
    let recovery = try await waiting.second.library.recoverySnapshot(in: scope)
    let library = try await waiting.second.library.checkedSnapshot(sortedBy: .manual)
    let current = recovery.currentSnip(for: waiting.review, in: library.snips)
    XCTAssertEqual(current?.content, theirs)
    XCTAssertEqual(library.snips.map(\.content), [mine], "The library doesn't change until the list arrives")

    _ = try await waiting.second.library.resolveRecovery(
      waiting.review.id, in: scope, choice: .useRecovered,
      expectation: SnipRecoveryExpectation(record: .snip(waiting.review), currentSnip: current))
    let settled = try await waiting.second.library.recoverySnapshot(in: scope)
    XCTAssertEqual(settled, .empty)
  }

  func testTheReviewSurvivesARestart() async throws {
    let waiting = try await makeWaitingReview()
    let reopened = try makeDevice(waiting.second.url, server: waiting.server)
    let recovery = try await reopened.library.recoverySnapshot(in: scope)
    let library = try await reopened.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(recovery.pendingSnips, [waiting.review])
    XCTAssertEqual(recovery.currentSnip(for: waiting.review, in: library.snips)?.content, theirs)

    _ = try await reopened.library.resolveRecovery(waiting.review.id, in: scope, choice: .useRecovered)
    try await reopened.store.applyStaged(try await stageList(waiting))
    try await syncAll(waiting)
    try await assertTexts([mine], in: waiting)
  }

  func testTheChoiceReachesADeviceThatGotTheListFirst() async throws {
    let waiting = try await makeWaitingReview()
    let thirdURL = waiting.second.url.deletingLastPathComponent().appendingPathComponent("third.store")
    let third = try makeDevice(thirdURL, server: waiting.server)
    try await sync(third)
    let before = try await third.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(before.snips.map(\.content), [theirs])
    XCTAssertEqual(before.snips.map(\.listID), [waiting.listID])

    try await settle(waiting, choice: .useRecovered, arrival: .listAlone)
    try await assertTexts([mine], in: waiting)
    try await sync(third)
    let after = try await third.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(after.snips.map(\.content), [mine])
    XCTAssertEqual(after.snips.map(\.listID), [waiting.listID])
  }

  func testKeepCurrentShowsTheOtherDevicesVersionRightAway() async throws {
    let waiting = try await makeWaitingReview()
    let settled = try await waiting.second.library.resolveRecovery(
      waiting.review.id, in: scope, choice: .keepCurrent)
    XCTAssertEqual(settled.snips.map(\.content), [theirs])
    XCTAssertEqual(settled.snips.map(\.listID), [SnipList.inbox.id], "The snip can't move until its list is here")
  }

  func testKeepBothShowsBothVersionsRightAway() async throws {
    let waiting = try await makeWaitingReview()
    let settled = try await waiting.second.library.resolveRecovery(
      waiting.review.id, in: scope, choice: .keepBoth)
    XCTAssertEqual(settled.snips.map(\.content).sorted(), [theirs, mine].sorted())
  }

  func testAnEditBackToTheFirstTextAfterAChoiceIsKept() async throws {
    let waiting = try await makeWaitingReview()
    _ = try await waiting.second.library.resolveRecovery(
      waiting.review.id, in: scope,
      choice: .editSnip(Snip(content: "both, combined", origin: .quickEntry)))
    try await edit(waiting.snipID, to: mine, on: waiting.second)
    try await waiting.second.store.applyStaged(try await stageList(waiting))
    try await syncAll(waiting)
    try await assertTexts([mine], in: waiting)
  }

  /// Another edit reaches this device after the review was shown.
  func testAChoiceIsRefusedWhenANewerVersionArrived() async throws {
    let waiting = try await makeWaitingReview()
    let library = try await waiting.second.library.checkedSnapshot(sortedBy: .manual)
    let shown = try await waiting.second.library.recoverySnapshot(in: scope)
      .currentSnip(for: waiting.review, in: library.snips)
    try await edit(waiting.snipID, to: "typed later", on: waiting.first)
    try await sync(waiting.first)
    await waiting.second.transport.failNextFetchedItem(waiting.listRecord.id, failure: .networkUnavailable)
    try? await waiting.second.coordinator.fetchRemote()

    do {
      _ = try await waiting.second.library.resolveRecovery(
        waiting.review.id, in: scope, choice: .useRecovered,
        expectation: SnipRecoveryExpectation(record: .snip(waiting.review), currentSnip: shown))
      XCTFail("The choice was made against an older version")
    } catch SnipLibraryError.recoveryChanged {}
    let reviews = try await waiting.second.library.recoverySnapshot(in: scope).pendingSnips
    XCTAssertEqual(reviews, [waiting.review])
  }

  func testAnEditMadeWhileWaitingIsTheCurrentVersion() async throws {
    let waiting = try await makeWaitingReview()
    try await edit(waiting.snipID, to: "typed while waiting", on: waiting.second)
    let recovery = try await waiting.second.library.recoverySnapshot(in: scope)
    let library = try await waiting.second.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(
      recovery.currentSnip(for: waiting.review, in: library.snips)?.content, "typed while waiting")

    try await settle(waiting, choice: .keepCurrent, arrival: .listAlone)
    try await assertTexts(["typed while waiting"], in: waiting)
  }

  /// The list was fetched before the choice, but not applied yet.
  func testAChoiceMadeAfterTheListIsStagedIsKept() async throws {
    let waiting = try await makeWaitingReview()
    let arrival = try await stageList(waiting)
    try await matchStagedSnipToStoredRecord(waiting)
    _ = try await waiting.second.library.resolveRecovery(waiting.review.id, in: scope, choice: .useRecovered)
    try await waiting.second.store.applyStaged(arrival)
    try await syncAll(waiting)
    try await assertTexts([mine], in: waiting)
  }

  func testUseRecoveredKeepsTheListChosenHere() async throws {
    let waiting = try await makeWaitingReview(movesHereToo: true)
    XCTAssertEqual(waiting.review.conflictingFields, [.text, .placement])
    try await settle(waiting, choice: .useRecovered, arrival: .listAlone)
    try await assertTexts([mine], in: waiting)
    try await assertList(waiting.sharedListID, in: waiting)
  }

  func testUseRecoveredKeepsItsListWhenTheOtherListNeverArrives() async throws {
    let waiting = try await makeWaitingReview(movesHereToo: true)
    try await settle(waiting, choice: .useRecovered, arrival: .listMissing)
    try await assertTexts([mine], in: waiting)
    try await assertList(waiting.sharedListID, in: waiting)
  }

  func testKeepCurrentMovesToTheListThatArrives() async throws {
    let waiting = try await makeWaitingReview(movesHereToo: true)
    try await settle(waiting, choice: .keepCurrent, arrival: .listAlone)
    try await assertTexts([theirs], in: waiting)
    try await assertList(waiting.listID, in: waiting)
  }

  func testTheChosenListCanBeDeletedBeforeTheOtherListArrives() async throws {
    let waiting = try await makeWaitingReview(movesHereToo: true)
    let sharedID = try XCTUnwrap(waiting.sharedListID)
    _ = try await waiting.second.library.resolveRecovery(waiting.review.id, in: scope, choice: .useRecovered)

    _ = try await waiting.first.library.perform(.deleteList(id: sharedID), sortedBy: .manual)
    try await sync(waiting.first)
    let deletion = CloudFetchedBatch(
      id: UUID(), items: [.deleted(.list(sharedID, in: zone))],
      engineState: try await waiting.second.store.loadEngineState())
    try await waiting.second.store.stage(.fetched(deletion))
    try await waiting.second.store.applyStaged(deletion.id)

    try await waiting.second.store.applyStaged(try await stageList(waiting))
    try await syncAll(waiting)
    try await assertTexts([mine], in: waiting)
    try await assertList(SnipList.inbox.id, in: waiting)
  }

  func testOneFetchCanDeleteTheChosenListAndBringTheOther() async throws {
    let waiting = try await makeWaitingReview(movesHereToo: true)
    let sharedID = try XCTUnwrap(waiting.sharedListID)
    _ = try await waiting.second.library.resolveRecovery(waiting.review.id, in: scope, choice: .useRecovered)
    _ = try await waiting.first.library.perform(.deleteList(id: sharedID), sortedBy: .manual)
    try await sync(waiting.first)

    let batch = CloudFetchedBatch(
      id: UUID(), items: [.deleted(.list(sharedID, in: zone)), .record(waiting.listRecord)],
      engineState: try await waiting.second.store.loadEngineState())
    try await waiting.second.store.stage(.fetched(batch))
    try await waiting.second.store.applyStaged(batch.id)
    try await syncAll(waiting)
    try await assertTexts([mine], in: waiting)
    try await assertList(SnipList.inbox.id, in: waiting)
  }

  func testKeepCurrentRefusesAnEditBasedOnTheReplacedText() async throws {
    let waiting = try await makeWaitingReview()
    let before = try await waiting.second.library.checkedSnapshot(sortedBy: .manual)
    let read = try XCTUnwrap(before.snips.first)
    _ = try await waiting.second.library.resolveRecovery(waiting.review.id, in: scope, choice: .keepCurrent)
    do {
      _ = try await waiting.second.library.perform(.update(
        id: read.id, content: "based on the replaced text", attachmentURLs: nil,
        expectedUpdatedAt: read.updatedAt, now: Date()
      ), sortedBy: .manual)
      XCTFail("The edit was based on text that is gone")
    } catch SnipLibraryError.snipChanged {}
  }

  func testAChoiceIsAcceptedWhenOnlyTheListArrivedSinceItWasShown() async throws {
    let waiting = try await makeWaitingReview()
    let library = try await waiting.second.library.checkedSnapshot(sortedBy: .manual)
    let shown = try await waiting.second.library.recoverySnapshot(in: scope)
      .currentSnip(for: waiting.review, in: library.snips)
    try await waiting.second.store.applyStaged(try await stageList(waiting))
    _ = try await waiting.second.library.resolveRecovery(
      waiting.review.id, in: scope, choice: .useRecovered,
      expectation: SnipRecoveryExpectation(record: .snip(waiting.review), currentSnip: shown))
    try await syncAll(waiting)
    try await assertTexts([mine], in: waiting)
  }

  func testADamagedWaitingChangeKeepsItsReviewListedAndUnsettled() async throws {
    let waiting = try await makeWaitingReview()
    let schema = Schema(versionedSchema: SnipSnapSchemaV10.self)
    let context = ModelContext(try ModelContainer(
      for: schema, migrationPlan: SnipSnapSchemaMigrationPlan.self,
      configurations: [ModelConfiguration(
        "SnipSnapLocal", schema: schema, url: waiting.second.url, cloudKitDatabase: .none)]))
    let rows = try context.fetch(FetchDescriptor<StoredCloudEntityRecord>(
      predicate: #Predicate { $0.isDeferred }))
    XCTAssertEqual(rows.count, 1)
    rows.first?.deferredMutationData = Data("damaged".utf8)
    try context.save()

    let library = try makeDevice(waiting.second.url, server: waiting.server).library
    let listed = try await library.recoverySnapshot(in: scope)
    XCTAssertEqual(listed.pendingSnips, [waiting.review])
    XCTAssertEqual(listed.waitingSnips, [])
    do {
      _ = try await library.resolveRecovery(waiting.review.id, in: scope, choice: .useRecovered)
      XCTFail("A damaged change can't take the choice")
    } catch SnipLibraryError.invalidStore {}
    let kept = try await library.recoverySnapshot(in: scope)
    XCTAssertEqual(kept.pendingSnips, [waiting.review])
  }

  /// Such a row looks as if nothing waits, and the list's arrival would undo the choice.
  func testAWaitingChangeWithoutAValueKeepsItsReviewUnsettled() async throws {
    let waiting = try await makeWaitingReview()
    let url = waiting.second.url
    let table = "ZSTOREDCLOUDENTITYRECORD"
    let row = "ZDOMAINID = x'\(waiting.snipID.uuidString.replacingOccurrences(of: "-", with: ""))'"
    for column in ["ZID", "ZRECORDNAME", "ZISDEFERRED"] {
      let value = try XCTUnwrap(StoreDump.strings(url, "SELECT quote(\(column)) FROM \(table) WHERE \(row)").first)
      try StoreSQL.run(["UPDATE \(table) SET \(column) = NULL WHERE \(row)"], on: url)
      let library = try makeDevice(url, server: waiting.server).library
      do {
        _ = try await library.resolveRecovery(waiting.review.id, in: scope, choice: .useRecovered)
        XCTFail("\(column): a hidden change can't take the choice")
      } catch SnipLibraryError.invalidStore {}
      let kept = try await library.recoverySnapshot(in: scope)
      XCTAssertEqual(kept.pendingSnips, [waiting.review], column)
      try StoreSQL.run(["UPDATE \(table) SET \(column) = \(value) WHERE \(row)"], on: url)
      print("Hidden waiting change checked: \(column)")
    }
  }

  private func assertList(
    _ expected: UUID?, in waiting: Waiting, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    for url in [waiting.second.url, waiting.first.url] {
      let library = try await makeDevice(url, server: waiting.server)
        .library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(library.snips.map(\.listID), [expected].compactMap { $0 }, file: file, line: line)
    }
  }

  private func assertChoice(
    _ choice: SnipRecoveryChoice, arrival: Arrival, keeps expected: [String],
    file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let waiting = try await makeWaitingReview()
    try await settle(waiting, choice: choice, arrival: arrival)
    try await assertTexts(expected, in: waiting, file: file, line: line)
    guard arrival != .listMissing else { return }
    let library = try await makeDevice(waiting.second.url, server: waiting.server)
      .library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(
      library.snips.first { $0.id == waiting.snipID }?.listID, waiting.listID,
      "The snip still moves to its new list", file: file, line: line)
  }

  private func settle(_ waiting: Waiting, choice: SnipRecoveryChoice, arrival: Arrival) async throws {
    let second = waiting.second
    _ = try await second.library.resolveRecovery(waiting.review.id, in: scope, choice: choice)
    // The choice must also survive a restart before the list arrives.
    let reopened = try makeDevice(second.url, server: waiting.server)
    switch arrival {
    case .listAlone:
      try await reopened.store.applyStaged(try await stageList(waiting))
    case .listAndSnip:
      try await reopened.coordinator.fetchRemote()
    case .listMissing:
      // Only the list is gone from iCloud, so the full fetch has to place the snip itself.
      let writer = FakeCloudRecordTransport(server: waiting.server, namespace: namespace)
      try await writer.start(state: nil)
      let deleted = try await writer.send(CloudOutboundBatch(operations: [
        .delete(waiting.listRecord.id, base: waiting.listRecord.shadow)
      ]))
      try await writer.confirmApplied(deleted.id)
      try await reopened.store.prepareInitialFetch()
      try await reopened.coordinator.fetchRemote()
    }
    try await syncAll(waiting)
  }

  private func stageList(_ waiting: Waiting) async throws -> UUID {
    let batch = CloudFetchedBatch(
      id: UUID(), items: [.record(waiting.listRecord)],
      engineState: try await waiting.second.store.loadEngineState())
    try await waiting.second.store.stage(.fetched(batch))
    return batch.id
  }

  /// Encoding can order keys differently each time. Equal bytes are the case where the commit could
  /// take the staged plan for one it already applied.
  private func matchStagedSnipToStoredRecord(_ waiting: Waiting) async throws {
    let library = waiting.second.library
    let stored = try await library.cloudFullStorageSnapshot(namespaceKey: namespace.namespaceKey)
    let row = try XCTUnwrap(stored.deferredEntities.first { $0.reference.domainID == waiting.snipID })
    let batches = try await waiting.second.store.stagedBatches()
    let batch = try XCTUnwrap(batches.first)
    let index = try XCTUnwrap(batch.items.firstIndex { $0.accepted.reference == row.reference })
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(batch))
    var json = try XCTUnwrap(encoded as? [String: Any])
    var items = try XCTUnwrap(json["items"] as? [[String: Any]])
    items[index]["accepted"] = try JSONSerialization.jsonObject(
      with: JSONEncoder().encode(CloudFullSyncPersistence.acceptedInput(row)))
    json["items"] = items
    try await library.replaceStagedCloudFullBatch(JSONDecoder().decode(
      CloudFullBatchCommit.self, from: JSONSerialization.data(withJSONObject: json)))
  }

  private func syncAll(_ waiting: Waiting) async throws {
    let second = try makeDevice(waiting.second.url, server: waiting.server)
    for device in [second, waiting.first, second] { try await sync(device) }
  }

  private func assertTexts(
    _ expected: [String], in waiting: Waiting, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    for (name, url) in [("this device", waiting.second.url), ("first device", waiting.first.url)] {
      let device = try makeDevice(url, server: waiting.server)
      let texts = try await device.library.checkedSnapshot(sortedBy: .manual).snips.map(\.content)
      XCTAssertEqual(texts.sorted(), expected.sorted(), name, file: file, line: line)
      let reviews = try await device.library.recoverySnapshot(in: scope).pendingSnips
      XCTAssertEqual(reviews, [], "\(name): no review is left", file: file, line: line)
    }
  }

  private func makeWaitingReview(movesHereToo: Bool = false) async throws -> Waiting {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudReviewWaitingForList-\(UUID().uuidString)", isDirectory: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let server = FakeCloudServer()
    let writer = FakeCloudRecordTransport(server: server, namespace: namespace)
    try await writer.start(state: nil)
    let base = Snip(content: "base", origin: .quickEntry)
    let seeded = try await writer.send(CloudOutboundBatch(operations: [
      .save(try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: zone)),
      .save(try CloudFullRecordCodec.snipDraft(base, in: zone)),
    ]))
    try await writer.confirmApplied(seeded.id)
    let first = try makeDevice(root.appendingPathComponent("first.store"), server: server)
    let second = try makeDevice(root.appendingPathComponent("second.store"), server: server)
    try await first.coordinator.fetchRemote()
    try await second.coordinator.fetchRemote()
    var sharedListID: UUID?
    if movesHereToo {
      let created = try await second.library.perform(
        .createList(name: "Shared list", systemImage: "folder"), sortedBy: .manual)
      guard case .listCreated(let shared) = created.outcome else { throw SnipLibraryError.invalidList }
      sharedListID = shared.id
      try await sync(second)
      try await sync(first)
      _ = try await second.library.perform(
        .moveChronologically(ids: [base.id], to: shared.id), sortedBy: .manual)
    }
    try await edit(base.id, to: mine, on: second)

    try await edit(base.id, to: theirs, on: first)
    let created = try await first.library.perform(
      .createList(name: "New list", systemImage: "folder"), sortedBy: .manual)
    guard case .listCreated(let list) = created.outcome else { throw SnipLibraryError.invalidList }
    _ = try await first.library.perform(.moveChronologically(ids: [base.id], to: list.id), sortedBy: .manual)
    try await sync(first)

    let listRecordID = CloudRecordID.list(list.id, in: zone)
    let listRecord = await server.fullSnapshot(for: listRecordID)
    await second.transport.failNextFetchedItem(listRecordID, failure: .networkUnavailable)
    // The failed list can also surface as an error; the snip's change is stored either way.
    try? await second.coordinator.fetchRemote()
    let stored = try await second.library.cloudFullStorageSnapshot(namespaceKey: namespace.namespaceKey)
    XCTAssertTrue(
      stored.deferredEntities.contains { $0.reference.domainID == base.id }, "The change waits for its list")
    let review = try await second.library.recoverySnapshot(in: scope).pendingSnips.first
    return Waiting(
      server: server, first: first, second: second, snipID: base.id, listID: list.id,
      listRecord: try XCTUnwrap(listRecord), review: try XCTUnwrap(review),
      sharedListID: sharedListID)
  }

  private func makeDevice(_ url: URL, server: FakeCloudServer) throws -> Device {
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone)
    let transport = FakeCloudRecordTransport(server: server, namespace: namespace)
    return Device(
      url: url, library: library, store: store, transport: transport,
      coordinator: CloudFullSyncCoordinator(store: store, transport: transport))
  }

  private func edit(_ id: UUID, to text: String, on device: Device) async throws {
    _ = try await device.library.perform(.update(
      id: id, content: text, attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()
    ), sortedBy: .manual)
  }

  private func sync(_ device: Device) async throws {
    try await device.coordinator.fetchRemote()
    let outcome = try await device.coordinator.sendPendingUntilSettled()
    XCTAssertNil(outcome.issue)
    XCTAssertTrue(outcome.settled)
  }
}
