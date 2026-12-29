import Foundation
import SnipSnapCore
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
      XCTAssertEqual(Set(json.keys), ["created", "attachmentIDs"], "\(end)")
      XCTAssertEqual(json["attachmentIDs"] as? [String], snip.attachments.map(\.id.uuidString), "\(end)")

      switch end {
      case .undone: _ = try await world.first.restoreDeletion(token: token, sortedBy: .manual)
      case .dismissed: await world.first.discardDeletion(token: token, sortedBy: .manual)
      case .anotherChange: try await world.change(world.first)
      case .libraryReplaced:
        await world.first.replaceLibrary(
          world.persistence.lazyActiveLibrary(), recoveryScope: nil, sortedBy: .manual)
      case .quit: await world.first.forgetDeletion()
      }

      XCTAssertEqual(try world.records(), [], "\(end)")
      try await world.change(world.second)
      XCTAssertEqual(world.hasFile(snip), end == .undone, "\(end): nothing else keeps the file")
    }
  }

  private enum UndoEnd: CaseIterable { case undone, dismissed, anotherChange, libraryReplaced, quit }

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

  /// A crash leaves the record behind. So does a clock that was wrong when it was written.
  func testARecordCountsForADayEitherSideOfNow() async throws {
    let hour: TimeInterval = 60 * 60
    for (age, isKept) in [(23 * hour, true), (25 * hour, false), (-23 * hour, true), (-25 * hour, false)] {
      for isDamaged in [false, true] {
        let label = "age=\(age / hour)h, isDamaged=\(isDamaged)"
        let world = try await World()
        defer { world.remove() }
        _ = try await world.first.delete(ids: [world.snips[0].id], token: UUID(), sortedBy: .manual)
        let record = try XCTUnwrap(world.records().first, label)
        let written = Date(timeIntervalSinceNow: -age)
        if isDamaged {
          try Data("{".utf8).write(to: record)
          try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: record.path)
        } else {
          let ids = world.snips[0].attachments.map(\.id)
          try JSONEncoder().encode(PendingUndoRecord(created: written, attachmentIDs: ids)).write(to: record)
        }

        try await world.change(world.second)

        XCTAssertEqual(world.hasFile(world.snips[0]), isKept, label)
        XCTAssertEqual(try world.records().count, isKept ? 1 : 0, label)
      }
    }
  }

  func testALaterVersionCanAddFieldsToARecord() async throws {
    let world = try await World()
    defer { world.remove() }
    _ = try await world.first.delete(ids: [world.snips[0].id], token: UUID(), sortedBy: .manual)
    let record = try XCTUnwrap(world.records().first)
    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
    json["later"] = ["field": [UUID().uuidString]]
    try JSONSerialization.data(withJSONObject: json).write(to: record)
    try Data("{}".utf8).write(to: world.recordFolder().appendingPathComponent("\(UUID().uuidString).json"))
    let unused = try world.addUnusedFile()

    try await world.change(world.second)

    XCTAssertTrue(world.hasFile(world.snips[0]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path), "Cleanup still ran")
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
