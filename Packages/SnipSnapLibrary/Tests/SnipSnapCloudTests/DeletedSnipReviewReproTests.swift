import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

/// another device deletes a snip while this one has a conflict review of its own refused
/// save. The user must still be able to resolve the review, and keep the text they typed.
final class DeletedSnipReviewReproTests: XCTestCase {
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
    let coordinator: CloudFullSyncCoordinator
  }

  private func makeDevice(_ url: URL, server: FakeCloudServer) throws -> Device {
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone)
    let transport = FakeCloudRecordTransport(server: server, namespace: namespace)
    return Device(url: url, library: library, store: store,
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

  private func describe(_ device: Device) async throws -> (texts: [String], reviews: [RecoveredSnip]) {
    let texts = try await device.library.checkedSnapshot(sortedBy: .manual).snips.map(\.content).sorted()
    let reviews = try await device.library.recoverySnapshot(in: scope).pendingSnips
    return (texts, reviews)
  }

  func testAReviewStillWorksAfterAnotherDeviceDeletesItsSnip() async throws {
    let choices: [(String, SnipRecoveryChoice)] = [
      ("keepCurrent", .keepCurrent), ("useRecovered", .useRecovered), ("keepBoth", .keepBoth),
    ]
    for (name, choice) in choices {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: root) }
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
      let id = try XCTUnwrap(received.snips.first).id

      try await edit(id, to: "typed on the first device", on: first)
      try await sync(first)
      try await edit(id, to: "typed on this device", on: second)
      // Send without fetching, so the review comes from the refused save.
      let refused = try await second.coordinator.sendPendingUntilSettled()
      let waiting = try await describe(second)
      print("\(name) | refused save: settled=\(refused.settled) snips=\(waiting.texts) reviews=\(waiting.reviews.map(\.recovered.content))")
      XCTAssertEqual(waiting.reviews.map(\.recovered.content), ["typed on this device"], name)

      _ = try await first.library.perform(.delete(ids: [id]), sortedBy: .manual)
      try await sync(first)
      try await second.coordinator.fetchRemote()

      let reopened = try makeDevice(second.url, server: server)
      let deleted = try await describe(reopened)
      let elsewhere = try await describe(first)
      print("\(name) | after the deletion: this device snips=\(deleted.texts) reviews=\(deleted.reviews.map(\.recovered.content)); first device snips=\(elsewhere.texts) reviews=\(elsewhere.reviews.count)")
      XCTAssertTrue(
        (deleted.texts + deleted.reviews.map(\.recovered.content)).contains("typed on this device"),
        "\(name): the typed text can still be seen or recovered")

      if let review = deleted.reviews.first {
        do {
          _ = try await reopened.library.resolveRecovery(review.id, in: scope, choice: choice)
          print("\(name) | resolving works")
        } catch {
          print("\(name) | resolving THREW \(String(reflecting: error))")
          XCTFail("\(name): resolving threw \(String(reflecting: error))")
        }
      } else {
        print("\(name) | no review is listed, so there is nothing to resolve")
        XCTFail("\(name): the review is no longer listed")
      }

      let resolved = try await describe(reopened)
      print("\(name) | after the choice: snips=\(resolved.texts) reviews=\(resolved.reviews.count)")
      for device in [reopened, first] { try await sync(device) }
      let final = try await describe(makeDevice(second.url, server: server))
      let firstFinal = try await describe(makeDevice(first.url, server: server))
      let serverTexts = await server.storedTextValues()
      print("\(name) | synced and reopened: this device snips=\(final.texts) reviews=\(final.reviews.count); first device snips=\(firstFinal.texts) reviews=\(firstFinal.reviews.count); iCloud=\(serverTexts)")
      if name != "keepCurrent" {
        XCTAssertTrue(final.texts.contains("typed on this device"), "\(name): the typed text is kept")
      }
    }
  }
}
