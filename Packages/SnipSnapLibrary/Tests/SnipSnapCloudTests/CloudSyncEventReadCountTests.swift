import Foundation
import SnipSnapCore
import Synchronization
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// A sync event plans twice: once to schedule work, once to check that none is left. Each plan
/// reads the library and the accepted rows once.
final class CloudSyncEventReadCountTests: XCTestCase {
  func testASettledEventReadsTheLibraryOncePerPlan() async throws {
    let fixture = try await EventFixture()
    defer { fixture.remove() }
    let started = try await fixture.coordinator.prepareAutomaticSync()
    XCTAssertTrue(started.settled)
    await fixture.transport.enqueue(.checkpoint(UUID(), CloudEngineStateEnvelope(
      namespace: fixture.namespace, serialization: Data("next".utf8), requiresInitialFetch: false)))

    let loads = Mutex(0)
    let acceptedReads = Mutex(0)
    let outcome = try await SnipStoreUse.$observer.withValue({ use in
      if use == .fullRead { loads.withLock { $0 += 1 } }
    }) {
      try await CloudAcceptedRowRead.$observer.withValue({
        acceptedReads.withLock { $0 += 1 }
      }) { try await fixture.coordinator.processAutomaticChanges() }
    }

    XCTAssertTrue(outcome.settled)
    let reads = (library: loads.withLock { $0 }, accepted: acceptedReads.withLock { $0 })
    XCTAssertEqual(reads.library, 2)
    // The third read looks for a stored issue before the settled check plans.
    XCTAssertEqual(reads.accepted, 3)
  }

  func testAnEditBetweenSchedulingAndTheSettledCheckIsNotReportedAsSettled() async throws {
    let fixture = try await EventFixture()
    defer { fixture.remove() }
    let before = try await fixture.coordinator.prepareAutomaticSync()
    XCTAssertTrue(before.settled)
    let file = fixture.root.appendingPathComponent("note.txt")
    try Data("attached".utf8).write(to: file)
    let library = fixture.library

    let outcome = try await fixture.coordinator.prepareAutomaticSync(beforeStateSave: {
      _ = try await library.perform(.add(content: "added during the pass", origin: .quickEntry,
        source: nil, listID: SnipList.inboxID, attachmentURLs: [file], requestID: UUID(),
        now: Date()), sortedBy: .manual)
    })

    XCTAssertFalse(outcome.settled)
    let next = try await fixture.store.pendingChanges()
    XCTAssertEqual(Set(next.operations.map(\.id.zone)), [fixture.data, fixture.payload])
  }

  func testReconcilingAttachmentsReturnsTheLibraryASeparateReadWouldReturn() async throws {
    let fixture = try await EventFixture()
    defer { fixture.remove() }
    let file = fixture.root.appendingPathComponent("note.txt")
    try Data("attached".utf8).write(to: file)
    _ = try await fixture.library.perform(.add(content: "with a file", origin: .quickEntry,
      source: nil, listID: SnipList.inboxID, attachmentURLs: [file], requestID: UUID(),
      now: Date()), sortedBy: .manual)

    let reconciled = try await fixture.library.reconcileCloudAttachments(
      namespaceKey: fixture.namespace.namespaceKey,
      metadataZoneName: fixture.data.name, metadataOwnerName: fixture.data.ownerName,
      payloadZoneName: fixture.payload.name, payloadOwnerName: fixture.payload.ownerName)
    let read = try await fixture.library.checkedSnapshot(sortedBy: .manual)

    XCTAssertEqual(reconciled, read)
    XCTAssertEqual(reconciled.attachmentURLs.count, 1)
  }
}

/// A library with files enabled that has fetched every record, behind a coordinator with no work left.
private struct EventFixture {
  let root: URL
  let data: CloudZoneID
  let payload: CloudZoneID
  let namespace: CloudSyncNamespace
  let library: SwiftDataSnipLibrary
  let store: CloudFullSyncPersistence
  let transport = AutomaticSyncTransportProbe()
  let coordinator: CloudFullSyncCoordinator

  init() async throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSyncEvent-\(UUID())")
    let data = CloudZoneID(name: "data-\(UUID())", ownerName: "owner")
    let payload = CloudZoneID(name: "payload-\(UUID())", ownerName: "owner")
    let namespace = CloudSyncNamespace(cloudScope: "private", accountLineage: "account",
      generation: UUID(), zones: [data, payload])
    self.data = data
    self.payload = payload
    self.namespace = namespace
    library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let server = FakeCloudServer()
    let writer = FakeCloudRecordTransport(server: server, namespace: namespace)
    try await writer.start(state: nil)
    let seeded = try await writer.send(CloudOutboundBatch(operations: [
      .save(try CloudFullRecordCodec.snipDraft(Snip(content: "synced", origin: .quickEntry), in: data)),
      .save(try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: data)),
    ], zonesToSave: [data, payload]))
    try await writer.confirmApplied(seeded.id)
    store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: data,
      payloadZone: payload)
    try await CloudFullSyncCoordinator(store: store,
      transport: FakeCloudRecordTransport(server: server, namespace: namespace)).fetchRemote()
    coordinator = CloudFullSyncCoordinator(store: store, transport: transport)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }
}
