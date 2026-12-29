import Darwin
import Foundation
import SnipSnapCore
import Synchronization
import XCTest

@testable import SnipSnapPersistence

/// Two running copies of the app share one library. Each cleans up files without seeing the other's
/// pending Undo.
final class UndoAcrossCopiesTests: XCTestCase {
  func testUndoKeepsTheFileWhenAnotherCopyCleansUp() async throws {
    let world = try await World()
    defer { world.remove() }
    let token = UUID()
    _ = try await world.first.delete(ids: [world.snips[0].id], token: token, sortedBy: .manual)

    try await world.change(world.second)
    let undone = try await world.first.restoreDeletion(token: token, sortedBy: .manual)

    try world.assertHasFile(world.snips[0], in: XCTUnwrap(undone))
  }

  func testBothCopiesCanUndoTheirOwnDeletion() async throws {
    let world = try await World()
    defer { world.remove() }
    let (firstToken, secondToken) = (UUID(), UUID())
    _ = try await world.first.delete(ids: [world.snips[0].id], token: firstToken, sortedBy: .manual)
    _ = try await world.second.delete(ids: [world.snips[1].id], token: secondToken, sortedBy: .manual)

    _ = try await world.first.restoreDeletion(token: firstToken, sortedBy: .manual)
    let undone = try await world.second.restoreDeletion(token: secondToken, sortedBy: .manual)

    let update = try XCTUnwrap(undone)
    try world.assertHasFile(world.snips[0], in: update)
    try world.assertHasFile(world.snips[1], in: update)
  }

  func testRecordsNameOnlyFilesAndEndWithTheirUndo() async throws {
    for end in UndoEnd.allCases {
      let world = try await World()
      defer { world.remove() }
      let snip = world.snips[0]
      let token = UUID()
      _ = try await world.first.delete(ids: [snip.id], token: token, sortedBy: .manual)
      let record = try XCTUnwrap(world.records().first, "\(end)")
      let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
      XCTAssertEqual(Set(json.keys), ["attachmentIDs"], "\(end)")
      XCTAssertEqual(json["attachmentIDs"] as? [String], snip.attachments.map(\.id.uuidString), "\(end)")

      switch end {
      case .undone: _ = try await world.first.restoreDeletion(token: token, sortedBy: .manual)
      case .dismissed: await world.first.discardDeletion(token: token, sortedBy: .manual)
      case .anotherChange: try await world.change(world.first)
      case .libraryReplaced:
        await world.first.replaceLibrary(
          world.persistence.lazyActiveLibrary(), recoveryScope: nil, sortedBy: .manual)
      }

      XCTAssertEqual(try world.records(), [], "\(end)")
      try await world.change(world.second)
      XCTAssertEqual(world.hasFile(snip), end == .undone, "\(end): nothing else keeps the file")
    }
  }

  private enum UndoEnd: CaseIterable { case undone, dismissed, anotherChange, libraryReplaced }

  func testARecordInAReplacedStoreEndsWithItsUndoAndStaysOutOfTheNewStore() async throws {
    let world = try await World()
    defer { world.remove() }
    let token = UUID()
    _ = try await world.first.delete(ids: [world.snips[0].id], token: token, sortedBy: .manual)
    try await world.persistence.seedEmptyActiveStore(
      namespace: ICloudSyncNamespaceBinding(
        scope: "private", accountLineage: "undo-across-copies", generation: UUID(),
        zones: [ICloudSyncZoneBinding(name: "SnipSnap", ownerName: "test-owner")]))

    let store = try await world.persistence.storeFileURL(world.persistence.snapshot().activeStore)
    XCTAssertNotEqual(store, world.storeURL)
    XCTAssertEqual(try world.records(besideStoreAt: store), [])
    let undone = try await world.first.restoreDeletion(token: token, sortedBy: .manual)

    XCTAssertNil(undone)
    XCTAssertEqual(try world.records(), [])
  }

  func testAFailedUndoKeepsTheFileForARetry() async throws {
    let world = try await World()
    defer { world.remove() }
    let failure = SaveFailure()
    let session = SavedSnipsSession(library: try world.library(failure))
    let token = UUID()
    _ = try await session.delete(ids: [world.snips[0].id], token: token, sortedBy: .manual)
    failure.isOn = true
    do {
      _ = try await session.restoreDeletion(token: token, sortedBy: .manual)
      XCTFail("The save should fail")
    } catch is SaveFailure.Failure {}
    failure.isOn = false

    try await world.change(world.second)
    let undone = try await session.restoreDeletion(token: token, sortedBy: .manual)

    try world.assertHasFile(world.snips[0], in: XCTUnwrap(undone))
  }

  func testAFailedDeletionLeavesNoRecordAndKeepsTheEarlierOne() async throws {
    let world = try await World()
    defer { world.remove() }
    let failure = SaveFailure()
    let session = SavedSnipsSession(library: try world.library(failure))
    let token = UUID()
    _ = try await session.delete(ids: [world.snips[0].id], token: token, sortedBy: .manual)
    let earlier = try world.records()
    failure.isOn = true
    do {
      _ = try await session.delete(ids: [world.snips[1].id], token: UUID(), sortedBy: .manual)
      XCTFail("The save should fail")
    } catch is SaveFailure.Failure {}
    failure.isOn = false

    XCTAssertEqual(earlier.count, 1)
    XCTAssertEqual(try world.records(), earlier)
    try await world.change(world.second)
    let undone = try await session.restoreDeletion(token: token, sortedBy: .manual)
    try world.assertHasFile(world.snips[0], in: XCTUnwrap(undone))
  }

  /// Cleanup takes the store lock before it looks, so it can't see or remove an unfinished record.
  func testARecordIsLockedAndCompleteBeforeTheDeletionSaves() async throws {
    let world = try await World()
    defer { world.remove() }
    let observed = Mutex<[String]>([])
    let library = try SwiftDataSnipLibrary(
      storeURL: world.storeURL,
      afterMutationBeforeSave: {
        let record = try XCTUnwrap(world.records().first)
        let decoded = try JSONDecoder().decode(PendingUndoRecord.self, from: Data(contentsOf: record))
        for url in [record, world.storeURL.appendingPathExtension("lock")] {
          let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
          defer { close(descriptor) }
          let isHeld = flock(descriptor, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
          observed.withLock { $0.append("\(url.pathExtension) held=\(isHeld)") }
        }
        let namesTheFile = decoded.attachmentIDs == world.snips[0].attachments.map(\.id)
        observed.withLock { $0.append("names the file=\(namesTheFile)") }
      })

    _ = try await SavedSnipsSession(library: library)
      .delete(ids: [world.snips[0].id], token: UUID(), sortedBy: .manual)

    XCTAssertEqual(observed.withLock { $0 }, ["json held=true", "lock held=true", "names the file=true"])
  }

  func testAResultThatOutlivesItsSessionKeepsNothing() async throws {
    let world = try await World()
    defer { world.remove() }
    var session: SavedSnipsSession? = SavedSnipsSession(library: try world.library(SaveFailure()))
    let result = try await session?.deleteWithResult(
      ids: [world.snips[0].id], token: UUID(), sortedBy: .manual)
    XCTAssertEqual(try world.records().count, 1)

    session = nil

    XCTAssertEqual(try world.records(), [])
    withExtendedLifetime(result) {}
  }

  func testADeletionAndItsUndoWorkWhenTheRecordCannotBeWritten() async throws {
    let world = try await World()
    defer { world.remove() }
    try Data().write(to: world.recordFolder())
    let token = UUID()

    let deleted = try await world.first.delete(ids: [world.snips[0].id], token: token, sortedBy: .manual)
    let undone = try await world.first.restoreDeletion(token: token, sortedBy: .manual)

    XCTAssertEqual(deleted.snapshot.snips.map(\.id), [world.snips[1].id])
    try world.assertHasFile(world.snips[0], in: XCTUnwrap(undone))
  }

  /// The lock has to work between processes, and has to go when one is killed.
  func testAnotherProcessKeepsItsFilesUntilItIsKilled() async throws {
    let world = try await World()
    defer { world.remove() }
    let ready = world.root.appendingPathComponent("ready")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = [
      "-XCTest", "SnipSnapPersistenceTests.UndoAcrossCopiesTests/testDeletesAndWaitsInTheOtherProcess",
      Bundle(for: Self.self).bundlePath,
    ]
    process.environment = ProcessInfo.processInfo.environment.merging([
      Self.otherProcessStore: world.storeURL.path, Self.otherProcessReady: ready.path,
    ]) { _, new in new }
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    defer { kill(process.processIdentifier, SIGKILL) }
    let deadline = ContinuousClock.now + .seconds(30)
    while !FileManager.default.fileExists(atPath: ready.path), process.isRunning, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "The other process deleted the snip")

    try await world.change(world.second)
    XCTAssertEqual(try world.records().count, 1)
    XCTAssertTrue(world.hasFile(world.snips[0]))

    kill(process.processIdentifier, SIGKILL)
    process.waitUntilExit()
    XCTAssertEqual(try world.records().count, 1, "A killed app can't remove its record")
    try await world.change(world.second)
    XCTAssertEqual(try world.records(), [])
    XCTAssertFalse(world.hasFile(world.snips[0]))
  }

  private static let otherProcessStore = "SNIP_SNAP_UNDO_TEST_STORE"
  private static let otherProcessReady = "SNIP_SNAP_UNDO_TEST_READY"

  /// Does nothing unless the test above starts it in another process.
  func testDeletesAndWaitsInTheOtherProcess() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let store = environment[Self.otherProcessStore], let ready = environment[Self.otherProcessReady]
    else { return }
    let session = SavedSnipsSession(library: try SwiftDataSnipLibrary(storeURL: URL(fileURLWithPath: store)))
    let snips = try await session.checkedSnapshot(sortedBy: .manual).snips
    let snip = try XCTUnwrap(snips.first { $0.content == "One" })
    _ = try await session.delete(ids: [snip.id], token: UUID(), sortedBy: .manual)
    try Data().write(to: URL(fileURLWithPath: ready))
    try await Task.sleep(for: .seconds(60))
    withExtendedLifetime(session) {}
  }

  /// A helper that outlives the app must not keep its lock.
  func testChildProcessesDoNotInheritTheLock() async throws {
    let world = try await World()
    defer { world.remove() }
    _ = try await world.first.delete(ids: [world.snips[0].id], token: UUID(), sortedBy: .manual)
    let name = try XCTUnwrap(world.records().first).lastPathComponent

    var flags: [Int32] = []
    for descriptor in 0..<min(getdtablesize(), 4096) {
      var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
      guard fcntl(descriptor, F_GETPATH, &path) == 0,
        path.withUnsafeBufferPointer({ String(cString: $0.baseAddress!) }).hasSuffix(name)
      else { continue }
      flags.append(fcntl(descriptor, F_GETFD))
    }

    XCTAssertEqual(flags.map { $0 & FD_CLOEXEC }, [FD_CLOEXEC])
  }

  /// The system drops the lock of an app that crashed, was killed or quit.
  func testARecordThatNoAppHoldsIsRemovedAndKeepsNothing() async throws {
    for contents in ["{\"attachmentIDs\":[\"\(UUID().uuidString)\"]}", "{"] {
      let world = try await World()
      defer { world.remove() }
      let unused = try world.addUnusedFile()
      let named = contents.replacingOccurrences(
        of: "[A-F0-9-]{36}", with: unused.deletingLastPathComponent().lastPathComponent, options: .regularExpression)
      try FileManager.default.createDirectory(at: world.recordFolder(), withIntermediateDirectories: true)
      try Data(named.utf8).write(to: world.recordFolder().appendingPathComponent("\(UUID().uuidString).json"))

      try await world.change(world.second)

      XCTAssertEqual(try world.records(), [], named)
      XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path), named)
    }
  }

  /// Retry Undo has no time limit.
  func testAnOldUndoStillHasItsFile() async throws {
    let world = try await World()
    defer { world.remove() }
    let token = UUID()
    _ = try await world.first.delete(ids: [world.snips[0].id], token: token, sortedBy: .manual)
    for url in try world.records() + [world.recordFolder()] {
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: -30 * 24 * 60 * 60)], ofItemAtPath: url.path)
    }

    try await world.change(world.second)
    let undone = try await world.first.restoreDeletion(token: token, sortedBy: .manual)

    try world.assertHasFile(world.snips[0], in: XCTUnwrap(undone))
  }

  func testAHeldRecordThatCannotBeReadKeepsEveryFileUntilItsUndoEnds() async throws {
    let world = try await World()
    defer { world.remove() }
    let token = UUID()
    _ = try await world.first.delete(ids: [world.snips[0].id], token: token, sortedBy: .manual)
    let handle = try FileHandle(forWritingTo: XCTUnwrap(world.records().first))
    try handle.truncate(atOffset: 1)
    try handle.close()
    let unused = try world.addUnusedFile()

    try await world.change(world.second)
    XCTAssertTrue(world.hasFile(world.snips[0]))
    XCTAssertTrue(FileManager.default.fileExists(atPath: unused.path))

    await world.first.discardDeletion(token: token, sortedBy: .manual)
    XCTAssertFalse(world.hasFile(world.snips[0]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path))
  }

  func testAFolderThatCannotBeListedStopsCleanupForOnlyADay() async throws {
    for isOld in [false, true] {
      let world = try await World()
      defer { world.remove() }
      let unused = try world.addUnusedFile()
      try Data().write(to: world.recordFolder())
      let changed = Date(timeIntervalSinceNow: isOld ? -25 * 60 * 60 : 0)
      try FileManager.default.setAttributes(
        [.modificationDate: changed], ofItemAtPath: world.recordFolder().path)

      try await world.change(world.second)

      XCTAssertEqual(FileManager.default.fileExists(atPath: unused.path), !isOld, "isOld=\(isOld)")
    }
  }

  func testARecordThatCannotBeOpenedStopsCleanupForOnlyADay() async throws {
    for isOld in [false, true] {
      let world = try await World()
      defer { world.remove() }
      let unused = try world.addUnusedFile()
      try FileManager.default.createDirectory(at: world.recordFolder(), withIntermediateDirectories: true)
      let record = world.recordFolder().appendingPathComponent("\(UUID().uuidString).json")
      try Data("{}".utf8).write(to: record)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0, .modificationDate: Date(timeIntervalSinceNow: isOld ? -25 * 60 * 60 : 0)],
        ofItemAtPath: record.path)

      try await world.change(world.second)

      XCTAssertEqual(FileManager.default.fileExists(atPath: unused.path), !isOld, "isOld=\(isOld)")
    }
  }

  func testCleanupLeavesFilesThatAreNotRecords() async throws {
    let world = try await World()
    defer { world.remove() }
    let unused = try world.addUnusedFile()
    let folder = world.recordFolder()
    let nested = folder.appendingPathComponent("\(UUID().uuidString).json/kept.txt")
    try FileManager.default.createDirectory(
      at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
    let others = [nested, folder.appendingPathComponent("manifest.json"), folder.appendingPathComponent("notes")]
    for url in others { try Data("Kept".utf8).write(to: url) }

    try await world.change(world.second)

    for url in others { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path), "Cleanup still ran")
  }

  func testALaterVersionCanAddFieldsToARecord() async throws {
    let world = try await World()
    defer { world.remove() }
    _ = try await world.first.delete(ids: [world.snips[0].id], token: UUID(), sortedBy: .manual)
    let record = try XCTUnwrap(world.records().first)
    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
    json["later"] = ["field": [UUID().uuidString]]
    // Writing in place keeps the lock.
    let handle = try FileHandle(forWritingTo: record)
    try handle.write(contentsOf: JSONSerialization.data(withJSONObject: json))
    try handle.close()
    let unused = try world.addUnusedFile()

    try await world.change(world.second)

    XCTAssertTrue(world.hasFile(world.snips[0]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path), "Cleanup still ran")
  }

  /// Sync can give an attachment a new ID and leave its file in the folder named for the old one.
  func testARecordNamesTheFolderOfAFileWhoseIDChanged() async throws {
    let world = try await World()
    defer { world.remove() }
    let folderID = UUID()
    var snip = world.snips[0]
    snip.attachments[0].relativePath = "\(folderID.uuidString)/One.txt"

    let hold = PendingUndoRecord.hold(filesOf: [snip], besideStoreAt: world.storeURL)

    XCTAssertNotNil(hold)
    XCTAssertEqual(
      PendingUndoRecord.heldAttachmentIDs(besideStoreAt: world.storeURL), [snip.attachments[0].id, folderID])
    withExtendedLifetime(hold) {}
  }

  func testCleanupRemovesOtherUnusedFilesDuringAnUndo() async throws {
    let world = try await World()
    defer { world.remove() }
    _ = try await world.first.delete(ids: [world.snips[0].id], token: UUID(), sortedBy: .manual)
    let unused = try world.addUnusedFile()

    try await world.change(world.second)

    XCTAssertTrue(world.hasFile(world.snips[0]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path))
  }

  func testDeletingASnipWithoutFilesWritesNoRecord() async throws {
    let world = try await World()
    defer { world.remove() }
    let added = try await world.first.perform(
      .add(
        content: "Text", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
        attachmentURLs: [], requestID: UUID(), now: Date()),
      sortedBy: .manual)
    let text = try XCTUnwrap(added.snapshot.snips.first { $0.content == "Text" })

    _ = try await world.first.delete(ids: [text.id], token: UUID(), sortedBy: .manual)

    XCTAssertFalse(FileManager.default.fileExists(atPath: world.recordFolder().path))
  }
}

private final class SaveFailure: @unchecked Sendable {
  struct Failure: Error {}
  private let lock = NSLock()
  private var value = false
  var isOn: Bool {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
}

/// Two copies of the app on one library that holds two snips, each with a file.
private struct World {
  let root: URL
  let persistence: SwiftDataSyncModePersistence
  let first: SavedSnipsSession
  let second: SavedSnipsSession
  let snips: [Snip]
  let storeURL: URL

  init() async throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("UndoAcrossCopiesTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let modeRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
    persistence = try SwiftDataSyncModePersistence(rootURL: modeRoot)
    first = SavedSnipsSession(library: persistence.lazyActiveLibrary())
    var added: [Snip] = []
    for name in ["One", "Two"] {
      let file = root.appendingPathComponent("\(name).txt")
      try Data(name.utf8).write(to: file)
      let update = try await first.perform(
        .add(
          content: name, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
          attachmentURLs: [file], requestID: UUID(), now: Date()),
        sortedBy: .manual)
      added.append(try XCTUnwrap(update.snapshot.snips.first { $0.content == name }))
    }
    snips = added
    storeURL = try await persistence.storeFileURL(persistence.snapshot().activeStore)
    second = SavedSnipsSession(
      library: try SwiftDataSyncModePersistence(rootURL: modeRoot).lazyActiveLibrary())
  }

  /// Any saved change ends with a cleanup.
  func change(_ session: SavedSnipsSession) async throws {
    _ = try await session.perform(
      .createList(name: UUID().uuidString, systemImage: "folder", color: nil), sortedBy: .manual)
  }

  /// The same store, opened by a copy whose saves can fail.
  func library(_ failure: SaveFailure) throws -> SwiftDataSnipLibrary {
    try SwiftDataSnipLibrary(
      storeURL: storeURL, afterMutationBeforeSave: { if failure.isOn { throw SaveFailure.Failure() } })
  }

  func recordFolder(besideStoreAt url: URL? = nil) -> URL {
    (url ?? storeURL).deletingLastPathComponent().appendingPathComponent("PendingUndo", isDirectory: true)
  }

  func records(besideStoreAt url: URL? = nil) throws -> [URL] {
    let folder = recordFolder(besideStoreAt: url)
    guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
  }

  func hasFile(_ snip: Snip) -> Bool {
    let folder = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: storeURL)
    return snip.attachments.allSatisfy {
      FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.relativePath).path)
    }
  }

  func addUnusedFile() throws -> URL {
    let file = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: storeURL)
      .appendingPathComponent("\(UUID().uuidString)/unused.txt")
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("Unused".utf8).write(to: file)
    return file
  }

  func assertHasFile(
    _ snip: Snip, in update: SnipLibraryUpdate, file: StaticString = #filePath, line: UInt = #line
  ) throws {
    let restored = try XCTUnwrap(
      update.snapshot.snips.first { $0.id == snip.id }, "The snip is back", file: file, line: line)
    let id = try XCTUnwrap(restored.attachments.first, file: file, line: line).id
    let url = try XCTUnwrap(update.snapshot.attachmentURLs[id], file: file, line: line)
    XCTAssertEqual(try? Data(contentsOf: url), Data(snip.content.utf8), "The file is intact", file: file, line: line)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }
}
