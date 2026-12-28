import Foundation
import SnipSnapCore
import SwiftData
import Synchronization
import XCTest

@testable import SnipSnapPersistence

final class SavedSnipsSessionDeletionTests: XCTestCase {
  func testDeleteCanBeRestoredOnceWithItsToken() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let library = try JSONSnipLibrary(fileURL: root.appendingPathComponent("snips.json"))
    let added = try await library.add(content: "Keep me", origin: .quickEntry)
    let snip = try XCTUnwrap(added)
    let session = SavedSnipsSession(library: library)
    let token = UUID()

    let deleted = try await session.deleteWithResult(ids: [snip.id], token: token, sortedBy: .manual)
    XCTAssertTrue(deleted.update.snapshot.snips.isEmpty)
    let wrongTokenResult = try await session.restoreDeletion(token: UUID(), sortedBy: .manual)
    XCTAssertNil(wrongTokenResult)

    let restored = try await session.restoreDeletion(token: token, sortedBy: .manual)
    XCTAssertEqual(restored?.snapshot.snips.map(\.id), [snip.id])
    let secondRestore = try await session.restoreDeletion(token: token, sortedBy: .manual)
    XCTAssertNil(secondRestore)
  }

  func testNewDeleteReplacesThePriorPendingDelete() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try JSONSnipLibrary(fileURL: root.appendingPathComponent("snips.json"))
    let firstAdded = try await library.add(content: "First", origin: .quickEntry)
    let secondAdded = try await library.add(content: "Second", origin: .quickEntry)
    let first = try XCTUnwrap(firstAdded)
    let second = try XCTUnwrap(secondAdded)
    let session = SavedSnipsSession(library: library)
    let firstToken = UUID()
    let secondToken = UUID()

    _ = try await session.deleteWithResult(ids: [first.id], token: firstToken, sortedBy: .manual)
    _ = try await session.deleteWithResult(ids: [second.id], token: secondToken, sortedBy: .manual)

    let oldRestore = try await session.restoreDeletion(token: firstToken, sortedBy: .manual)
    XCTAssertNil(oldRestore)
    let restored = try await session.restoreDeletion(token: secondToken, sortedBy: .manual)
    XCTAssertEqual(restored?.snapshot.snips.map(\.id), [second.id])
  }

  func testFailedCommandKeepsThePendingDelete() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try JSONSnipLibrary(fileURL: root.appendingPathComponent("snips.json"))
    let added = try await library.add(content: "Keep me", origin: .quickEntry)
    let snip = try XCTUnwrap(added)
    let session = SavedSnipsSession(library: library)
    let token = UUID()

    _ = try await session.deleteWithResult(ids: [snip.id], token: token, sortedBy: .manual)
    do {
      _ = try await session.performWithResult(
        .update(
          id: UUID(),
          content: "Missing",
          attachmentURLs: nil,
          expectedUpdatedAt: nil,
          now: Date()
        ),
        sortedBy: .manual
      )
      XCTFail("Updating a missing snip must fail.")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, .snipNotFound)
    }

    let restored = try await session.restoreDeletion(token: token, sortedBy: .manual)
    XCTAssertEqual(restored?.snapshot.snips.map(\.id), [snip.id])
  }

  func testDeletedAttachmentIsKeptUntilTheToastIsDiscarded() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("snips.store"))
    let input = root.appendingPathComponent("note.txt")
    try Data("Note".utf8).write(to: input)
    let added = try await add("Attached", attachmentURLs: [input], to: library)
    let snip = added.snip
    let storedURL = try XCTUnwrap(added.attachmentURLs.first)
    let session = SavedSnipsSession(library: library)
    let token = UUID()

    _ = try await session.deleteWithResult(ids: [snip.id], token: token, sortedBy: .manual)
    XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))

    await session.discardDeletion(token: token, sortedBy: .manual)
    XCTAssertFalse(FileManager.default.fileExists(atPath: storedURL.path))
  }

  func testUndoKeepsTheFileOfAnAttachmentSyncGaveANewID() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("snips.store")
    let library = ReopeningLibrary(storeURL: storeURL)
    let folderID = UUID()
    let file = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: storeURL)
      .appendingPathComponent("\(folderID.uuidString)/note.txt")
    let snip = Snip(
      content: "Attached", origin: .quickEntry,
      attachments: [SnipAttachment(
        id: UUID(), fileName: "note.txt", relativePath: "\(folderID.uuidString)/note.txt",
        contentType: nil, byteCount: 4
      )]
    )
    _ = try await library.perform(.restore(snips: [snip]), sortedBy: .manual)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try Data("Note".utf8).write(to: file)
    let session = SavedSnipsSession(library: library)
    let token = UUID()

    _ = try await session.deleteWithResult(ids: [snip.id], token: token, sortedBy: .manual)
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    _ = try await session.restoreDeletion(token: token, sortedBy: .manual)
    XCTAssertEqual(try Data(contentsOf: file), Data("Note".utf8))
  }

  func testAFilePutToUseWhileAChangeSavesIsKeptUntilItIsUnused() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let used = Mutex<Set<UUID>>([])
    let nowUsed = Mutex<Set<UUID>>([])
    let library = try SwiftDataSnipLibrary(
      storeURL: root.appendingPathComponent("snips.store"),
      afterMutationBeforeSave: { nowUsed.withLock { ids in used.withLock { $0 = ids } } }
    )
    let input = root.appendingPathComponent("note.txt")
    try Data("Note".utf8).write(to: input)
    let added = try await add("Attached", attachmentURLs: [input], to: library)
    let storedURL = try XCTUnwrap(added.attachmentURLs.first)
    let session = SavedSnipsSession(library: library, attachmentsInUse: { used.withLock { $0 } })

    nowUsed.withLock { $0 = Set(added.snip.attachments.map(\.id)) }
    _ = try await session.perform(
      .update(id: added.snip.id, content: "Attached", attachmentURLs: [], expectedUpdatedAt: nil, now: Date()),
      sortedBy: .manual
    )
    XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))

    nowUsed.withLock { $0 = [] }
    used.withLock { $0 = [] }
    _ = try await session.perform(
      .update(id: added.snip.id, content: "Edited", attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()),
      sortedBy: .manual
    )
    XCTAssertFalse(FileManager.default.fileExists(atPath: storedURL.path))
  }

  func testAChangeKeepsTheFileOfAnAttachmentWhoseSnipHasNotSyncedYet() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = root.appendingPathComponent("snips.store")
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let snip = try await add("Other", to: library).snip
    let waiting = SnipAttachment(
      id: UUID(), fileName: "note.txt", relativePath: "\(UUID().uuidString)/note.txt",
      contentType: nil, byteCount: 4
    )
    let file = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: storeURL)
      .appendingPathComponent(waiting.relativePath)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try Data("Note".utf8).write(to: file)
    let container = await library.container
    let context = SwiftDataSnipLibrary.makeContext(container: try XCTUnwrap(container))
    context.insert(StoredAttachmentRecord(waiting))
    try context.save()
    let session = SavedSnipsSession(library: library)

    let edited = try await session.performWithResult(
      .update(id: snip.id, content: "Edited", attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()),
      sortedBy: .manual
    )

    XCTAssertTrue(edited.didChange)
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
  }

  func testUnknownAttachmentUseSkipsTheCleanup() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("snips.store"))
    let input = root.appendingPathComponent("note.txt")
    try Data("Note".utf8).write(to: input)
    let added = try await add("Attached", attachmentURLs: [input], to: library)
    let storedURL = try XCTUnwrap(added.attachmentURLs.first)
    let session = SavedSnipsSession(library: library, attachmentsInUse: { nil })

    _ = try await session.perform(
      .update(
        id: added.snip.id, content: "Attached", attachmentURLs: [], expectedUpdatedAt: nil,
        now: Date()
      ),
      sortedBy: .manual
    )

    XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))
  }

  func testRemovingAnAttachmentInAnEditDeletesItsFile() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("snips.store"))
    let input = root.appendingPathComponent("note.txt")
    try Data("Note".utf8).write(to: input)
    let added = try await add("Attached", attachmentURLs: [input], to: library)
    let storedURL = try XCTUnwrap(added.attachmentURLs.first)
    let session = SavedSnipsSession(library: library)

    _ = try await session.perform(
      .update(id: added.snip.id, content: "Attached", attachmentURLs: [], expectedUpdatedAt: nil, now: Date()),
      sortedBy: .manual
    )

    XCTAssertFalse(FileManager.default.fileExists(atPath: storedURL.path))
  }

  func testFailedRestoreKeepsTheDeletedSnipForRetry() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let library = RestoreFailingLibrary(
      base: try JSONSnipLibrary(fileURL: root.appendingPathComponent("snips.json"))
    )
    let added = try await library.base.add(content: "Keep me", origin: .quickEntry)
    let snip = try XCTUnwrap(added)
    let session = SavedSnipsSession(library: library)
    let token = UUID()
    _ = try await session.delete(ids: [snip.id], token: token, sortedBy: .manual)

    do {
      _ = try await session.restoreDeletion(token: token, sortedBy: .manual)
      XCTFail("The restore must report the failed write.")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, .storeUnavailable)
    }

    let retainsUndo = await session.retainsUndo(token: token)
    XCTAssertTrue(retainsUndo)
    let restored = try await session.restoreDeletion(token: token, sortedBy: .manual)
    XCTAssertEqual(restored?.snapshot.snips.map(\.id), [snip.id])
  }

  func testBackendNoOpsKeepDeletedAttachmentsAndUndoUntilARealMutation() async throws {
    let root = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("snips.store"))
    let input = root.appendingPathComponent("note.txt")
    try Data("Retained note".utf8).write(to: input)
    let added = try await add("Deleted", attachmentURLs: [input], to: library)
    let deleted = added.snip
    let remaining = try await add("Remaining", to: library).snip
    let storedURL = try XCTUnwrap(added.attachmentURLs.first)
    let session = SavedSnipsSession(library: library)
    let token = UUID()
    _ = try await session.deleteWithResult(ids: [deleted.id], token: token, sortedBy: .manual)
    let before = try await library.checkedSnapshot(sortedBy: .manual)
    let noOps: [SnipLibraryCommand] = [
      .moveChronologically(ids: [remaining.id], to: remaining.listID),
      .add(content: remaining.content, origin: .quickEntry, source: nil,
           listID: remaining.listID, attachmentURLs: [], requestID: remaining.requestID, now: Date()),
      .batch([]),
    ]

    for command in noOps {
      let result = try await session.performWithResult(command, sortedBy: .manual)
      XCTAssertFalse(result.didChange)
      XCTAssertEqual(result.update.snapshot, before)
      XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))
    }

    for ids: Set<UUID> in [[], [UUID()]] {
      let result = try await session.deleteWithResult(ids: ids, token: UUID(), sortedBy: .manual)
      XCTAssertFalse(result.didChange)
      XCTAssertEqual(result.update.snapshot, before)
      XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))
    }

    let restored = try await session.restoreDeletion(token: token, sortedBy: .manual)
    XCTAssertTrue(try XCTUnwrap(restored).snapshot.snips.contains { $0.id == deleted.id })
    XCTAssertEqual(try Data(contentsOf: storedURL), Data("Retained note".utf8))

    let nextToken = UUID()
    let nextDeletion = try await session.deleteWithResult(ids: [deleted.id], token: nextToken, sortedBy: .manual)
    XCTAssertTrue(nextDeletion.didChange)
    let mutation = try await session.performWithResult(.togglePinned(id: remaining.id), sortedBy: .manual)
    XCTAssertTrue(mutation.didChange)
    XCTAssertEqual(mutation.update.outcome, .none)
    XCTAssertFalse(FileManager.default.fileExists(atPath: storedURL.path))
    let stale = try await session.restoreDeletion(token: nextToken, sortedBy: .manual)
    XCTAssertNil(stale)
  }

  private func add(
    _ content: String,
    attachmentURLs: [URL] = [],
    to library: SwiftDataSnipLibrary
  ) async throws -> (snip: Snip, attachmentURLs: [URL]) {
    let update = try await library.perform(
      .add(
        content: content, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
        attachmentURLs: attachmentURLs, requestID: UUID(), now: Date()),
      sortedBy: .manual
    )
    guard case .add(.added(let id)) = update.outcome,
      let snip = update.snapshot.snips.first(where: { $0.id == id })
    else { throw SnipLibraryError.snipNotFound }
    return (snip, try snip.attachments.map { try XCTUnwrap(update.snapshot.attachmentURLs[$0.id]) })
  }

  private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("SavedSnipsSessionDeletionTests-\(UUID().uuidString)")
  }
}

/// Fails the first restore, then forwards everything.
private actor RestoreFailingLibrary: SnipLibrary {
  nonisolated let base: JSONSnipLibrary
  private var failsRestore = true

  init(base: JSONSnipLibrary) { self.base = base }

  func snapshot(sortedBy sortMode: SnipSortMode) async -> SnipLibrarySnapshot {
    await base.snapshot(sortedBy: sortMode)
  }

  func checkedSnapshot(sortedBy sortMode: SnipSortMode) async throws -> SnipLibrarySnapshot {
    try await base.checkedSnapshot(sortedBy: sortMode)
  }

  func perform(_ command: SnipLibraryCommand, sortedBy sortMode: SnipSortMode) async throws -> SnipLibraryUpdate {
    if case .restore = command, failsRestore {
      failsRestore = false
      throw SnipLibraryError.storeUnavailable
    }
    return try await base.perform(command, sortedBy: sortMode)
  }
}

/// Opens the store again for each command, as the iCloud library does.
private struct ReopeningLibrary: SnipLibrary {
  let storeURL: URL

  func snapshot(sortedBy sortMode: SnipSortMode) async -> SnipLibrarySnapshot {
    (try? await checkedSnapshot(sortedBy: sortMode)) ?? SnipLibrarySnapshot(snips: [], lists: [])
  }

  func checkedSnapshot(sortedBy sortMode: SnipSortMode) async throws -> SnipLibrarySnapshot {
    try await SwiftDataSnipLibrary(storeURL: storeURL).checkedSnapshot(sortedBy: sortMode)
  }

  func perform(
    _ command: SnipLibraryCommand, sortedBy sortMode: SnipSortMode
  ) async throws -> SnipLibraryUpdate {
    try await SwiftDataSnipLibrary(storeURL: storeURL).perform(command, sortedBy: sortMode)
  }
}
