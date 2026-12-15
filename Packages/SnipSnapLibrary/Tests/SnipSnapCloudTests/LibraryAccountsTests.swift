import CloudKit
import Foundation
import SnipSnapCore
import SnipSnapPersistence
@testable import SnipSnapCloud
import XCTest

@MainActor
final class LibraryAccountsTests: XCTestCase {
  #if DEBUG
  func testSignOutDrainsActiveWorkAndRetiresAccessBeforeReopeningTheStore() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let libraries = LibraryAccounts(testRootURL: root)
    await libraries.add(name: "Studio", signIn: unexpectedLogin)
    let previous = try XCTUnwrap(libraries.selected)
    let stall = CloudKitCallStall()
    defer { stall.release() }
    let gate = previous.operationGate
    let active = Task { try await gate.withLease { await stall.enter() } }
    let entered = await stall.waitUntilEntered(within: .seconds(5))
    XCTAssertTrue(entered)
    let queued = Task { try await gate.withLease { XCTFail("Retired work ran") } }
    let signOut = Task { await libraries.signOut(previous.id) }
    do {
      try await queued.value
      XCTFail("Expected the gate to stop queued work")
    } catch is CancellationError {}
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
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let shared = root.appendingPathComponent("Shared", isDirectory: true)
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    let routing = ShareAccountRouting(sharedRootURL: shared)
    let libraries = LibraryAccounts(testRootURL: root, shareRootURL: shared)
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
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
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
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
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
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let network = WebNetwork()
    let store = WebStore()
    let configuration = CloudWebConfiguration(scope: "test", login: try webLogin(network, store),
      device: FixedICloudAccountStateSource(state: .available(accountLineage: "device")), callbackPath: "/cloud-dev")
    let libraries = LibraryAccounts(root: root, cacheRoot: nil, shareRoot: nil, configuration: configuration)
    let challenge = #"{"serverErrorCode":"AUTHENTICATION_REQUIRED","redirectURL":"https://www.icloud.com/"}"#
    for (account, name) in [("device", "Personal"), ("extra", "Studio"), ("extra", "Another")] {
      await network.reply(401, challenge)
      await network.reply(200, #"{"users":[{"userRecordName":"\#(account)"}]}"#)
      await libraries.add(name: name) { _ in "test-token" }
      if account == "device" {
        XCTAssertEqual(libraries.issue, .deviceAccount)
        XCTAssertEqual(store.count, 0)
      }
    }
    XCTAssertEqual(libraries.issue, .alreadyAdded)
    XCTAssertEqual(libraries.accounts.map(\.name), ["Studio"])
    XCTAssertEqual(store.count, 1)
    let id = try XCTUnwrap(libraries.selectedID)
    await network.reply(401, challenge)
    await network.reply(200, #"{"users":[{"userRecordName":"other"}]}"#)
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
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let network = WebNetwork()
    let store = WebStore()
    let configuration = CloudWebConfiguration(scope: "test", login: try webLogin(network, store),
      device: FixedICloudAccountStateSource(state: .noAccount), callbackPath: "/cloud-dev")
    let libraries = LibraryAccounts(root: root, cacheRoot: nil, shareRoot: nil, configuration: configuration)
    func signIn() async {
      await network.reply(421, #"{"serverErrorCode":"AUTHENTICATION_REQUIRED","redirectURL":"https://www.icloud.com/"}"#)
      await network.reply(200, #"{"userRecordName":"extra"}"#)
      await libraries.add(name: "Studio") { _ in "example" }
    }
    await signIn()
    let original = try XCTUnwrap(libraries.selected)
    try await addSnip("Saved offline", to: original)
    await libraries.signOut(original.id)
    store.locked.withLock { $0 = true }
    await signIn()
    XCTAssertEqual(libraries.issue, .credentialUnavailable)
    XCTAssertNil(libraries.selected)
    XCTAssertTrue(libraries.accounts.isEmpty)
    XCTAssertEqual(store.count, 0)

    store.locked.withLock { $0 = false }
    await signIn()
    XCTAssertNil(libraries.issue)
    XCTAssertEqual(libraries.selectedID, original.id)
    let contents = try await snips(XCTUnwrap(libraries.selected))
    XCTAssertEqual(contents, ["Saved offline"])
    XCTAssertEqual(store.count, 1)
  }

  func testFailedCredentialRemovalStaysHiddenAcrossRestartsAndRetriesOnUnlock() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let network = WebNetwork()
    let store = WebStore()
    let configuration = CloudWebConfiguration(scope: "test", login: try webLogin(network, store),
      device: FixedICloudAccountStateSource(state: .noAccount), callbackPath: "/cloud-dev")
    let libraries = LibraryAccounts(root: root, cacheRoot: nil, shareRoot: nil, configuration: configuration)
    await network.reply(401, #"{"serverErrorCode":"AUTHENTICATION_REQUIRED","redirectURL":"https://www.icloud.com/"}"#)
    await network.reply(200, #"{"users":[{"userRecordName":"extra"}]}"#)
    await libraries.add(name: "Studio") { _ in "test-token" }
    let id = try XCTUnwrap(libraries.selectedID)
    store.failWrites.withLock { $0 = true }
    await libraries.signOut(id)
    XCTAssertEqual(libraries.issue, .signOutFailed)
    XCTAssertEqual(store.count, 1)
    await libraries.add(name: "Again", signIn: unexpectedLogin)
    XCTAssertEqual(libraries.issue, .signOutFailed)
    let calls = await network.calls
    XCTAssertEqual(calls.count, 2, "Do not start another Apple sign-in while removal is still blocked")
    let restored = LibraryAccounts(root: root, cacheRoot: nil, shareRoot: nil, configuration: configuration)
    XCTAssertTrue(restored.accounts.isEmpty)
    XCTAssertNil(restored.selectedID)
    store.failWrites.withLock { $0 = false }
    restored.foreground()
    defer { restored.background() }
    for _ in 0..<100 where store.count != 0 || restored.isBusy {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(store.count, 0)
    let index = try LibraryAccountIndex.load(at: root.appendingPathComponent("test/libraries.json"))
    XCTAssertEqual(index.entries.first?.removingCredential, false)
  }

  func testInterruptedEnrollmentKeepsPreviousLibraryAndCleansTheNewCredentialOnUnlock() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let network = WebNetwork()
    let store = WebStore()
    let configuration = CloudWebConfiguration(scope: "test", login: try webLogin(network, store),
      device: FixedICloudAccountStateSource(state: .noAccount), callbackPath: "/cloud-dev")
    let libraries = LibraryAccounts(root: root, cacheRoot: nil, shareRoot: nil, configuration: configuration)
    let challenge = #"{"serverErrorCode":"AUTHENTICATION_REQUIRED","redirectURL":"https://www.icloud.com/"}"#
    await network.reply(401, challenge)
    await network.reply(200, #"{"users":[{"userRecordName":"first"}]}"#)
    await libraries.add(name: "One") { _ in "first" }
    let selected = try XCTUnwrap(libraries.selectedID)
    let url = root.appendingPathComponent("test/libraries.json")
    // Change the switch guard after sign-in but before publishing the selection.
    // Simulate a locked Keychain at that point, so cleanup requires a restart.
    var pending: LibraryAccountIndex?
    libraries.canSwitch = {
      guard store.count == 2 else { return true }
      pending = try? LibraryAccountIndex.load(at: url)
      store.locked.withLock { $0 = true }
      return false
    }
    await network.reply(401, challenge)
    await network.reply(200, #"{"users":[{"userRecordName":"second"}]}"#)
    await libraries.add(name: "Two") { _ in "second" }
    XCTAssertEqual(libraries.issue, .finishEditing, "Cleanup must not replace the enrollment error")
    XCTAssertEqual(pending?.selectedID, selected)
    XCTAssertNil(pending?.entries.last?.name)
    XCTAssertEqual(pending?.entries.last?.removingCredential, true)
    XCTAssertEqual(store.count, 2)
    let restored = LibraryAccounts(root: root, cacheRoot: nil, shareRoot: nil, configuration: configuration)
    XCTAssertEqual(restored.accounts.map(\.name), ["One"])
    XCTAssertEqual(restored.selectedID, selected)
    store.locked.withLock { $0 = false }
    restored.foreground()
    for _ in 0..<100 where store.count > 1 || restored.isBusy {
      try await Task.sleep(for: .milliseconds(10))
    }
    restored.background()
    XCTAssertEqual(store.count, 1)
    XCTAssertEqual(try LibraryAccountIndex.load(at: url).entries.last?.removingCredential, false)
    XCTAssertEqual(restored.selectedID, selected)
    // Drain the foreground refresh before removing its temporary store.
    await restored.signOut(selected)
    XCTAssertEqual(store.count, 0)
  }

  func testBuildWithoutClientTokenCanSignOutWithoutSendingARequest() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let network = WebNetwork()
    let store = WebStore()
    let device = FixedICloudAccountStateSource(state: .noAccount)
    let configuration = CloudWebConfiguration(scope: "test", login: try webLogin(network, store),
      device: device, callbackPath: "/cloud-dev")
    let libraries = LibraryAccounts(root: root, cacheRoot: nil, shareRoot: nil, configuration: configuration)
    await network.reply(401, #"{"serverErrorCode":"AUTHENTICATION_REQUIRED","redirectURL":"https://www.icloud.com/"}"#)
    await network.reply(200, #"{"users":[{"userRecordName":"extra"}]}"#)
    await libraries.add(name: "Studio") { _ in "test-token" }
    let id = try XCTUnwrap(libraries.selectedID)
    XCTAssertEqual(store.count, 1)
    let missing = try CloudWebLogin(container: "iCloud.example", environment: "Development", apiToken: nil,
      bundleID: "app", network: network, store: store)
    let offline = CloudWebConfiguration(scope: "test", login: missing, device: device, callbackPath: "/cloud-dev")
    let restored = LibraryAccounts(root: root, cacheRoot: nil, shareRoot: nil, configuration: offline)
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
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let shared = root.appendingPathComponent("Shared", isDirectory: true)
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    let routing = ShareAccountRouting(sharedRootURL: shared)
    let libraries = LibraryAccounts(testRootURL: root, shareRootURL: shared)
    await libraries.add(name: "One", signIn: unexpectedLogin)
    let damaged = try XCTUnwrap(libraries.selected)
    await libraries.add(name: "Two", signIn: unexpectedLogin)
    try await addSnip("still available", to: XCTUnwrap(libraries.selected))
    let previous = try routing.selected().id
    let saved = root.appendingPathComponent("held")
    try FileManager.default.moveItem(at: damaged.rootURL, to: saved)
    try Data([0]).write(to: damaged.rootURL)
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
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let shared = root.appendingPathComponent("Shared", isDirectory: true)
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    let routing = ShareAccountRouting(sharedRootURL: shared)
    let libraries = LibraryAccounts(testRootURL: root, shareRootURL: shared)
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

  func testSignOutOfDamagedLibraryFinishesEvenIfShareAndKeychainAreUnavailableAtLaunch() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let network = WebNetwork()
    let store = WebStore()
    let configuration = CloudWebConfiguration(scope: "test", login: try webLogin(network, store),
      device: FixedICloudAccountStateSource(state: .noAccount), callbackPath: "/cloud-dev")
    let libraries = LibraryAccounts(root: root, cacheRoot: nil, shareRoot: nil, configuration: configuration)
    await network.reply(401, #"{"serverErrorCode":"AUTHENTICATION_REQUIRED","redirectURL":"https://www.icloud.com/"}"#)
    await network.reply(200, #"{"users":[{"userRecordName":"additional"}]}"#)
    await libraries.add(name: "Studio") { _ in "example" }
    let damaged = try XCTUnwrap(libraries.selected)
    try FileManager.default.moveItem(at: damaged.rootURL, to: root.appendingPathComponent("held"))
    try Data([0]).write(to: damaged.rootURL)
    let shared = root.appendingPathComponent("Shared")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    try Data([0]).write(to: shared.appendingPathComponent("ShareAccounts"))
    let reopened = LibraryAccounts(root: root, cacheRoot: nil, shareRoot: shared, configuration: configuration)
    XCTAssertTrue(reopened.accounts.isEmpty)
    XCTAssertEqual(reopened.unavailableAccounts.map(\.id), [damaged.id])
    XCTAssertEqual(reopened.unavailableAccounts.map(\.name), ["Studio"])
    store.locked.withLock { $0 = true }
    await reopened.signOut(damaged.id)
    XCTAssertEqual(reopened.issue, .signOutFailed)
    XCTAssertTrue(reopened.unavailableAccounts.isEmpty)
    XCTAssertEqual(store.count, 1)

    store.locked.withLock { $0 = false }
    let restored = LibraryAccounts(root: root, cacheRoot: nil, shareRoot: shared, configuration: configuration)
    restored.foreground()
    defer { restored.background() }
    for _ in 0..<100 where store.count != 0 || restored.isBusy {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(store.count, 0)
    XCTAssertTrue(restored.accounts.isEmpty)
    XCTAssertTrue(restored.unavailableAccounts.isEmpty)
    let entry = try XCTUnwrap(LibraryAccountIndex.load(at: root.appendingPathComponent("test/libraries.json")).entries.first)
    XCTAssertEqual(entry.id, damaged.id)
    XCTAssertFalse(entry.removingCredential)
    XCTAssertNil(entry.name)
  }

  private func unexpectedLogin(_ url: URL) async throws -> String {
    XCTFail("Fixture requested a live Apple sign-in")
    throw CancellationError()
  }

  private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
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
