import Foundation
import SnipSnapCore
import SwiftData
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// Every sync event compares all synced records with the local library. These tests pin how
/// much archive work that takes and what the comparison must keep.
final class CloudSyncPlanDecodeTests: XCTestCase {
  func testASettledEventNeverArchivesAndDecodesEachRecordOncePerPlan() async throws {
    for count in [2, 12] {
      let fixture = try await PlanFixture(snipCount: count)
      defer { fixture.remove() }
      let started = try await fixture.coordinator.prepareAutomaticSync()
      XCTAssertTrue(started.settled, "\(count) snips")

      CloudRecordArchiveCounter.start(zoneName: fixture.zone.name)
      await fixture.transport.enqueue(.checkpoint(UUID(), fixture.engineState))
      let outcome = try await fixture.coordinator.processAutomaticChanges()
      let counts = CloudRecordArchiveCounter.counts(zoneName: fixture.zone.name)

      XCTAssertTrue(outcome.settled, "\(count) snips")
      // One plan schedules work and one checks that nothing is left. Each reads every snip
      // and the Inbox list.
      XCTAssertEqual(counts, .init(decodes: 2 * (count + 1)), "\(count) snips")
    }
  }

  func testAnEditBetweenSchedulingAndTheSettledCheckIsNotReportedAsSettled() async throws {
    let fixture = try await PlanFixture(snipCount: 2)
    defer { fixture.remove() }
    let before = try await fixture.coordinator.prepareAutomaticSync()
    XCTAssertTrue(before.settled)
    let snipID = fixture.snips[0].id
    let library = fixture.library

    // This hook runs after the plan is made and before it is scheduled.
    let outcome = try await fixture.coordinator.prepareAutomaticSync(beforeStateSave: {
      _ = try await library.perform(.update(id: snipID, content: "edited during the pass",
        attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
    })

    let next = try await fixture.store.pendingChanges()
    let scheduled = await fixture.transport.scheduledBatches()
    XCTAssertFalse(outcome.settled)
    XCTAssertEqual(scheduled.last?.operations.count, 0)
    XCTAssertEqual(next.operations.map(\.id), [.snip(snipID, in: fixture.zone)])
  }

  func testADroppedConnectionKeepsTheChangePendingUntilItsRetryIsAccepted() async throws {
    let fixture = try await PlanFixture(snipCount: 3)
    defer { fixture.remove() }
    let snipID = fixture.snips[1].id
    let recordID = CloudRecordID.snip(snipID, in: fixture.zone)
    let transport = FakeCloudRecordTransport(server: fixture.server, namespace: fixture.namespace)
    let coordinator = CloudFullSyncCoordinator(store: fixture.store, transport: transport)
    _ = try await fixture.library.perform(.update(id: snipID, content: "edited offline",
      attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
    let planned = try await fixture.store.pendingChanges()

    await transport.failNextSentItem(recordID, failure: .networkUnavailable)
    let failed = try await coordinator.sendPendingUntilSettled()
    let stillPending = try await fixture.store.pendingChanges()
    let retried = try await coordinator.sendPendingUntilSettled()
    let afterRetry = try await fixture.store.pendingChanges()

    XCTAssertEqual(planned.operations.map(\.id), [recordID])
    XCTAssertFalse(failed.settled)
    XCTAssertEqual(stillPending, planned)
    XCTAssertTrue(retried.settled)
    XCTAssertEqual(afterRetry.operations.count, 0)
  }

  func testPlansKeepTheAcceptedArchiveAndComparisonTokenVerbatim() async throws {
    let fixture = try await PlanFixture(snipCount: 2)
    defer { fixture.remove() }
    let token = Data("opaque comparison token".utf8)
    let domainID = try fixture.replaceStoredShadow(systemFields: token)
    let before = try await fixture.stored()
    let accepted = try XCTUnwrap(before.readyEntities.first { $0.reference.domainID == domainID })

    for text in ["first edit", "second edit"] {
      _ = try await fixture.library.perform(.update(id: domainID, content: text,
        attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()), sortedBy: .manual)
      let plan = try await fixture.store.pendingChanges()
      XCTAssertEqual(plan.operations.count, 1, text)
      XCTAssertEqual(plan.operations.first?.base?.data, accepted.shadowData, text)
      XCTAssertEqual(plan.operations.first?.base?.systemFields, token, text)
    }
    let after = try await fixture.stored()
    XCTAssertEqual(after.readyEntities, before.readyEntities)
  }
}

private extension CloudOutboundOperation {
  var base: CloudRecordShadow? {
    switch self {
    case .save(let draft): draft.base
    case .delete(_, let base): base
    }
  }
}

/// A library that has fetched every record, behind a coordinator with no work left.
private struct PlanFixture {
  let root: URL
  let url: URL
  let zone: CloudZoneID
  let namespace: CloudSyncNamespace
  let snips: [Snip]
  let server = FakeCloudServer()
  let library: SwiftDataSnipLibrary
  let store: CloudFullSyncPersistence
  let transport = AutomaticSyncTransportProbe()
  let coordinator: CloudFullSyncCoordinator

  var engineState: CloudEngineStateEnvelope {
    CloudEngineStateEnvelope(namespace: namespace, serialization: Data("next".utf8),
      requiresInitialFetch: false)
  }

  init(snipCount: Int) async throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSyncPlan-\(UUID())")
    url = root.appendingPathComponent("store")
    let zone = CloudZoneID(name: "plan-\(UUID().uuidString)", ownerName: "owner")
    let namespace = CloudSyncNamespace(cloudScope: "private", accountLineage: "account",
      generation: UUID(), zones: [zone])
    let snips = (0..<snipCount).map { Snip(content: "synced snip \($0)", origin: .quickEntry) }
    self.zone = zone
    self.namespace = namespace
    self.snips = snips
    library = try SwiftDataSnipLibrary(storeURL: url)
    let writer = FakeCloudRecordTransport(server: server, namespace: namespace)
    try await writer.start(state: nil)
    var operations = try snips.map {
      CloudOutboundOperation.save(try CloudFullRecordCodec.snipDraft($0, in: zone))
    }
    operations.append(.save(
      try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: zone)))
    let seeded = try await writer.send(CloudOutboundBatch(operations: operations, zonesToSave: [zone]))
    try await writer.confirmApplied(seeded.id)
    store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone)
    try await CloudFullSyncCoordinator(store: store,
      transport: FakeCloudRecordTransport(server: server, namespace: namespace)).fetchRemote()
    coordinator = CloudFullSyncCoordinator(store: store, transport: transport)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  func stored() async throws -> CloudFullStorageSnapshot {
    try await library.cloudFullStorageSnapshot(namespaceKey: namespace.namespaceKey)
  }

  /// Rewrites one snip's stored comparison token.
  func replaceStoredShadow(systemFields: Data) throws -> UUID {
    let schema = Schema(versionedSchema: SnipSnapSchemaV10.self)
    let configuration = ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
    let context = ModelContext(try ModelContainer(for: schema,
      migrationPlan: SnipSnapSchemaMigrationPlan.self, configurations: [configuration]))
    let row = try XCTUnwrap(try context.fetch(FetchDescriptor<StoredCloudEntityRecord>())
      .first { $0.kind == CloudEntityKind.snip.rawValue })
    row.systemFields = systemFields
    try context.save()
    return row.domainID
  }
}
