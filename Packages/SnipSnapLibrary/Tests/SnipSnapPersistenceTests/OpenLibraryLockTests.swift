#if os(macOS)
import Foundation
import SnipSnapCore
import XCTest

@testable import SnipSnapPersistence

final class OpenLibraryLockTests: XCTestCase {
  private let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("OpenLibraryLockTests-\(UUID().uuidString)", isDirectory: true)

  override func tearDown() {
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    try? FileManager.default.removeItem(at: root)
  }

  func testASecondProcessCannotOpenTheLibraryUntilTheFirstIsKilled() async throws {
    let first = try await otherProcess(.holdUntilKilled)
    defer { kill(first.processIdentifier, SIGKILL) }

    guard case .openElsewhere(let instance) = take(waitingAtMost: .zero) else {
      return XCTFail("The library is open in the other process")
    }
    XCTAssertEqual(instance?.pid, first.processIdentifier)

    kill(first.processIdentifier, SIGKILL)
    first.waitUntilExit()
    guard case .opened = take(waitingAtMost: .zero) else { return XCTFail("A killed app holds nothing") }
  }

  /// An app that is quitting has already withdrawn its instance.
  func testReopeningWaitsForTheFirstToFinishQuitting() async throws {
    let first = try await otherProcess(.quitAfterASecond)
    defer { kill(first.processIdentifier, SIGKILL) }

    guard case .openElsewhere(nil) = take(waitingAtMost: .zero) else {
      return XCTFail("The library is still open while the app quits")
    }
    guard case .opened = take(waitingAtMost: .seconds(20)) else {
      return XCTFail("The library opens once the app has quit")
    }
  }

  func testAnOlderCopyWithoutTheLockIsNoticed() async throws {
    let older = instance(pid: 123)
    try await SnipCLIRequestStore(rootURL: root).beginAppSession(older)

    guard case .openElsewhere(let found) = take(waitingAtMost: .zero, isRunning: { _ in true }) else {
      return XCTFail("The older copy has the library open")
    }
    XCTAssertEqual(found, older)
    guard case .opened = take(waitingAtMost: .zero, isRunning: { _ in false }) else {
      return XCTFail("What a crashed app left behind doesn't count")
    }
  }

  func testLibrariesDoNotBlockEachOther() {
    let slots = ["slot-1", "slot-2"].map {
      OpenLibraryLock.take(
        rootURL: root.appendingPathComponent($0), waitingAtMost: .zero, isRunning: { _ in true })
    }
    for slot in slots {
      guard case .opened = slot else { return XCTFail("Each Dev slot has its own library") }
    }
  }

  func testAFolderThatCannotBeWrittenDoesNotKeepTheLibraryClosed() throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
    guard case .unavailable = take(waitingAtMost: .zero) else { return XCTFail("The lock can't be created") }
  }

  /// A helper that outlives the app must not keep the library closed.
  func testChildProcessesDoNotInheritTheLock() {
    let attempt = take(waitingAtMost: .zero)
    guard case .opened(let lock) = attempt else { return XCTFail("Nothing else has the library open") }
    XCTAssertEqual(fcntl(lock.descriptor, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
  }

  // MARK: What a second copy could do

  func testASecondCopyDoesNotRemoveTheFilesThatAnUndoNeeds() async throws {
    let first = try await Library(root: root)
    let attempt = take(waitingAtMost: .zero)
    let source = root.appendingPathComponent("note.txt")
    try Data("Note".utf8).write(to: source)
    let added = try await first.add("Has a file", attachments: [source])
    let snip = try XCTUnwrap(added.snapshot.snips.first)
    let token = UUID()
    _ = try await first.session.delete(ids: [snip.id], token: token, sortedBy: .manual)

    let second = try await otherProcess(.changeTheLibrary)
    second.waitUntilExit()

    let undone = try await first.session.restoreDeletion(token: token, sortedBy: .manual)
    let restored = try XCTUnwrap(undone?.snapshot)
    let attachment = try XCTUnwrap(restored.snips.first?.attachments.first)
    let file = try XCTUnwrap(restored.attachmentURLs[attachment.id])
    XCTAssertEqual(try? Data(contentsOf: file), Data("Note".utf8))
    withExtendedLifetime(attempt) {}
  }

  /// The first copy's draft uses a file that no saved snip has.
  func testASecondCopyDoesNotRemoveAFileThatADraftUses() async throws {
    let first = try await Library(root: root)
    let attempt = take(waitingAtMost: .zero)
    let draftFile = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: first.storeURL)
      .appendingPathComponent("\(UUID().uuidString)/draft.txt")
    try FileManager.default.createDirectory(
      at: draftFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("Draft".utf8).write(to: draftFile)

    let second = try await otherProcess(.changeTheLibrary)
    second.waitUntilExit()

    XCTAssertEqual(try? Data(contentsOf: draftFile), Data("Draft".utf8))
    withExtendedLifetime(attempt) {}
  }

  func testASecondCopyDoesNotReplaceTheLibraryUnderTheFirst() async throws {
    let first = try await Library(root: root)
    let attempt = take(waitingAtMost: .zero)

    let second = try await otherProcess(.replaceTheLibrary)
    second.waitUntilExit()
    try await first.add("Added afterwards")

    let relaunched = try await Library(root: root).session.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(relaunched.snips.map(\.content), ["Added afterwards"])
    withExtendedLifetime(attempt) {}
  }

  // MARK: Helpers

  private func take(
    waitingAtMost limit: Duration, isRunning: (SnipCLIAppInstance) -> Bool = {
      SnipCLIRequestStore.processIsAlive($0.pid)
    }
  ) -> OpenLibraryLock.Attempt {
    OpenLibraryLock.take(rootURL: root, waitingAtMost: limit, isRunning: isRunning)
  }

  private func instance(pid: Int32) -> SnipCLIAppInstance {
    SnipCLIAppInstance(
      pid: pid, launchDate: Date(timeIntervalSince1970: 10),
      applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
  }

  private struct Library {
    let persistence: SwiftDataSyncModePersistence
    let session: SavedSnipsSession
    let storeURL: URL

    init(root: URL) async throws {
      persistence = try SwiftDataSyncModePersistence(
        rootURL: root.appendingPathComponent("SyncMode", isDirectory: true))
      session = SavedSnipsSession(library: persistence.lazyActiveLibrary())
      storeURL = try await persistence.storeFileURL(persistence.snapshot().activeStore)
    }

    @discardableResult
    func add(_ content: String, attachments: [URL] = []) async throws -> SnipLibraryUpdate {
      try await session.perform(
        .add(
          content: content, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
          attachmentURLs: attachments, requestID: UUID(), now: Date()),
        sortedBy: .manual)
    }
  }

  private enum Role: String {
    case holdUntilKilled, quitAfterASecond, changeTheLibrary, replaceTheLibrary
  }

  private static let roleKey = "SNIP_SNAP_LOCK_TEST_ROLE"
  private static let rootKey = "SNIP_SNAP_LOCK_TEST_ROOT"

  /// Returns once the other process has tried to open the library.
  private func otherProcess(_ role: Role) async throws -> Process {
    let ready = root.appendingPathComponent("ready")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = [
      "-XCTest", "SnipSnapPersistenceTests.OpenLibraryLockTests/testActsAsTheOtherProcess",
      Bundle(for: Self.self).bundlePath,
    ]
    process.environment = ProcessInfo.processInfo.environment.merging([
      Self.roleKey: role.rawValue, Self.rootKey: root.path,
    ]) { _, new in new }
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    let deadline = ContinuousClock.now + .seconds(30)
    while !FileManager.default.fileExists(atPath: ready.path), process.isRunning, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "The other process started")
    return process
  }

  /// Does nothing unless a test above starts it in another process.
  func testActsAsTheOtherProcess() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let role = environment[Self.roleKey].flatMap(Role.init), let path = environment[Self.rootKey]
    else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    let attempt = OpenLibraryLock.take(rootURL: root, waitingAtMost: .zero, isRunning: { _ in true })
    if role == .holdUntilKilled {
      try await SnipCLIRequestStore(rootURL: root).beginAppSession(
        instance(pid: ProcessInfo.processInfo.processIdentifier))
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("ready"))
    switch (role, attempt) {
    case (.holdUntilKilled, _):
      try await Task.sleep(for: .seconds(60))
    case (.quitAfterASecond, _):
      try await Task.sleep(for: .seconds(1))
    case (_, .openElsewhere):
      break
    case (.changeTheLibrary, _):
      _ = try await Library(root: root).session.perform(
        .createList(name: "From the second copy", systemImage: "folder", color: nil), sortedBy: .manual)
    case (.replaceTheLibrary, _):
      try await Library(root: root).persistence.seedEmptyActiveStore(
        namespace: ICloudSyncNamespaceBinding(
          scope: "private", accountLineage: "test", generation: UUID(),
          zones: [ICloudSyncZoneBinding(name: "SnipSnap", ownerName: "test-owner")]))
    }
    withExtendedLifetime(attempt) {}
  }
}
#endif
