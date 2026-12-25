import Foundation
import SnipSnapCore
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// Throwaway W13 count: how many loads find exactly what the last load or save left.
final class UnchangedLoadCount: XCTestCase {
  func testSession() async throws {
    for sync in [true, false] {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent("Unchanged-\(UUID())")
      defer { try? FileManager.default.removeItem(at: root) }
      let modeRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
      let localURL = root.appendingPathComponent("Local/snips.store")
      if sync {
        let seeded = try SwiftDataSyncModePersistence(rootURL: modeRoot)
        try await seeded.seedEmptyActiveStore(namespace: CloudCollectionDescriptor.fresh(ownerName: "owner")
          .namespace(cloudScope: "private", accountLineage: "account").binding)
      }
      LoadProbe.isOn = true
      defer { LoadProbe.isOn = false }
      _ = LoadProbe.take()
      let assembly = SnipLibraryAssembly(
        library: try SwiftDataSnipLibrary(storeURL: localURL), syncModeRootURL: modeRoot)
      let session = SavedSnipsSession(library: assembly.library, userActions: assembly.userActions,
        userActionsFactory: assembly.userActionsFactory, recoveryScope: assembly.recoveryScope)
      let persistence = try XCTUnwrap(assembly.syncModeStore).persistence
      let active = try await persistence.snapshot().activeStore
      let storeURL = sync ? await persistence.storeFileURL(active) : localURL
      show("sync=\(sync) launch")
      _ = await session.state(sortedBy: .manual); show("sync=\(sync) first-read")
      _ = await session.state(sortedBy: .manual); show("sync=\(sync) panel-open-again")
      let added = try await session.performLibraryCommand(add("One"), sortedBy: .manual)
      show("sync=\(sync) add")
      _ = await session.state(sortedBy: .manual); show("sync=\(sync) read-after-add")
      _ = try await session.setDone(ids: [added.snapshot.snips[0].id], done: true, sortedBy: .manual)
      show("sync=\(sync) done")
      _ = await session.state(sortedBy: .manual); show("sync=\(sync) read-after-done")
      _ = try await SwiftDataSnipLibrary(storeURL: storeURL).perform(add("Outside"), sortedBy: .manual)
      show("sync=\(sync) outside-write")
      _ = await session.state(sortedBy: .manual); show("sync=\(sync) read-after-outside-write")
    }
  }

  func testSyncEvent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("UnchangedEvent-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let data = CloudZoneID(name: "data", ownerName: "owner"), payload = CloudZoneID(name: "payload", ownerName: "owner")
    let namespace = CloudSyncNamespace(cloudScope: "private", accountLineage: "account",
      generation: UUID(), zones: [data, payload])
    LoadProbe.isOn = true
    defer { LoadProbe.isOn = false }
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("store"))
    let server = FakeCloudServer()
    let writer = FakeCloudRecordTransport(server: server, namespace: namespace)
    try await writer.start(state: nil)
    let seeded = try await writer.send(CloudOutboundBatch(operations: [
      .save(try CloudFullRecordCodec.snipDraft(Snip(content: "synced", origin: .quickEntry), in: data)),
      .save(try CloudFullRecordCodec.listDraft(.inbox, updatedAt: .distantPast, in: data)),
    ], zonesToSave: [data, payload]))
    try await writer.confirmApplied(seeded.id)
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: data, payloadZone: payload)
    _ = LoadProbe.take()
    try await CloudFullSyncCoordinator(store: store,
      transport: FakeCloudRecordTransport(server: server, namespace: namespace)).fetchRemote()
    show("event fetch-with-news")
    let transport = AutomaticSyncTransportProbe()
    let coordinator = CloudFullSyncCoordinator(store: store, transport: transport)
    _ = try await coordinator.prepareAutomaticSync()
    show("event prepare")
    for index in 1...3 {
      await transport.enqueue(.checkpoint(UUID(), CloudEngineStateEnvelope(
        namespace: namespace, serialization: Data("next\(index)".utf8), requiresInitialFetch: false)))
      let outcome = try await coordinator.processAutomaticChanges()
      XCTAssertTrue(outcome.settled)
      show("event settled-\(index)")
    }
  }

  private func show(_ name: String) {
    let loads = LoadProbe.take()
    let text = loads.map { $0.map { $0 ? "same" : "changed" } ?? "first" }.joined(separator: ",")
    FileHandle.standardOutput.write(Data("COUNT \(name) loads=\(loads.count) [\(text)]\n".utf8))
  }
  private func add(_ content: String) -> SnipLibraryCommand {
    .add(content: content, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
      attachmentURLs: [], requestID: UUID(), now: Date())
  }
}
