import Foundation
import SnipSnapCore
import SwiftData
import Synchronization
import XCTest

@testable import SnipSnapPersistence

/// One action reads the whole library once, and never answers from an older read.
final class LibraryReadCountTests: XCTestCase {
  func testEachActionReadsTheLibraryOnceWithAndWithoutSync() async throws {
    for sync in [true, false] {
      let world = try await World(sync: sync, contents: ["First", "Second", "Third", "Fourth"])
      defer { world.remove() }
      let session = world.session
      let snips = world.snips

      let loading = try await fullReads { _ = try await session.state(sortedBy: .manual) }
      XCTAssertEqual(loading, 1, "Loading, sync \(sync)")

      let editing = try await fullReads {
        let result = try await session.performLibraryCommandWithResult(
          update(snips[0].id, "Edited"), sortedBy: .manual)
        XCTAssertTrue(result.didChange)
      }
      XCTAssertEqual(editing, 1, "Editing, sync \(sync)")

      let userEditing = try await fullReads {
        let result = try await session.performUserCommandWithResult(
          update(snips[0].id, "Edited again"), sortedBy: .manual)
        XCTAssertTrue(result.didChange)
      }
      XCTAssertEqual(userEditing, 1, "Editing and removing unused attachments, sync \(sync)")

      for (done, changes) in [(true, true), (true, false), (false, true)] {
        let marking = try await fullReads {
          let change = try await session.setDone(ids: [snips[1].id], done: done, sortedBy: .manual)
          XCTAssertEqual(change.didChange, changes)
          XCTAssertEqual(change.undo != nil, done && changes)
        }
        XCTAssertEqual(marking, 1, "Setting Done to \(done), changes \(changes), sync \(sync)")
      }

      let marked = try await session.setDone(ids: [snips[3].id], done: true, sortedBy: .manual)
      let undo = try XCTUnwrap(marked.undo)
      let undoing = try await fullReads {
        let undone = try await session.restoreDone(token: undo.id, sortedBy: .manual)
        XCTAssertEqual(undone?.snapshot.snips.first { $0.id == snips[3].id }?.isDone, false)
      }
      XCTAssertEqual(undoing, 1, "Undoing Done, sync \(sync)")

      let token = UUID()
      let deleting = try await fullReads {
        _ = try await session.delete(ids: [snips[2].id], token: token, sortedBy: .manual)
      }
      XCTAssertEqual(deleting, 1, "Deleting, sync \(sync)")
      let restoring = try await fullReads {
        let restored = try await session.restoreDeletion(token: token, sortedBy: .manual)
        XCTAssertTrue(try XCTUnwrap(restored).snapshot.snips.contains { $0.id == snips[2].id })
      }
      XCTAssertEqual(restoring, 1, "Undoing a deletion, sync \(sync)")
    }
  }

  func testARefusedCommandReadsTheLibraryOnceAndACancelledOneNotAtAll() async throws {
    let world = try await World(sync: true, contents: ["Kept"])
    defer { world.remove() }
    let session = world.session

    try await world.persistence.recordAttention(.storeReadFailed)
    let refused = try await fullReads {
      do {
        _ = try await session.performLibraryCommand(update(UUID(), "Nowhere"), sortedBy: .manual)
        XCTFail("A snip that does not exist can't be edited")
      } catch SnipLibraryError.snipNotFound {}
    }
    XCTAssertEqual(refused, 1)
    let undecided = try await fullReads {
      do {
        _ = try await session.performLibraryCommand(sortedBy: .manual) { _ in
          throw SnipLibraryError.invalidList
        }
        XCTFail("The decision's error must reach the caller")
      } catch SnipLibraryError.invalidList {}
    }
    XCTAssertEqual(undecided, 1)
    let healthy = try await world.persistence.snapshot()
    XCTAssertNil(healthy.attentionReason, "The library was read, so it is healthy again")

    let cancelled = try await fullReads {
      let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        _ = try await session.performLibraryCommand(addCommand("Cancelled"), sortedBy: .manual)
      }
      do {
        try await task.value
        XCTFail("A cancelled command must not run")
      } catch is CancellationError {}
    }
    XCTAssertEqual(cancelled, 0)
    let kept = try await session.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(kept.snips.map(\.content), ["Kept"])
  }

  func testCheckingForACloudResetReadsNoLibrary() async throws {
    let world = try await World(sync: true, contents: ["Kept"])
    defer { world.remove() }
    let store = try await world.persistence.snapshot().activeStore
    let namespace = try XCTUnwrap(store.namespace)
    let reads = try await fullReads {
      let reset = try await world.persistence.recoverRecordedCloudReset(
        storeID: store.id, namespace: namespace)
      XCTAssertFalse(reset)
    }
    XCTAssertEqual(reads, 0)
  }

  func testAnotherWritersChangeShowsInTheNextReadAndTheNextCommand() async throws {
    for sync in [true, false] {
      let world = try await World(sync: sync, contents: ["Mine"])
      defer { world.remove() }
      _ = try await world.session.state(sortedBy: .manual)

      let outside = try SwiftDataSnipLibrary(storeURL: world.storeURL)
      let read = try await write("Read later", to: outside)
      let afterFirst = try await world.session.checkedSnapshot(sortedBy: .manual)
      XCTAssertTrue(afterFirst.snips.contains(read))

      let marked = try await write("Marked later", to: outside)
      let change = try await world.session.setDone(ids: [marked.id], done: true, sortedBy: .manual)
      XCTAssertTrue(change.didChange)
      XCTAssertEqual(Set(change.update.snapshot.snips.map(\.content)), ["Mine", "Read later", "Marked later"])
      let seenOutside = try await outside.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(seenOutside.snips.first { $0.id == marked.id }?.isDone, true)
    }
  }

  func testAnotherWritersChangeWhileAnActionWaitsIsPartOfItsResult() async throws {
    let world = try await World(sync: true, contents: ["Mine"])
    defer { world.remove() }
    let outside = try SwiftDataSnipLibrary(storeURL: world.storeURL)
    let persistence = try SwiftDataSyncModePersistence(
      rootURL: world.root.appendingPathComponent("SyncMode", isDirectory: true),
      writeHook: { _ in _ = try await write("Before the edit", to: outside) },
      readHook: { _ = try await write("Before the read", to: outside) }
    )
    let library = persistence.lazyActiveLibrary()
    let id = world.snips[0].id

    let edited = try await library.performWithResult(sortedBy: .manual, retainingAttachments: nil) { _ in
      update(id, "Edited")
    }
    XCTAssertEqual(Set(edited.before.snips.map(\.content)), ["Mine", "Before the edit"])
    XCTAssertEqual(Set(edited.update.snapshot.snips.map(\.content)), ["Edited", "Before the edit"])
    let read = try await library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(
      Set(read.snips.map(\.content)), ["Edited", "Before the edit", "Before the read"])
  }

  func testAnotherWritersChangeDuringAnActionIsKeptAndShowsInTheNextRead() async throws {
    for sync in [true, false] {
      let world = try await World(sync: sync, contents: ["Mine"])
      defer { world.remove() }
      let outside = try SwiftDataSnipLibrary(storeURL: world.storeURL)
      let writing = Mutex<Task<Snip, any Error>?>(nil)

      try await duringTheFirstRead({
        writing.withLock { $0 = Task.detached { try await write("Arrived", to: outside) } }
      }) {
        _ = try await world.session.performUserCommand(
          update(world.snips[0].id, "Edited"), sortedBy: .manual)
      }

      let task = try XCTUnwrap(writing.withLock { $0 })
      _ = try await task.value
      let next = try await world.session.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(Set(next.snips.map(\.content)), ["Edited", "Arrived"], "sync \(sync)")
    }
  }

  func testAStoreSwapDuringAReadShowsTheNewStore() async throws {
    let world = try await World(sync: true, contents: ["Old store"])
    defer { world.remove() }
    let persistence = world.persistence

    try await duringTheFirstRead({
      XCTAssertNil(finish { try await persistence.seedEmptyActiveStore(namespace: World.namespace()) })
    }) {
      let read = try await world.session.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(read.snips, [])
    }
  }

  func testAStoreSwapDuringACommandWaitsForTheCommandToFinish() async throws {
    let world = try await World(sync: true, contents: ["Old store"])
    defer { world.remove() }
    let persistence = world.persistence

    try await duringTheFirstRead({
      let refusal = finish { try await persistence.seedEmptyActiveStore(namespace: World.namespace()) }
      guard case .transitionInProgress? = refusal as? SyncModePersistenceError else {
        return XCTFail("The swap must be refused, not \(String(describing: refusal))")
      }
    }) {
      let edited = try await world.session.performUserCommand(
        update(world.snips[0].id, "Edited"), sortedBy: .manual)
      XCTAssertEqual(edited.snapshot.snips.map(\.content), ["Edited"])
    }

    try await persistence.seedEmptyActiveStore(namespace: World.namespace())
    let read = try await world.session.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(read.snips, [])
  }

  func testAStoreSwapMovesTheNextReadAndCommandToTheNewStore() async throws {
    let world = try await World(sync: true, contents: ["Old store"])
    defer { world.remove() }
    _ = try await world.session.state(sortedBy: .manual)

    try await world.persistence.seedEmptyActiveStore(namespace: World.namespace())
    let empty = try await world.session.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(empty.snips, [])
    let added = try await world.session.performLibraryCommand(addCommand("New store"), sortedBy: .manual)
    XCTAssertEqual(added.snapshot.snips.map(\.content), ["New store"])

    let old = try await SwiftDataSnipLibrary(storeURL: world.storeURL).checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(old.snips.map(\.content), ["Old store"])
  }

  func testAnAccountChangeKeepsTheSameLibraryReadableAndWritable() async throws {
    let world = try await World(sync: true, contents: ["Kept"])
    defer { world.remove() }
    let store = try await world.persistence.snapshot().activeStore
    _ = try await world.persistence.keepCloudCacheLocally(
      storeID: store.id, namespace: XCTUnwrap(store.namespace), reason: .accountChanged)

    let kept = try await world.session.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(kept.snips.map(\.content), ["Kept"])
    let reads = try await fullReads {
      let added = try await world.session.performLibraryCommand(addCommand("After"), sortedBy: .manual)
      XCTAssertEqual(Set(added.snapshot.snips.map(\.content)), ["Kept", "After"])
    }
    XCTAssertEqual(reads, 1)
  }

  func testAStoreThatStopsOpeningFailsEveryActionAndIsReported() async throws {
    let world = try await World(sync: true, contents: ["Saved"])
    defer { world.remove() }
    let session = world.session
    _ = try await session.state(sortedBy: .manual)
    let saved = world.root.appendingPathComponent("saved", isDirectory: true)
    let folder = world.storeURL.deletingLastPathComponent()
    try FileManager.default.copyItem(at: folder, to: saved)
    try removeStoreFiles(at: world.storeURL)
    try Data(repeating: 0x5A, count: 8_192).write(to: world.storeURL)

    await assertInvalidStore("Editing") {
      _ = try await session.performUserCommand(addCommand("Lost"), sortedBy: .manual)
    }
    let afterEdit = try await world.persistence.snapshot()
    XCTAssertEqual(afterEdit.attentionReason, .storeReadFailed)
    await assertInvalidStore("Reading") { _ = try await session.checkedSnapshot(sortedBy: .manual) }

    try FileManager.default.removeItem(at: folder)
    try FileManager.default.copyItem(at: saved, to: folder)
    let recovered = try await session.performLibraryCommand(addCommand("Added"), sortedBy: .manual)
    XCTAssertEqual(Set(recovered.snapshot.snips.map(\.content)), ["Saved", "Added"])
    let healthy = try await world.persistence.snapshot()
    XCTAssertNil(healthy.attentionReason)
  }

  func testARecoveryReadCannotHideALibraryThatFailsItsChecks() async throws {
    let world = try await World(sync: true, contents: ["Saved"])
    defer { world.remove() }
    do {
      let library = try SwiftDataSnipLibrary(storeURL: world.storeURL)
      let container = await library.container
      let context = SwiftDataSnipLibrary.makeContext(container: try XCTUnwrap(container))
      context.insert(StoredSnipRecord(Snip(content: "No list", origin: .quickEntry, listID: UUID())))
      try context.save()
    }

    await assertInvalidStore("Reading") {
      _ = try await world.session.checkedSnapshot(sortedBy: .manual)
    }
    _ = await world.session.refreshRecovery()
    let health = try await world.persistence.snapshot()
    XCTAssertEqual(health.attentionReason, .storeReadFailed)
    await assertInvalidStore("Editing") {
      _ = try await world.session.performLibraryCommand(addCommand("Refused"), sortedBy: .manual)
    }
  }

  func testTheFirstReadGivesAStoreWithNoFilesItsInbox() async throws {
    let world = try await World(sync: true, contents: [])
    defer { world.remove() }
    try removeStoreFiles(at: world.storeURL)

    _ = await world.session.refreshRecovery()
    let added = try await world.session.performLibraryCommand(addCommand("First"), sortedBy: .manual)

    XCTAssertEqual(added.snapshot.lists.map(\.id), [SnipList.inboxID])
    let reopened = try await SwiftDataSnipLibrary(storeURL: world.storeURL).checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(reopened.lists.map(\.id), [SnipList.inboxID])
    XCTAssertEqual(reopened.snips.map(\.content), ["First"])
  }

  private func fullReads(_ operation: () async throws -> Void) async throws -> Int {
    let count = Mutex(0)
    try await SnipStoreUse.$observer.withValue({ use in
      if use == .fullRead { count.withLock { $0 += 1 } }
    }) { try await operation() }
    return count.withLock { $0 }
  }

  /// Runs `interruption` once, while an action reads the library and holds its store lock.
  private func duringTheFirstRead(
    _ interruption: @escaping @Sendable () -> Void, _ operation: () async throws -> Void
  ) async throws {
    let isFirst = Mutex(true)
    try await SnipStoreUse.$observer.withValue({ use in
      guard use == .fullRead, isFirst.withLock({ first in
        defer { first = false }
        return first
      }) else { return }
      interruption()
    }) { try await operation() }
    let neverRead = isFirst.withLock { $0 }
    XCTAssertFalse(neverRead, "The action never read the library")
  }

  private func assertInvalidStore(
    _ action: String, line: UInt = #line, _ operation: () async throws -> Void
  ) async {
    do {
      try await operation()
      XCTFail("\(action) must report the broken store", line: line)
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, .invalidStore, action, line: line)
    }
  }

  private func removeStoreFiles(at url: URL) throws {
    for suffix in ["", "-wal", "-shm"] {
      let file = URL(fileURLWithPath: url.path + suffix)
      if FileManager.default.fileExists(atPath: file.path) {
        try FileManager.default.removeItem(at: file)
      }
    }
  }
}

private func addCommand(_ content: String) -> SnipLibraryCommand {
  .add(content: content, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
    attachmentURLs: [], requestID: UUID(), now: Date())
}

private func update(_ id: UUID, _ content: String) -> SnipLibraryCommand {
  .update(id: id, content: content, attachmentURLs: nil, expectedUpdatedAt: nil, now: Date())
}

private func write(_ content: String, to library: SwiftDataSnipLibrary) async throws -> Snip {
  let update = try await library.perform(addCommand(content), sortedBy: .manual)
  return try XCTUnwrap(update.snapshot.snips.first { $0.content == content })
}

/// Blocks until `work` ends on another task, and returns its error.
private func finish(_ work: @escaping @Sendable () async throws -> Void) -> (any Error)? {
  let failure = Mutex<(any Error)?>(nil)
  let ended = DispatchSemaphore(value: 0)
  Task.detached {
    do { try await work() } catch { failure.withLock { $0 = error } }
    ended.signal()
  }
  guard ended.wait(timeout: .now() + 60) == .success else { return CancellationError() }
  return failure.withLock { $0 }
}

/// The library an app session uses, over a synced store or the original local one.
private struct World {
  let root: URL
  let storeURL: URL
  let persistence: SwiftDataSyncModePersistence
  let session: SavedSnipsSession
  let snips: [Snip]

  init(sync: Bool, contents: [String]) async throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("LibraryReadCountTests-\(UUID().uuidString)")
    let modeRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
    let localURL = root.appendingPathComponent("Local", isDirectory: true)
      .appendingPathComponent("snips.store")
    if sync {
      let seeded = try SwiftDataSyncModePersistence(rootURL: modeRoot)
      try await seeded.seedEmptyActiveStore(namespace: Self.namespace())
    }
    let assembly = SnipLibraryAssembly(
      library: try SwiftDataSnipLibrary(storeURL: localURL), syncModeRootURL: modeRoot)
    persistence = try XCTUnwrap(assembly.syncModeStore).persistence
    let active = try await persistence.snapshot().activeStore
    storeURL = sync ? await persistence.storeFileURL(active) : localURL
    for content in contents {
      _ = try await assembly.library.perform(addCommand(content), sortedBy: .manual)
    }
    let snapshot = try await assembly.library.checkedSnapshot(sortedBy: .manual)
    snips = contents.compactMap { content in snapshot.snips.first { $0.content == content } }
    session = SavedSnipsSession(
      library: assembly.library, userActions: assembly.userActions,
      userActionsFactory: assembly.userActionsFactory, recoveryScope: SnipRecoveryScope("read-count"))
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  static func namespace() -> ICloudSyncNamespaceBinding {
    ICloudSyncNamespaceBinding(scope: "private", accountLineage: "read-count", generation: UUID(),
      zones: [ICloudSyncZoneBinding(name: "SnipSnap", ownerName: "test-owner")])
  }
}
