import Darwin
import Foundation
import SnipSnapCore
import SnipSnapTestSupport
import Synchronization
import XCTest

@testable import SnipSnapPersistence

/// A library that has not changed is not read again. Anything that changes its files is.
final class LibraryReadReuseTests: XCTestCase {
  private var root: URL!
  private var storeURL: URL { root.appendingPathComponent("snips.store") }

  override func setUp() {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("LibraryReadReuseTests-\(UUID().uuidString)")
  }

  override func tearDown() { try? FileManager.default.removeItem(at: root) }

  func testAnOpenLibraryReusesItsReadUntilACommandChangesIt() async throws {
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    _ = try await library.perform(add("First"), sortedBy: .manual)
    try await assertReads(library, ["First"], reused: false)
    try await assertReads(library, ["First"], reused: true)
    _ = try await library.perform(add("Second"), sortedBy: .manual)
    try await assertReads(library, ["First", "Second"], reused: false)
    try await assertReads(library, ["First", "Second"], reused: true)
  }

  func testSyncModeReusesAReadAcrossTheLibrariesItOpens() async throws {
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: namespace())
    let library = persistence.lazyActiveLibrary()
    _ = try await library.perform(add("First"), sortedBy: .manual)
    try await assertReads(library, ["First"], reused: false)
    try await assertReads(library, ["First"], reused: true)

    let store = try await persistence.snapshot().activeStore
    let outside = try SwiftDataSnipLibrary(storeURL: await persistence.storeFileURL(store))
    _ = try await outside.perform(add("Second"), sortedBy: .manual)
    try await assertReads(library, ["First", "Second"], reused: false)

    try await persistence.seedEmptyActiveStore(namespace: namespace())
    try await assertReads(library, [], reused: false)
  }

  func testAChangeFromAnotherProcessIsRead() async throws {
    let library = try await makeLibrary("Before")
    try await assertReads(library, ["Before"], reused: true)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [storeURL.path, "UPDATE ZSTOREDSNIPRECORD SET ZCONTENT = 'After!';"]
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
    try await assertReads(library, ["After!"], reused: false)
  }

  func testACheckpointIsReadAgain() async throws {
    let library = try await makeLibrary("Kept")
    try await assertReads(library, ["Kept"], reused: true)
    try StoreSQL.run(["PRAGMA wal_checkpoint(TRUNCATE)"], on: storeURL)
    try await assertReads(library, ["Kept"], reused: false)
    try await assertReads(library, ["Kept"], reused: true)
  }

  func testAnInPlaceChangeThatKeepsTheSizeAndDateIsRead() async throws {
    let cache = LibraryReadCache()
    let old = "Same length, old words", new = "Same length, new words"
    do { _ = try await makeLibrary(old, cache: cache) }
    try StoreSQL.run(["PRAGMA wal_checkpoint(TRUNCATE)"], on: storeURL)
    try await assertReads(try open(cache), [old], reused: false)
    try await assertReads(try open(cache), [old], reused: true)

    var info = stat()
    XCTAssertEqual(stat(storeURL.path, &info), 0)
    let file = try FileHandle(forUpdating: storeURL)
    let bytes = try XCTUnwrap(try file.readToEnd())
    let place = try XCTUnwrap(bytes.range(of: Data(old.utf8)))
    try file.seek(toOffset: UInt64(place.lowerBound))
    try file.write(contentsOf: Data(new.utf8))
    try file.close()
    var dates = [info.st_atimespec, info.st_mtimespec]
    XCTAssertEqual(utimensat(AT_FDCWD, storeURL.path, &dates, 0), 0)
    var after = stat()
    XCTAssertEqual(stat(storeURL.path, &after), 0)
    XCTAssertEqual(after.st_size, info.st_size)
    XCTAssertEqual(after.st_mtimespec.tv_nsec, info.st_mtimespec.tv_nsec)

    try await assertReads(try open(cache), [new], reused: false)
  }

  func testAStoreReplacedAtTheSamePathIsRead() async throws {
    let cache = LibraryReadCache()
    let held = try await makeLibrary("Old store", cache: cache)
    try await assertReads(held, ["Old store"], reused: true)
    let heldReuse = LibraryReadReuse(cache: cache, storeURL: storeURL)
    XCTAssertNotNil(heldReuse.revision())
    let otherURL = root.appendingPathComponent("Other/snips.store")
    do {
      let other = try SwiftDataSnipLibrary(storeURL: otherURL)
      _ = try await other.perform(add("New store"), sortedBy: .manual)
    }
    try StoreSQL.run(["PRAGMA wal_checkpoint(TRUNCATE)"], on: otherURL)
    try removeStore()
    try FileManager.default.copyItem(at: otherURL, to: storeURL)

    // The held library still has the removed file open. Its read must not answer for the new one.
    // SQLite usually fails that read, so check the guard itself too.
    XCTAssertNil(heldReuse.revision())
    _ = try? await held.checkedSnapshot(sortedBy: .manual)
    try await assertReads(try open(cache), ["New store"], reused: false)
  }

  func testARemovedOrDamagedStoreIsNotAnsweredFromMemory() async throws {
    let cache = LibraryReadCache()
    let held = try await makeLibrary("Gone", cache: cache)
    try await assertReads(held, ["Gone"], reused: true)
    try removeStore()
    try await assertReads(try open(cache), [], reused: false)
    withExtendedLifetime(held) {}

    try removeStore()
    try Data(repeating: 0x5A, count: 8_192).write(to: storeURL)
    XCTAssertThrowsError(try open(cache)) {
      XCTAssertEqual($0 as? SnipLibraryError, .invalidStore)
    }
  }

  func testALogThatCannotBeCheckedIsNotTakenForAnEmptyOne() throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("store".utf8).write(to: storeURL)
    let log = URL(fileURLWithPath: storeURL.path + "-wal")
    let noLog = try XCTUnwrap(StoreFileRevision(storeURL: storeURL))
    XCTAssertNil(noLog.log)

    // A link to itself makes the check fail without a missing file.
    try FileManager.default.createSymbolicLink(at: log, withDestinationURL: log)
    XCTAssertNil(StoreFileRevision(storeURL: storeURL))

    try FileManager.default.removeItem(at: log)
    try Data().write(to: log)
    XCTAssertEqual(StoreFileRevision(storeURL: storeURL), noLog)
  }

  func testAFileWithCoarseTimesIsReadEveryTime() async throws {
    let library = try await makeLibrary("Kept")
    try await assertReads(library, ["Kept"], reused: true)
    var times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 0), timespec(tv_sec: 1_700_000_000, tv_nsec: 0)]
    for suffix in ["", "-wal"] {
      XCTAssertEqual(utimensat(AT_FDCWD, storeURL.path + suffix, &times, 0), 0)
      try await assertReads(library, ["Kept"], reused: false)
      try await assertReads(library, ["Kept"], reused: false)
      times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 1), timespec(tv_sec: 1_700_000_000, tv_nsec: 1)]
      XCTAssertEqual(utimensat(AT_FDCWD, storeURL.path + suffix, &times, 0), 0)
      try await assertReads(library, ["Kept"], reused: false)
      try await assertReads(library, ["Kept"], reused: true)
      times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 0), timespec(tv_sec: 1_700_000_000, tv_nsec: 0)]
    }
  }

  func testAChangeThatLandsDuringAReadIsReadNext() async throws {
    let library = try await makeLibrary("Before")
    try StoreSQL.run(["UPDATE ZSTOREDSNIPRECORD SET ZCONTENT = 'First'"], on: storeURL)
    let url = storeURL
    let isFirst = Mutex(true)
    // The rows are read, but not kept yet, when this runs.
    let read = try await SnipStoreUse.$observer.withValue({ use in
      guard use == .fullRead, isFirst.withLock({ first in
        defer { first = false }
        return first
      }) else { return }
      do {
        try StoreSQL.run(["UPDATE ZSTOREDSNIPRECORD SET ZCONTENT = 'Second'"], on: url)
      } catch { XCTFail("\(error)") }
    }) { try await library.checkedSnapshot(sortedBy: .manual) }
    XCTAssertEqual(read.snips.map(\.content), ["First"])
    try await assertReads(library, ["Second"], reused: false)
  }

  // MARK: Helpers

  private func open(_ cache: LibraryReadCache) throws -> SwiftDataSnipLibrary {
    try SwiftDataSnipLibrary(storeURL: storeURL, readsOnOpen: false, readCache: cache)
  }

  /// Leaves a library that has read its one snip.
  private func makeLibrary(
    _ content: String, cache: LibraryReadCache = LibraryReadCache()
  ) async throws -> SwiftDataSnipLibrary {
    let library = try SwiftDataSnipLibrary(storeURL: storeURL, readCache: cache)
    _ = try await library.perform(add(content), sortedBy: .manual)
    _ = try await library.checkedSnapshot(sortedBy: .manual)
    return library
  }

  private func assertReads(
    _ library: any SnipLibrary, _ contents: Set<String>, reused: Bool, line: UInt = #line
  ) async throws {
    let uses = Mutex<[SnipStoreUse]>([])
    let read = try await SnipStoreUse.$observer.withValue({ use in
      uses.withLock { $0.append(use) }
    }) { try await library.checkedSnapshot(sortedBy: .manual) }
    XCTAssertEqual(Set(read.snips.map(\.content)), contents, line: line)
    XCTAssertEqual(uses.withLock { $0.contains(.reusedRead) }, reused, line: line)
  }

  private func removeStore() throws {
    for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: storeURL.path + suffix) {
      try FileManager.default.removeItem(atPath: storeURL.path + suffix)
    }
  }

  private func namespace() -> ICloudSyncNamespaceBinding {
    ICloudSyncNamespaceBinding(scope: "private", accountLineage: "reuse", generation: UUID(),
      zones: [ICloudSyncZoneBinding(name: "SnipSnap", ownerName: "test-owner")])
  }

  private func add(_ content: String) -> SnipLibraryCommand {
    .add(content: content, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
      attachmentURLs: [], requestID: UUID(), now: Date())
  }
}
