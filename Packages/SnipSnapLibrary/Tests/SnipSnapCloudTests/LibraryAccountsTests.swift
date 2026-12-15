import CloudKit
import Foundation
import SnipSnapCore
import SnipSnapPersistence
@testable import SnipSnapCloud
import XCTest

@MainActor
final class LibraryAccountsTests: XCTestCase {
  #if DEBUG
  private nonisolated let root = FileManager.default.temporaryDirectory
    .appendingPathComponent(UUID().uuidString, isDirectory: true)
  private let network = WebNetwork()
  private let store = WebStore()

  override func tearDownWithError() throws {
    if FileManager.default.fileExists(atPath: root.path) {
      try FileManager.default.removeItem(at: root)
    }
    try super.tearDownWithError()
  }

  func testSignOutDrainsActiveWorkAndRetiresAccessBeforeReopeningTheStore() async throws {
    let libraries = LibraryAccounts(testRootURL: root)
    await libraries.add(name: "Studio", signIn: unexpectedLogin)
    let previous = try XCTUnwrap(libraries.selected)
    let stall = CloudKitCallStall()
    defer { stall.release() }
    let gate = previous.operationGate
    let active = Task { try await gate.withLease { await stall.enter() } }
    let entered = await stall.waitUntilEntered(within: .seconds(5))
    XCTAssertTrue(entered)
    let cancelled = TaskEndMark()
    let queued = Task {
      do { try await gate.withLease { XCTFail("Retired work ran") } }
      catch is CancellationError { cancelled.set() }
    }
    let waiting = await poll(within: .seconds(5)) { @Sendable in await gate.waitingCount == 1 }
    XCTAssertTrue(waiting, "Work must be queued before sign-out")
    let signOut = Task { await libraries.signOut(previous.id) }
    let stopped = await cancelled.wait(within: .seconds(5))
    guard stopped else {
      queued.cancel()
      return XCTFail("The gate did not cancel waiting work before draining")
    }
    try await queued.value
    XCTAssertTrue(libraries.isBusy)
    await libraries.add(name: "Studio", signIn: unexpectedLogin)
    XCTAssertNil(libraries.selected)
    stall.release()
    try await active.value
    await signOut.value
    await libraries.add(name: "Studio", signIn: unexpectedLogin)
    XCTAssertEqual(libraries.selectedID, previous.id)
    XCTAssertFalse(libraries.selected === previous)
    do {
      try await gate.withLease { XCTFail("Retired owner reopened") }
      XCTFail("Expected the old gate to stay closed")
    } catch is CancellationError {}
  }

  func testSeparateStoresSurviveRenameSwitchAndRelaunch() async throws {
    let (libraries, routing) = try sharedLibraries()
    XCTAssertNil(libraries.selectedID)
    XCTAssertTrue(libraries.accounts.isEmpty)

    await libraries.add(name: "Home", signIn: unexpectedLogin)
    let home = try XCTUnwrap(libraries.selected)
    try await addSnip("not work", to: home)
    await libraries.add(name: "Work", signIn: unexpectedLogin)
    let work = try XCTUnwrap(libraries.selected)
    XCTAssertNotEqual(work.rootURL, home.rootURL)
    let initial = try await snips(work)
    XCTAssertEqual(initial, [])
    try await addSnip("not home", to: work)
    libraries.rename(home.id, to: "Personal")
    libraries.select(home.id)
    XCTAssertEqual(libraries.selected?.name, "Personal")
    XCTAssertEqual(try routing.selected().id, home.id)

    let restored = LibraryAccounts(testRootURL: root, shareRootURL: shared)
    let active = try XCTUnwrap(restored.selected)
    XCTAssertEqual(active.id, home.id)
    let homeText = try await snips(active)
    XCTAssertEqual(homeText, ["not work"])
    restored.select(work.id)
    let workText = try await snips(XCTUnwrap(restored.selected))
    XCTAssertEqual(workText, ["not home"])
    restored.select(nil)
    XCTAssertNil(try routing.selected().id)
    XCTAssertNil(LibraryAccounts(testRootURL: root, shareRootURL: shared).selectedID)
  }

  func testBlockedSwitchAndSignOutPreserveCurrentLibraryAndItsEdits() async throws {
    let libraries = LibraryAccounts(testRootURL: root)
    await libraries.add(name: "Studio", signIn: unexpectedLogin)
    let account = try XCTUnwrap(libraries.selected)
    try await addSnip("pending", to: account)
    libraries.canSwitch = { false }
    libraries.select(nil)
    XCTAssertEqual(libraries.selectedID, account.id)
    libraries.canSwitch = { true }
    libraries.canSignOut = { _ in false }
    await libraries.signOut(account.id)
    XCTAssertEqual(libraries.selectedID, account.id)
    libraries.canSignOut = { _ in true }
    await libraries.signOut(account.id)
    XCTAssertNil(libraries.selected)
    XCTAssertTrue(libraries.accounts.isEmpty)
    let restored = LibraryAccounts(testRootURL: root)
    XCTAssertTrue(restored.accounts.isEmpty)
    await restored.add(name: "Studio", signIn: unexpectedLogin)
    let recovered = try XCTUnwrap(restored.selected)
    XCTAssertEqual(recovered.id, account.id)
    let recoveredText = try await snips(recovered)
    XCTAssertEqual(recoveredText, ["pending"])
  }

  func testInvalidNamesAndUnknownSelectionCannotRedirectNewSnips() async throws {
    let libraries = LibraryAccounts(testRootURL: root)
    await libraries.add(name: "  ", signIn: unexpectedLogin)
    XCTAssertTrue(libraries.accounts.isEmpty)
    await libraries.add(name: " Studio ", signIn: unexpectedLogin)
    let id = try XCTUnwrap(libraries.selectedID)
    XCTAssertEqual(libraries.selected?.name, "Studio")
    await libraries.add(name: "STUDIO", signIn: unexpectedLogin)
    libraries.rename(id, to: "x\ny")
    libraries.select(UUID())
    XCTAssertEqual(libraries.selectedID, id)
    XCTAssertEqual(libraries.accounts.map(\.name), ["Studio"])
  }

  func testDeviceAndAlreadyConnectedIdentitiesCannotBecomeNewAccounts() async throws {
    let libraries = try webAccounts(device: .available(accountLineage: "device"))
    for (account, name) in [("device", "Personal"), ("extra", "Studio"), ("extra", "Another")] {
      await signIn(to: libraries, as: account, name: name)
      if account == "device" {
        XCTAssertEqual(libraries.issue, .deviceAccount)
        XCTAssertEqual(store.count, 0)
      }
    }
    XCTAssertEqual(libraries.issue, .alreadyAdded)
    XCTAssertEqual(libraries.accounts.map(\.name), ["Studio"])
    XCTAssertEqual(store.count, 1)
    let id = try XCTUnwrap(libraries.selectedID)
    await replyWithIdentity("other")
    await libraries.reconnect(id) { _ in "other-token" }
    XCTAssertEqual(libraries.issue, .wrongAccount)
    XCTAssertEqual(libraries.selectedID, id)
    XCTAssertEqual(store.count, 1)
    // Neither rejection made a private request nor replaced the one verified login.
    let calls = await network.calls
    XCTAssertTrue(calls.allSatisfy { $0.request.url?.path.hasSuffix("/public/users/caller") == true })
    await libraries.signOut(id)
    XCTAssertEqual(store.count, 0)
    XCTAssertNil(libraries.selectedID)
  }

  func testLockedKeychainDuringSignInCanRecoverWithoutRelaunchingOrLosingLocalChanges() async throws {
    let libraries = try webAccounts()
    await signIn(to: libraries)
    let original = try XCTUnwrap(libraries.selected)
    try await addSnip("Saved offline", to: original)
    await libraries.signOut(original.id)
    store.locked.withLock { $0 = true }
    await signIn(to: libraries)
    XCTAssertEqual(libraries.issue, .credentialUnavailable)
    XCTAssertNil(libraries.selected)
    XCTAssertTrue(libraries.accounts.isEmpty)
    XCTAssertEqual(store.count, 0)

    store.locked.withLock { $0 = false }
    await signIn(to: libraries)
    XCTAssertNil(libraries.issue)
    XCTAssertEqual(libraries.selectedID, original.id)
    let contents = try await snips(XCTUnwrap(libraries.selected))
    XCTAssertEqual(contents, ["Saved offline"])
    XCTAssertEqual(store.count, 1)
  }

  func testFailedCredentialRemovalStaysHiddenAcrossRestartsAndRetriesOnUnlock() async throws {
    let libraries = try webAccounts()
    await signIn(to: libraries)
    let id = try XCTUnwrap(libraries.selectedID)
    store.failWrites.withLock { $0 = true }
    await libraries.signOut(id)
    XCTAssertEqual(libraries.issue, .signOutFailed)
    XCTAssertEqual(store.count, 1)
    await libraries.add(name: "Again", signIn: unexpectedLogin)
    XCTAssertEqual(libraries.issue, .signOutFailed)
    let calls = await network.calls
    XCTAssertEqual(calls.count, 2, "Do not start another Apple sign-in while removal is still blocked")
    let restored = try webAccounts()
    XCTAssertTrue(restored.accounts.isEmpty)
    XCTAssertNil(restored.selectedID)
    store.failWrites.withLock { $0 = false }
    try await retryRemoval(in: restored, remaining: 0)
    XCTAssertEqual(store.count, 0)
    let index = try LibraryAccountIndex.load(at: root.appendingPathComponent("test/libraries.json"))
    XCTAssertEqual(index.entries.first?.removingCredential, false)
  }

  func testInterruptedEnrollmentKeepsPreviousLibraryAndCleansTheNewCredentialOnUnlock() async throws {
    let libraries = try webAccounts()
    await signIn(to: libraries, as: "first", name: "One")
    let selected = try XCTUnwrap(libraries.selectedID)
    let url = root.appendingPathComponent("test/libraries.json")
    // Change the switch guard after sign-in but before publishing the selection.
    // Simulate a locked Keychain at that point, so cleanup requires a restart.
    var pending: LibraryAccountIndex?
    libraries.canSwitch = { [store] in
      guard store.count == 2 else { return true }
      pending = try? LibraryAccountIndex.load(at: url)
      store.locked.withLock { $0 = true }
      return false
    }
    await signIn(to: libraries, as: "second", name: "Two")
    XCTAssertEqual(libraries.issue, .finishEditing, "Cleanup must not replace the enrollment error")
    XCTAssertEqual(pending?.selectedID, selected)
    XCTAssertNil(pending?.entries.last?.name)
    XCTAssertEqual(pending?.entries.last?.removingCredential, true)
    XCTAssertEqual(store.count, 2)
    let restored = try webAccounts()
    XCTAssertEqual(restored.accounts.map(\.name), ["One"])
    XCTAssertEqual(restored.selectedID, selected)
    store.locked.withLock { $0 = false }
    try await retryRemoval(in: restored, remaining: 1)
    XCTAssertEqual(store.count, 1)
    XCTAssertEqual(try LibraryAccountIndex.load(at: url).entries.last?.removingCredential, false)
    XCTAssertEqual(restored.selectedID, selected)
    // Drain the foreground refresh before removing its temporary store.
    await restored.signOut(selected)
    XCTAssertEqual(store.count, 0)
  }

  func testBuildWithoutClientTokenCanSignOutWithoutSendingARequest() async throws {
    let libraries = try webAccounts()
    await signIn(to: libraries)
    let id = try XCTUnwrap(libraries.selectedID)
    XCTAssertEqual(store.count, 1)
    let missing = try CloudWebLogin(container: "iCloud.example", environment: "Development", apiToken: nil,
      bundleID: "app", network: network, store: store)
    let restored = try webAccounts(login: missing)
    XCTAssertFalse(restored.canAdd)
    XCTAssertEqual(restored.selectedID, id)
    restored.foreground()
    defer { restored.background() }
    await restored.reconnect(id, signIn: unexpectedLogin)
    await restored.selected?.retry()
    await restored.signOut(id)
    XCTAssertNil(restored.issue)
    XCTAssertNil(restored.selectedID)
    XCTAssertEqual(store.count, 0)
    let calls = await network.calls
    XCTAssertEqual(calls.count, 2)
  }

  func testOpeningOneUnavailableLibraryDoesNotHideOtherLibrariesOrRedirectAQueuedShare() async throws {
    let (libraries, routing) = try sharedLibraries()
    await libraries.add(name: "One", signIn: unexpectedLogin)
    let damaged = try XCTUnwrap(libraries.selected)
    await libraries.add(name: "Two", signIn: unexpectedLogin)
    try await addSnip("still available", to: XCTUnwrap(libraries.selected))
    let previous = try routing.selected().id
    try damage(damaged)
    let restored = LibraryAccounts(testRootURL: root, shareRootURL: shared)
    XCTAssertEqual(restored.issue, .unavailable)
    XCTAssertEqual(restored.accounts.map(\.name), ["Two"])
    XCTAssertEqual(restored.selectedID, previous)
    XCTAssertEqual(try routing.selected().id, previous)
    let contents = try await snips(XCTUnwrap(restored.selected))
    XCTAssertEqual(contents, ["still available"])
    restored.select(nil)
    XCTAssertNil(try routing.selected().id)
    let savedIndex = try LibraryAccountIndex.load(at: root.appendingPathComponent("UITests/libraries.json"))
    XCTAssertEqual(savedIndex.entries.count, 2)
  }

  func testFailureToCommitASelectionNeverRedirectsAnOpenShare() async throws {
    let (libraries, routing) = try sharedLibraries()
    await libraries.add(name: "First", signIn: unexpectedLogin)
    let first = try XCTUnwrap(libraries.selectedID)
    await libraries.add(name: "Second", signIn: unexpectedLogin)
    let second = try XCTUnwrap(libraries.selectedID)
    let selection = try routing.selected()

    let url = root.appendingPathComponent("UITests/libraries.json")
    let held = root.appendingPathComponent("saved-index")
    try FileManager.default.moveItem(at: url, to: held)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    libraries.select(first)
    XCTAssertEqual(libraries.selectedID, second)
    XCTAssertEqual(libraries.issue, .unavailable)
    XCTAssertThrowsError(try routing.selected())
    do {
      _ = try await selection.imports.save(.init(content: "Old draft", destinationListID: SnipList.inboxID))
      XCTFail("The open extension should require a fresh destination")
    } catch {
      XCTAssertEqual(error as? ShareImportError, .unavailableAccount)
    }
    try FileManager.default.removeItem(at: url)
    try FileManager.default.moveItem(at: held, to: url)
    let restored = LibraryAccounts(testRootURL: root, shareRootURL: shared)
    XCTAssertEqual(restored.selectedID, second)
    XCTAssertEqual(try routing.selected().id, second)
  }

  func testSignOutOfSelectedLibraryWhenSharedRoutingIsBlockedByAFile() async throws {
    let libraries = try webAccounts()
    await signIn(to: libraries)
    let id = try XCTUnwrap(libraries.selectedID)
    try createSharedDirectory()
    let blocker = shared.appendingPathComponent("ShareAccounts")
    try Data([0]).write(to: blocker)

    let restored = try webAccounts(shareRoot: shared)
    XCTAssertEqual(restored.selectedID, id)
    XCTAssertTrue(restored.shareUnavailable)
    await restored.signOut(id)
    XCTAssertNil(restored.issue)
    XCTAssertNil(restored.selectedID)
    XCTAssertTrue(restored.accounts.isEmpty)
    XCTAssertEqual(store.count, 0)
    let routing = ShareAccountRouting(sharedRootURL: shared)
    XCTAssertThrowsError(try routing.selected())
    XCTAssertTrue(try webAccounts(shareRoot: shared).accounts.isEmpty)

    try FileManager.default.removeItem(at: blocker)
    restored.foreground()
    defer { restored.background() }
    XCTAssertFalse(restored.shareUnavailable)
    XCTAssertNil(try routing.selected().id)
  }

  func testSignOutOfDamagedLibraryFinishesEvenIfShareAndKeychainAreUnavailableAtLaunch() async throws {
    let libraries = try webAccounts()
    await signIn(to: libraries)
    let damaged = try XCTUnwrap(libraries.selected)
    try damage(damaged)
    try createSharedDirectory()
    try Data([0]).write(to: shared.appendingPathComponent("ShareAccounts"))
    let reopened = try webAccounts(shareRoot: shared)
    XCTAssertTrue(reopened.accounts.isEmpty)
    XCTAssertEqual(reopened.unavailableAccounts.map(\.id), [damaged.id])
    XCTAssertEqual(reopened.unavailableAccounts.map(\.name), ["Studio"])
    store.locked.withLock { $0 = true }
    await reopened.signOut(damaged.id)
    XCTAssertEqual(reopened.issue, .signOutFailed)
    XCTAssertTrue(reopened.unavailableAccounts.isEmpty)
    XCTAssertEqual(store.count, 1)

    store.locked.withLock { $0 = false }
    let restored = try webAccounts(shareRoot: shared)
    try await retryRemoval(in: restored, remaining: 0)
    XCTAssertEqual(store.count, 0)
    XCTAssertTrue(restored.accounts.isEmpty)
    XCTAssertTrue(restored.unavailableAccounts.isEmpty)
    let entry = try XCTUnwrap(LibraryAccountIndex.load(at: root.appendingPathComponent("test/libraries.json")).entries.first)
    XCTAssertEqual(entry.id, damaged.id)
    XCTAssertFalse(entry.removingCredential)
    XCTAssertNil(entry.name)
  }

  private var shared: URL { root.appendingPathComponent("Shared", isDirectory: true) }

  private func createSharedDirectory() throws {
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
  }

  private func sharedLibraries() throws -> (LibraryAccounts, ShareAccountRouting) {
    try createSharedDirectory()
    return (LibraryAccounts(testRootURL: root, shareRootURL: shared), ShareAccountRouting(sharedRootURL: shared))
  }

  private func damage(_ library: LibraryAccount) throws {
    try FileManager.default.moveItem(at: library.rootURL, to: root.appendingPathComponent("held"))
    try Data([0]).write(to: library.rootURL)
  }

  private func unexpectedLogin(_ url: URL) async throws -> String {
    XCTFail("Fixture requested a live Apple sign-in")
    throw CancellationError()
  }

  private func webAccounts(
    device: ICloudAccountState = .noAccount, shareRoot: URL? = nil, login: CloudWebLogin? = nil
  ) throws -> LibraryAccounts {
    let configuration = CloudWebConfiguration(scope: "test", login: try login ?? webLogin(network, store),
      device: FixedICloudAccountStateSource(state: device), callbackPath: "/cloud-dev")
    return LibraryAccounts(root: root, cacheRoot: nil, shareRoot: shareRoot, configuration: configuration)
  }

  private func replyWithIdentity(_ account: String) async {
    await network.reply(421, #"{"serverErrorCode":"AUTHENTICATION_REQUIRED","redirectURL":"https://www.icloud.com/"}"#)
    await network.reply(200, #"{"userRecordName":"\#(account)"}"#)
  }

  private func signIn(to libraries: LibraryAccounts, as account: String = "extra", name: String = "Studio") async {
    await replyWithIdentity(account)
    await libraries.add(name: name) { _ in "test-token" }
  }

  private func retryRemoval(in libraries: LibraryAccounts, remaining: Int) async throws {
    libraries.foreground()
    defer { libraries.background() }
    let deadline = ContinuousClock.now + .seconds(5)
    while store.count != remaining || libraries.isBusy {
      guard ContinuousClock.now < deadline else { return XCTFail("Pending credential removal did not finish") }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  private func addSnip(_ text: String, to account: LibraryAccount) async throws {
    _ = try await account.assembly.library.perform(.add(
      content: text, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
      attachmentURLs: [], requestID: UUID(), now: Date()
    ), sortedBy: .manual)
  }

  private func snips(_ account: LibraryAccount) async throws -> [String] {
    try await account.assembly.library.checkedSnapshot(sortedBy: .manual).snips.map(\.content)
  }
  #endif
}
