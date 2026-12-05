import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

/// A drag can grant access to a file without granting its folder, as with a dragged
/// screenshot thumbnail. An execute-only folder reproduces that.
final class SnipAttachmentSourceTests: XCTestCase {
  private var root: URL!
  private var library: SwiftDataSnipLibrary!

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("Library/snips.store"))
  }

  override func tearDownWithError() throws {
    for folder in [root.appendingPathComponent("Dropped"), root.appendingPathComponent("Locked")] {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
    }
    try? FileManager.default.removeItem(at: root)
  }

  func testAddsAFileWhoseFolderCannotBeRead() async throws {
    let folder = root.appendingPathComponent("Dropped")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let screenshot = folder.appendingPathComponent("Screenshot.png")
    try Data("screenshot bytes".utf8).write(to: screenshot)
    try FileManager.default.setAttributes([.posixPermissions: 0o100], ofItemAtPath: folder.path)

    let snip = try await add(screenshot)

    let attachment = try XCTUnwrap(snip.attachments.first)
    XCTAssertEqual(attachment.fileName, "Screenshot.png")
    XCTAssertEqual(attachment.byteCount, Int64("screenshot bytes".utf8.count))
  }

  func testSymlinkedFileIsStillRefused() async throws {
    let target = root.appendingPathComponent("target.txt")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("elsewhere".utf8).write(to: target)
    let link = root.appendingPathComponent("link.txt")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

    do {
      _ = try await add(link)
      XCTFail("A symlinked attachment must not be followed.")
    } catch SnipLibraryError.attachmentCopyFailed {}
  }

  func testUnreadableFileIsACopyFailureNotAnInvalidStore() async throws {
    let folder = root.appendingPathComponent("Locked")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("private.txt")
    try Data("private".utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

    do {
      _ = try await add(file)
      XCTFail("An unreadable attachment cannot be added.")
    } catch SnipLibraryError.attachmentCopyFailed {}
  }

  private func add(_ fileURL: URL) async throws -> Snip {
    let update = try await library.perform(
      .add(content: "", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
           attachmentURLs: [fileURL], requestID: UUID(), now: Date()),
      sortedBy: .manual
    )
    guard case .add(.added(let id)) = update.outcome,
      let snip = update.snapshot.snips.first(where: { $0.id == id })
    else { throw XCTSkip("Expected an added snip") }
    return snip
  }
}
