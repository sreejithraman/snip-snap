import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

/// macOS can grant a dropped file while refusing to list its folder, as with a dragged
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

  func testAddsAFileWhoseFolderCannotBeListed() async throws {
    let folder = root.appendingPathComponent("Dropped")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let screenshot = folder.appendingPathComponent("Screenshot.png")
    let bytes = Data("screenshot bytes".utf8)
    try bytes.write(to: screenshot)
    try FileManager.default.setAttributes([.posixPermissions: 0o100], ofItemAtPath: folder.path)

    let (snip, snapshot) = try await add(screenshot)

    let attachment = try XCTUnwrap(snip.attachments.first)
    XCTAssertEqual(attachment.fileName, "Screenshot.png")
    let stored = try XCTUnwrap(snapshot.attachmentURLs[attachment.id])
    XCTAssertEqual(try Data(contentsOf: stored), bytes)
  }

  func testSymlinkedFileIsRefused() async throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let target = root.appendingPathComponent("target.txt")
    try Data("elsewhere".utf8).write(to: target)
    let link = root.appendingPathComponent("link.txt")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

    await assertCopyFails(link)
  }

  func testSymlinkedParentFolderIsRefused() async throws {
    let realFolder = root.appendingPathComponent("Real")
    try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)
    try Data("elsewhere".utf8).write(to: realFolder.appendingPathComponent("file.txt"))
    let linkedFolder = root.appendingPathComponent("Linked")
    try FileManager.default.createSymbolicLink(at: linkedFolder, withDestinationURL: realFolder)

    await assertCopyFails(linkedFolder.appendingPathComponent("file.txt"))
  }

  func testNamedPipeIsRefusedWithoutBlocking() async throws {
    let folder = root.appendingPathComponent("Dropped")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let pipe = folder.appendingPathComponent("pipe")
    XCTAssertEqual(mkfifo(pipe.path, 0o644), 0)
    try FileManager.default.setAttributes([.posixPermissions: 0o100], ofItemAtPath: folder.path)

    // A blocking open would wait forever for a writer while holding the store lock.
    await assertCopyFails(pipe)
  }

  func testUnreadableFileIsACopyFailureNotAnInvalidStore() async throws {
    let folder = root.appendingPathComponent("Locked")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("private.txt")
    try Data("private".utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

    await assertCopyFails(file)
  }

  private func add(_ fileURL: URL) async throws -> (Snip, SnipLibrarySnapshot) {
    let update = try await library.perform(
      .add(content: "", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
           attachmentURLs: [fileURL], requestID: UUID(), now: Date()),
      sortedBy: .manual
    )
    guard case .add(.added(let id)) = update.outcome else {
      XCTFail("Expected an added snip, got \(update.outcome)")
      throw CancellationError()
    }
    let snip = try XCTUnwrap(update.snapshot.snips.first { $0.id == id })
    return (snip, update.snapshot)
  }

  private func assertCopyFails(
    _ fileURL: URL, file: StaticString = #filePath, line: UInt = #line
  ) async {
    do {
      _ = try await add(fileURL)
      XCTFail("This attachment source must be refused.", file: file, line: line)
    } catch SnipLibraryError.attachmentCopyFailed {
    } catch {
      XCTFail("Expected attachmentCopyFailed, got \(error)", file: file, line: line)
    }
  }
}
