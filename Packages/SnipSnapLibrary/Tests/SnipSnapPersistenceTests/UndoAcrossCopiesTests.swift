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
