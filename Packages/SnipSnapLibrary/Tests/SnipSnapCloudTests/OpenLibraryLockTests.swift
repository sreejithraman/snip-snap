#if os(macOS)
import Foundation
import SnipSnapCore
import XCTest

@testable import SnipSnapCloud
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
    try await waitForExit(first)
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

    guard case .openInOlderVersion(let found) = take(waitingAtMost: .zero, isRunning: { _ in true }) else {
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

    try await runToTheEnd(.changeTheLibrary)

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

    try await runToTheEnd(.changeTheLibrary)

    XCTAssertEqual(try? Data(contentsOf: draftFile), Data("Draft".utf8))
    withExtendedLifetime(attempt) {}
  }

  /// Saving the edit would fail, because its snip is gone.
  func testASecondCopyDoesNotDeleteTheSnipThatAnOpenEditChanges() async throws {
    let first = try await Library(root: root)
    let attempt = take(waitingAtMost: .zero)
    let source = root.appendingPathComponent("note.txt")
    try Data("Note".utf8).write(to: source)
    let added = try await first.add("Before", attachments: [source])
    let snip = try XCTUnwrap(added.snapshot.snips.first)

    try await runToTheEnd(.deleteEverySnip)

    let saved = try await first.session.perform(
      .update(id: snip.id, content: "Edited", attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()),
      sortedBy: .manual)
    let edited = try XCTUnwrap(saved.snapshot.snips.first)
    XCTAssertEqual(edited.content, "Edited")
    let file = try XCTUnwrap(edited.attachments.first.flatMap { saved.snapshot.attachmentURLs[$0.id] })
    XCTAssertEqual(try? Data(contentsOf: file), Data("Note".utf8))
    withExtendedLifetime(attempt) {}
  }

  /// Turning sync on moves the library to other files.
  func testASecondCopyDoesNotTurnOnSyncUnderTheFirst() async throws {
    let first = try await Library(root: root)
    let attempt = take(waitingAtMost: .zero)
    try await first.add("Before")

    try await runToTheEnd(.turnOnSync)
    try await first.add("Afterwards")

    let relaunched = try await Library(root: root).session.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(Set(relaunched.snips.map(\.content)), ["Before", "Afterwards"])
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

  /// Opened as the app does.
  private struct Library {
    let assembly: SnipLibraryAssembly
    let session: SavedSnipsSession
    let storeURL: URL
    let syncModeRootURL: URL

    init(root: URL) async throws {
      storeURL = LocalSnipStorePaths(rootDirectory: root).swiftDataStoreURL
      syncModeRootURL = root.appendingPathComponent("SyncMode", isDirectory: true)
      assembly = SnipLibraryAssembly(
        library: MacLocalSnipLibraryBootstrap.open(storeURL: storeURL).library, syncModeRootURL: syncModeRootURL)
      session = SavedSnipsSession(library: assembly.library)
    }

    /// The app's own setup, with a fake server in place of iCloud.
    @MainActor
    func turnOnSync() async throws {
      let services = SnipSnapCloudAppAssembly.simulatedLocalOnlyServices(
        rootURL: syncModeRootURL, sourceLibrary: assembly.library, syncModeStore: assembly.syncModeStore,
        libraryUnavailable: assembly.libraryUnavailable)
      let outcome = try await XCTUnwrap(services.syncSession).enableICloudSync()
      guard case .enabled = outcome else { return XCTFail("Sync is on") }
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

  private struct OtherProcessDidNotExit: Error {}

  private enum Role: String {
    case holdUntilKilled, quitAfterASecond, changeTheLibrary, deleteEverySnip, turnOnSync
  }

  private static let roleKey = "SNIP_SNAP_LOCK_TEST_ROLE"
  private static let rootKey = "SNIP_SNAP_LOCK_TEST_ROOT"

  private func runToTheEnd(_ role: Role) async throws {
    let process = try await otherProcess(role)
    try await waitForExit(process)
    XCTAssertEqual(process.terminationStatus, 0, "The other process did its part")
  }

  /// `waitUntilExit` needs the run loop of the thread that started the process, which an async test can leave.
  private func waitForExit(_ process: Process) async throws {
    let deadline = ContinuousClock.now + .seconds(60)
    while process.isRunning {
      guard ContinuousClock.now < deadline else {
        kill(process.processIdentifier, SIGKILL)
        throw OtherProcessDidNotExit()
      }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  /// Returns once the other process has tried to open the library.
  private func otherProcess(_ role: Role) async throws -> Process {
    let ready = root.appendingPathComponent("ready")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = [
      "-XCTest", "SnipSnapCloudTests.OpenLibraryLockTests/testActsAsTheOtherProcess",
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
    case (_, .openElsewhere), (_, .openInOlderVersion):
      break
    case (.changeTheLibrary, _):
      _ = try await Library(root: root).session.perform(
        .createList(name: "From the second copy", systemImage: "folder", color: nil), sortedBy: .manual)
    case (.deleteEverySnip, _):
      let library = try await Library(root: root)
      let snips = try await library.session.checkedSnapshot(sortedBy: .manual).snips
      _ = try await library.session.perform(.delete(ids: Set(snips.map(\.id))), sortedBy: .manual)
    case (.turnOnSync, _):
      try await Library(root: root).turnOnSync()
    }
    withExtendedLifetime(attempt) {}
  }
}
#endif
