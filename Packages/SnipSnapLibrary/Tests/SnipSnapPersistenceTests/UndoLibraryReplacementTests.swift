import Foundation
import SnipSnapCore
import SnipSnapTestSupport
import XCTest

@testable import SnipSnapPersistence

/// The active store is replaced before the session is given the new library.
final class UndoLibraryReplacementTests: XCTestCase {
  func testUndoDeleteAfterTheStoreIsReplacedLeavesTheNewLibraryUnchanged() async throws {
    let world = try await World()
    defer { world.remove() }
    let token = UUID()
    _ = try await world.session.delete(ids: [world.snip.id], token: token, sortedBy: .manual)
    try await world.persistence.seedEmptyActiveStore(namespace: namespace())
    let before = try await world.activeContents()

    let undone = try await world.session.restoreDeletion(token: token, sortedBy: .manual)

    XCTAssertNil(undone)
    let after = try await world.activeContents()
    XCTAssertEqual(after, before)
    let retained = await world.session.retainsUndo(token: token)
    XCTAssertFalse(retained, "The library the snip was deleted from is gone")
  }

  func testUndoDoneAfterTheStoreIsReplacedLeavesAnIdenticalSnipDone() async throws {
    let world = try await World()
    defer { world.remove() }
    let marked = try await world.session.setDone(ids: [world.snip.id], done: true, sortedBy: .manual)
    let undo = try XCTUnwrap(marked.undo)
    try await world.persistence.seedEmptyActiveStore(namespace: namespace())
    let copy = try await world.activeLibrary()
    _ = try await copy.perform(.restore(snips: marked.update.snapshot.snips), sortedBy: .manual)
    let before = try await world.activeContents()

    let undone = try await world.session.restoreDone(token: undo.id, sortedBy: .manual)

    XCTAssertNil(undone)
    let after = try await world.activeContents()
    XCTAssertEqual(after, before)
    let retained = await world.session.retainsUndo(token: undo.id)
    XCTAssertFalse(retained)
  }

  func testUndoDeleteWaitingWhileTheStoreIsReplacedLeavesTheNewLibraryUnchanged() async throws {
    let world = try await World()
    defer { world.remove() }
    let (session, persistence) = (world.session, world.persistence)
    let token = UUID()
    _ = try await session.delete(ids: [world.snip.id], token: token, sortedBy: .manual)
    let next = namespace()

    let undoing = try await persistence.activeStoreTurns.withLease {
      let undoing = Task { try await session.restoreDeletion(token: token, sortedBy: .manual) }
      let deadline = ContinuousClock.now + .seconds(5)
      while await persistence.activeStoreTurns.waitingCount == 0, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(1))
      }
      let waiting = await persistence.activeStoreTurns.waitingCount
      XCTAssertEqual(waiting, 1, "Undo must wait for the replacement")
      try await persistence.seedEmptyActiveStore(namespace: next)
      return undoing
    }

    let undone = try await undoing.value
    XCTAssertNil(undone)
    let current = try await world.activeLibrary().checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(current.snips, [])
  }

  func testRefusedUndoDeleteRestoresAndRemovesNoFilesInTheNewLibrary() async throws {
    try await assertKeepsNewLibraryFiles { session, token, _ in
      let undone = try await session.restoreDeletion(token: token, sortedBy: .manual)
      XCTAssertNil(undone)
    }
  }

  func testDismissingUndoDeleteAfterTheStoreIsReplacedRemovesNoFilesFromTheNewLibrary() async throws {
    try await assertKeepsNewLibraryFiles { session, token, _ in
      await session.discardDeletion(token: token, sortedBy: .manual)
    }
  }

  func testShowingTheNewLibraryWithADeletePendingRemovesNoneOfItsFiles() async throws {
    try await assertKeepsNewLibraryFiles { session, _, library in
      await session.replaceLibrary(library, recoveryScope: nil, sortedBy: .manual)
    }
  }

  private func assertKeepsNewLibraryFiles(
    after endUndo: (SavedSnipsSession, UUID, any SnipLibrary) async throws -> Void
  ) async throws {
    let world = try await World()
    defer { world.remove() }
    let token = UUID()
    _ = try await world.session.delete(ids: [world.snip.id], token: token, sortedBy: .manual)
    try await world.persistence.seedEmptyActiveStore(namespace: namespace())
    let store = try await world.persistence.storeFileURL(world.persistence.snapshot().activeStore)
    let unused = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: store)
      .appendingPathComponent("\(UUID().uuidString)/unused.txt")
    try FileManager.default.createDirectory(
      at: unused.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("Unused".utf8).write(to: unused)
    let before = try await world.activeContents()

    try await endUndo(world.session, token, world.persistence.lazyActiveLibrary())

    let after = try await world.activeContents()
    XCTAssertEqual(after, before)
  }

  /// Turning sync on first copies the original library into sync mode's folder under the same store ID.
  func testUndoDeleteAfterTheOriginalLibraryIsCopiedLeavesTheCopyUnchanged() async throws {
    let world = try await World(startsInOriginalLibrary: true)
    defer { world.remove() }
    let token = UUID()
    _ = try await world.session.delete(ids: [world.snip.id], token: token, sortedBy: .manual)
    try await world.persistence.materializeLocalSource()
    let before = try await world.activeContents()

    let undone = try await world.session.restoreDeletion(token: token, sortedBy: .manual)

    XCTAssertNil(undone, "The copy doesn't have the deleted snip's file")
    let after = try await world.activeContents()
    XCTAssertEqual(after, before)
  }

  func testUndoDeleteStillWorksAfterSyncStopsAndKeepsTheSameStore() async throws {
    let synced = namespace()
    let world = try await World(namespace: synced)
    defer { world.remove() }
    let token = UUID()
    _ = try await world.session.delete(ids: [world.snip.id], token: token, sortedBy: .manual)
    let storeID = try await world.persistence.snapshot().activeStore.id
    let kept = try await world.persistence.keepCloudCacheLocally(
      storeID: storeID, namespace: synced, reason: .accountSignedOut)
    XCTAssertEqual(kept, .kept)

    let undone = try await world.session.restoreDeletion(token: token, sortedBy: .manual)

    let restored = try XCTUnwrap(undone)
    XCTAssertEqual(restored.snapshot.snips, [world.snip])
    let file = try XCTUnwrap(restored.snapshot.attachmentURLs.values.first)
    XCTAssertEqual(try Data(contentsOf: file), Data("Note".utf8))
  }
}

private func namespace() -> ICloudSyncNamespaceBinding {
  ICloudSyncNamespaceBinding(
    scope: "private", accountLineage: "undo-replacement", generation: UUID(),
    zones: [ICloudSyncZoneBinding(name: "SnipSnap", ownerName: "test-owner")])
}

/// A session on a library holding one snip with a file.
private struct World {
  struct Contents: Equatable {
    let rows: [String]
    let files: [String]
  }

  let root: URL
  let persistence: SwiftDataSyncModePersistence
  let session: SavedSnipsSession
  let snip: Snip

  init(startsInOriginalLibrary: Bool = false, namespace: ICloudSyncNamespaceBinding? = nil) async throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("UndoLibraryReplacementTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let original = startsInOriginalLibrary
      ? try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("Local/snips.store")) : nil
    persistence = try SwiftDataSyncModePersistence(
      rootURL: root.appendingPathComponent("SyncMode", isDirectory: true), initialLocalLibrary: original)
    if let namespace { try await persistence.seedEmptyActiveStore(namespace: namespace) }
    session = SavedSnipsSession(library: persistence.lazyActiveLibrary())
    let file = root.appendingPathComponent("note.txt")
    try Data("Note".utf8).write(to: file)
    let added = try await session.perform(
      .add(
        content: "Attached", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
        attachmentURLs: [file], requestID: UUID(), now: Date()),
      sortedBy: .manual)
    snip = try XCTUnwrap(added.snapshot.snips.first)
  }

  func activeLibrary() async throws -> SwiftDataSnipLibrary {
    try await persistence.libraryForTransition(storeID: persistence.snapshot().activeStore.id)
  }

  func activeContents() async throws -> Contents {
    let store = try await persistence.storeFileURL(persistence.snapshot().activeStore)
    let folder = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: store)
    return Contents(
      rows: try StoreSQL.rows(on: store),
      files: (FileManager.default.enumerator(atPath: folder.path)?.compactMap { $0 as? String } ?? []).sorted())
  }

  func remove() { try? FileManager.default.removeItem(at: root) }
}
