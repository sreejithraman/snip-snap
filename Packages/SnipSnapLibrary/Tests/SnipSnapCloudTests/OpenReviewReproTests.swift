import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

final class OpenReviewReproTests: XCTestCase {
  private let namespace = CloudSyncNamespace(
    cloudScope: "private", accountLineage: "account",
    generation: UUID(uuidString: "cdcdcdcd-cdcd-cdcd-cdcd-cdcdcdcdcdcd")!,
    zones: [CloudZoneID(name: "SnipSnap", ownerName: "owner")]
  )
  private var zone: CloudZoneID { namespace.zones.first! }
  private var scope: SnipRecoveryScope { SnipRecoveryScope(rawValue: namespace.namespaceKey.rawValue) }

  private struct Device {
    let url: URL
    let library: SwiftDataSnipLibrary
    let store: CloudFullSyncPersistence
    let transport: FakeCloudRecordTransport
    let coordinator: CloudFullSyncCoordinator
  }

  private struct Pair {
    let server: FakeCloudServer
    let first: Device
    let second: Device
    let snipID: UUID
  }

  private func makeDevice(_ url: URL, server: FakeCloudServer) throws -> Device {
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone)
    let transport = FakeCloudRecordTransport(server: server, namespace: namespace)
    return Device(url: url, library: library, store: store, transport: transport,
      coordinator: CloudFullSyncCoordinator(store: store, transport: transport))
  }

  private func makeSyncedPair() async throws -> Pair {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("F7-\(UUID().uuidString)", isDirectory: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let server = FakeCloudServer()
    let writer = FakeCloudRecordTransport(server: server, namespace: namespace)
    try await writer.start(state: nil)
    let seeded = try await writer.send(CloudOutboundBatch(operations: [
      .save(try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: zone)),
      .save(try CloudFullRecordCodec.snipDraft(Snip(content: "base", origin: .quickEntry), in: zone)),
    ]))
    try await writer.confirmApplied(seeded.id)
    let first = try makeDevice(root.appendingPathComponent("first.store"), server: server)
    let second = try makeDevice(root.appendingPathComponent("second.store"), server: server)
    try await first.coordinator.fetchRemote()
    try await second.coordinator.fetchRemote()
    let received = try await second.library.checkedSnapshot(sortedBy: .manual)
    return Pair(server: server, first: first, second: second,
      snipID: try XCTUnwrap(received.snips.first).id)
  }

  private func edit(_ id: UUID, to text: String, on device: Device) async throws {
    _ = try await device.library.perform(.update(
      id: id, content: text, attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()
    ), sortedBy: .manual)
  }

  private func sync(_ device: Device, _ label: String) async throws {
    try await device.coordinator.fetchRemote()
    let outcome = try await device.coordinator.sendPendingUntilSettled()
    XCTAssertNil(outcome.issue, label)
    XCTAssertTrue(outcome.settled, "\(label): settled")
  }

  /// What the user sees: each snip as "text @ list", and the text each review offers.
  private func describe(_ device: Device) async throws -> (snips: [String], reviews: [RecoveredSnip]) {
    let library = try await device.library.checkedSnapshot(sortedBy: .manual)
    let names = Dictionary(uniqueKeysWithValues: library.lists.map { ($0.id, $0.name) })
    return (
      library.snips.map { "\($0.content) @ \(names[$0.listID] ?? "unknown list")" }.sorted(),
      try await device.library.recoverySnapshot(in: scope).pendingSnips
    )
  }

  private func texts(_ device: Device) async throws -> [String] {
    try await device.library.checkedSnapshot(sortedBy: .manual).snips.map(\.content).sorted()
  }

  /// a snip's change waits for a list this device couldn't read. Choosing the user's text
  /// in the review must survive the list's arrival.
  func testUsingRecoveredTextSurvivesTheArrivalOfAListTheSnipWaitsFor() async throws {
    for listArrivesAlone in [true, false] {
      let label = listArrivesAlone ? "list arrives alone" : "list and snip fetched again"
      let pair = try await makeSyncedPair()
      try await edit(pair.snipID, to: "L typed on this device", on: pair.second)

      try await edit(pair.snipID, to: "P typed on the first device", on: pair.first)
      let created = try await pair.first.library.perform(
        .createList(name: "New list", systemImage: "folder"), sortedBy: .manual)
      guard case .listCreated(let list) = created.outcome else { return XCTFail("Expected a list") }
      _ = try await pair.first.library.perform(
        .moveChronologically(ids: [pair.snipID], to: list.id), sortedBy: .manual)
      try await sync(pair.first, "\(label), first device")
      let listID = CloudRecordID.list(list.id, in: zone)
      let held = await pair.server.fullSnapshot(for: listID)
      let listRecord = try XCTUnwrap(held, "iCloud holds the new list")

      await pair.second.transport.failNextFetchedItem(listID, failure: .networkUnavailable)
      do { try await pair.second.coordinator.fetchRemote() } catch {
        print("\(label) | the fetch with a failed list THREW \(String(reflecting: error))")
      }
      let waiting = try await describe(pair.second)
      let stored = try await pair.second.library.cloudFullStorageSnapshot(namespaceKey: namespace.namespaceKey)
      print("\(label) | waiting for the list: snips=\(waiting.snips) reviews=\(waiting.reviews.map(\.recovered.content)) deferred=\(stored.deferredEntities.map(\.reference.kind.rawValue))")
      XCTAssertTrue(stored.deferredEntities.contains { $0.reference.domainID == pair.snipID },
        "\(label): the snip's change waits for its list")
      let review = try XCTUnwrap(waiting.reviews.first, "\(label): a review is listed")
      do {
        _ = try await pair.second.library.resolveRecovery(review.id, in: scope, choice: .useRecovered)
        print("\(label) | resolving works")
      } catch {
        print("\(label) | resolving THREW \(String(reflecting: error))")
        XCTFail("\(label): resolving threw \(String(reflecting: error))")
      }
      let chosen = try await describe(pair.second)
      print("\(label) | after the choice: snips=\(chosen.snips) reviews=\(chosen.reviews.count)")

      if listArrivesAlone {
        let arrival = CloudFetchedBatch(id: UUID(), items: [.record(listRecord)],
          engineState: try await pair.second.store.loadEngineState())
        try await pair.second.store.stage(.fetched(arrival))
        try await pair.second.store.applyStaged(arrival.id)
      } else {
        try await pair.second.coordinator.fetchRemote()
      }
      let arrived = try await describe(pair.second)
      print("\(label) | after the list arrives: snips=\(arrived.snips) reviews=\(arrived.reviews.map(\.recovered.content))")

      let reopened = try makeDevice(pair.second.url, server: pair.server)
      for device in [reopened, pair.first, reopened] { try await sync(device, label) }
      let second = try await describe(makeDevice(pair.second.url, server: pair.server))
      let first = try await describe(makeDevice(pair.first.url, server: pair.server))
      let serverTexts = await pair.server.storedTextValues()
      print("\(label) | synced and reopened: this device snips=\(second.snips) reviews=\(second.reviews.map(\.recovered.content)); first device snips=\(first.snips) reviews=\(first.reviews.count); iCloud=\(serverTexts)")
      let secondTexts = try await texts(reopened), firstTexts = try await texts(pair.first)
      XCTAssertEqual(secondTexts, ["L typed on this device"], "\(label), this device")
      XCTAssertEqual(firstTexts, ["L typed on this device"], "\(label), first device")
    }
  }

  /// the user deletes a snip that has an open review from a fetch. A review still listed
  /// afterwards must accept every choice, and the devices must end up agreeing.
  func testDeletingASnipWithAnOpenReviewLeavesNoReviewThatCannotBeResolved() async throws {
    let choices: [(String, SnipRecoveryChoice)] = [
      ("keepCurrent", .keepCurrent), ("useRecovered", .useRecovered), ("keepBoth", .keepBoth),
    ]
    for (name, choice) in choices {
      let pair = try await makeSyncedPair()
      try await edit(pair.snipID, to: "L typed on this device", on: pair.second)
      try await edit(pair.snipID, to: "P typed on the first device", on: pair.first)
      try await sync(pair.first, "\(name), first device")
      try await pair.second.coordinator.fetchRemote()
      let open = try await describe(pair.second)
      print("\(name) | review open: snips=\(open.snips) reviews=\(open.reviews.map(\.recovered.content))")
      XCTAssertEqual(open.reviews.count, 1, "\(name): the fetch leaves a review")

      _ = try await pair.second.library.perform(.delete(ids: [pair.snipID]), sortedBy: .manual)
      try await sync(pair.second, "\(name), after deleting")
      let deletions = await pair.server.acceptedDeletionCount()
      let reopened = try makeDevice(pair.second.url, server: pair.server)
      let deleted = try await describe(reopened)
      try await pair.first.coordinator.fetchRemote()
      let elsewhere = try await describe(pair.first)
      let serverTexts = await pair.server.storedTextValues()
      print("\(name) | deleted, synced and reopened: this device snips=\(deleted.snips) reviews=\(deleted.reviews.map(\.recovered.content)); deletesAccepted=\(deletions) iCloud=\(serverTexts); first device snips=\(elsewhere.snips) reviews=\(elsewhere.reviews.count)")

      if let review = deleted.reviews.first {
        do {
          _ = try await reopened.library.resolveRecovery(review.id, in: scope, choice: choice)
          print("\(name) | resolving works")
        } catch {
          print("\(name) | resolving THREW \(String(reflecting: error))")
          XCTFail("\(name): resolving a listed review threw \(String(reflecting: error))")
        }
      } else {
        print("\(name) | no review is listed, so there is nothing to resolve")
      }
      for device in [reopened, pair.first, reopened] { try await sync(device, "\(name), at the end") }
      let second = try await describe(makeDevice(pair.second.url, server: pair.server))
      let first = try await describe(makeDevice(pair.first.url, server: pair.server))
      let finalTexts = await pair.server.storedTextValues()
      let finalDeletions = await pair.server.acceptedDeletionCount()
      print("\(name) | end: this device snips=\(second.snips) reviews=\(second.reviews.count); first device snips=\(first.snips) reviews=\(first.reviews.count); iCloud=\(finalTexts) deletesAccepted=\(finalDeletions)")
      XCTAssertEqual(second.snips, first.snips, "\(name): both devices show the same snips")
    }
  }
}
