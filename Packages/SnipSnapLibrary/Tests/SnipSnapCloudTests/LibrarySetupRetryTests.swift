import Foundation
import SnipSnapCore
import SnipSnapTestSupport
@testable import SnipSnapPersistence
@testable import SnipSnapCloud
import XCTest

final class LibrarySetupRetryTests: XCTestCase {
  func testActiveLibraryOpensOnceTheActivationFileCanBeSaved() async throws {
    let failed = try await failedSetup()
    do {
      _ = try await failed.lifecycle.activeLibrary()
      XCTFail("Setup must keep failing while the activation file can't be saved")
    } catch SnipLibraryError.storeUnavailable {}

    try failed.fixture.allowActivationSave()

    let active = try await failed.lifecycle.activeLibrary()
    let shown = try await active.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(shown.snips.map(\.content), [ManagedLibraryFixture.snip])
    XCTAssertNotNil(active.recoveryScope)
  }

  func testUnreadActiveLibraryOpensOnceTheActivationFileCanBeSaved() async throws {
    let failed = try await failedSetup()
    do {
      _ = try await failed.lifecycle.unreadActiveLibrary()
      XCTFail("Setup must keep failing while the activation file can't be saved")
    } catch SnipLibraryError.storeUnavailable {}

    try failed.fixture.allowActivationSave()

    let read = try await failed.lifecycle.unreadActiveLibrary().read(.manual)
    XCTAssertEqual(read.snapshot.snips.map(\.content), [ManagedLibraryFixture.snip])
    XCTAssertNotNil(read.recoveryScope)
  }

  func testARetryNeverReturnsTheOlderCopyWhenTheActivationFileIsMissing() async throws {
    // The file goes missing before the lifecycle exists, so only assembly has seen it.
    let failed = try await failedSetup(hidesActivationFile: true)
    let file = failed.fixture.modeRootURL.appendingPathComponent("activation.json")
    let aside = failed.fixture.modeRootURL.appendingPathComponent("aside.json")

    do {
      _ = try await failed.lifecycle.activeLibrary()
      XCTFail("The older copy must not become the active library")
    } catch SnipLibraryError.storeUnavailable {}
    do {
      _ = try await failed.lifecycle.unreadActiveLibrary()
      XCTFail("The older copy must not become the active library")
    } catch SnipLibraryError.storeUnavailable {}
    do {
      _ = try await failed.lifecycle.enableICloudSync()
      XCTFail("Sync must not start from the older copy")
    } catch SnipLibraryError.storeUnavailable {}
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "A retry must not start an empty library")

    try FileManager.default.moveItem(at: aside, to: file)
    let shown = try await failed.lifecycle.activeLibrary().library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(shown.snips.map(\.content), [ManagedLibraryFixture.snip])
  }

  func testCancellingSetupFailsWhileTheActivationFileIsMissing() async throws {
    let failed = try await failedSetup(hidesActivationFile: true)
    let modeRoot = failed.fixture.modeRootURL
    do {
      _ = try await failed.lifecycle.enableICloudSync()
      XCTFail("Sync must not start from the older copy")
    } catch SnipLibraryError.storeUnavailable {}
    XCTAssertTrue(PendingICloudSyncEnable.needsAttention(at: modeRoot))

    do {
      _ = try await failed.lifecycle.cancelPendingEnable()
      XCTFail("Sync must not look off while the iCloud library is only missing")
    } catch SnipLibraryError.storeUnavailable {}
    XCTAssertTrue(PendingICloudSyncEnable.needsAttention(at: modeRoot))

    try FileManager.default.moveItem(
      at: modeRoot.appendingPathComponent("aside.json"), to: modeRoot.appendingPathComponent("activation.json"))
    let cancelled = try await failed.lifecycle.cancelPendingEnable()
    XCTAssertEqual(cancelled, .switched)
    XCTAssertFalse(PendingICloudSyncEnable.needsAttention(at: modeRoot))
  }

  func testTurningSyncOffFailsWhileSetupKeepsFailing() async throws {
    let failed = try await failedSetup()
    do {
      try await failed.lifecycle.disableICloudSync(.useCurrentCache)
      XCTFail("Sync must not look off while the iCloud library is still active")
    } catch SnipLibraryError.storeUnavailable {}
  }

  func testAnUnchangedActivationFileThatCannotBeSavedStillOpensTheLibrary() async throws {
    let root = temporaryRoot()
    let fixture = try await ManagedLibraryFixture(modeRootURL: root, synced: true)
    // The first open removes the store the fixture replaced, so the next has nothing to change.
    _ = try SwiftDataSyncModePersistence(rootURL: fixture.modeRootURL)

    let persistence = try SwiftDataSyncModePersistence(
      rootURL: fixture.modeRootURL, manifestWriter: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })

    let shown = try await persistence.activeLibrary().checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(shown.snips.map(\.content), [ManagedLibraryFixture.snip])
  }

  private func failedSetup(hidesActivationFile: Bool = false) async throws -> (
    fixture: ManagedLibraryFixture, lifecycle: SnipSnapICloudSyncLifecycle
  ) {
    let root = temporaryRoot()
    let modeRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
    let old = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("Local/snips.store"))
    let fixture = try await ManagedLibraryFixture(modeRootURL: modeRoot, synced: true)
    try await fixture.blockActivationSave()
    addTeardownBlock { try? fixture.allowActivationSave() }
    let assembly = SnipLibraryAssembly(library: old, syncModeRootURL: modeRoot)
    XCTAssertTrue(assembly.libraryUnavailable)
    if hidesActivationFile {
      try fixture.allowActivationSave()
      try FileManager.default.moveItem(
        at: modeRoot.appendingPathComponent("activation.json"), to: modeRoot.appendingPathComponent("aside.json"))
    }
    let server = FakeCloudServer()
    return (fixture, SnipSnapICloudSyncLifecycle(
      rootURL: modeRoot, sourceLibrary: old, syncModeStore: assembly.syncModeStore,
      libraryUnavailable: assembly.libraryUnavailable,
      cloudScope: "private", accountLineage: "account", ownerName: "owner",
      controlTransport: FakeCloudControlTransport(server: server),
      makeRecordTransport: { FakeCloudRecordTransport(server: server, namespace: $0.namespace) },
      makeDescriptor: { CloudCollectionDescriptor.fresh(ownerName: "owner") }
    ))
  }

  private func temporaryRoot() -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    return root
  }
}
