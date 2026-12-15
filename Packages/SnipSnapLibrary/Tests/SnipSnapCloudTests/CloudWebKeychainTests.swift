import CloudKit
import Foundation
import XCTest
@testable import SnipSnapCloud

final class CloudWebKeychainTests: XCTestCase {
  func testDamagedValueCannotAuthenticateButItsOwnerCanStillSignOut() async throws {
    let network = WebNetwork()
    let store = WebStore()
    let session = try await installedSession(network, store)
    store.corruptValues()
    await expectWebError(.notAuthenticated) { try await session.verify() }
    try await session.remove()
    XCTAssertEqual(store.count, 0)
  }

  func testVerifiedSignInCanReplaceDamagedDataInTheOwnedSlot() async throws {
    let store = WebStore()
    let network = WebNetwork()
    let session = try await installedSession(network, store)
    store.corruptValues()
    await expectWebError(.notAuthenticated) { try await session.verify() }
    await network.reply(200, #"{"userRecordName":"additional"}"#)
    let credential = try await webLogin(network, store).authenticate(token: "reconnected")
    try await session.install(credential)
    XCTAssertEqual(store.count, 1)
    await network.reply(200, "{}")
    _ = try await session.request(.changes, body: Data())
    let calls = await network.calls
    XCTAssertEqual(calls.map(\.token), ["t0", "reconnected", "reconnected"])
  }

  func testRemovalIsPermanentForOldReferencesEvenWhenLibraryIDIsReused() async throws {
    let store = WebStore()
    let network = WebNetwork()
    let id = UUID()
    let old = try await installedSession(network, store, id: id)
    store.failWrites.withLock { $0 = true }
    await expectWebError(.notAuthenticated) { try await old.remove() }
    XCTAssertEqual(store.count, 1)
    await expectWebError(.notAuthenticated) { try await old.verify() }
    store.failWrites.withLock { $0 = false }
    try await old.remove()
    XCTAssertEqual(store.count, 0)
    let current = try await installedSession(network, store, id: id)
    try await old.remove()
    XCTAssertEqual(store.count, 1)
    await expectWebError(.notAuthenticated) { _ = try await old.request(.changes, body: Data()) }
    await network.reply(200, #"{"users":[{"userRecordName":"additional"}]}"#)
    let credential = try await webLogin(network, store).authenticate(token: "new")
    await expectWebError(.notAuthenticated) { try await old.install(credential) }
    await network.reply(200, "{}")
    _ = try await current.request(.changes, body: Data())
    let calls = await network.calls
    XCTAssertEqual(calls.map(\.token), ["t0", "t0", "new", "t0"])
  }

  func testKeyCollisionAndCrossScopeCredentialCannotOverwriteAnotherAccount() async throws {
    let network = WebNetwork()
    let store = WebStore()
    let login = try webLogin(network, store)
    let id = UUID()
    let original = try await installedSession(network, store, id: id)
    await network.reply(200, #"{"users":[{"userRecordName":"other"}]}"#)
    let otherCredential = try await login.authenticate(token: "other")
    let other = login.session(id: id, account: "other")
    await expectWebError(.notAuthenticated) { try await other.verify() }
    await expectWebError(.notAuthenticated) { try await other.install(otherCredential) }
    await expectWebError(.notAuthenticated) { try await other.remove() }

    let separate = [
      try webLogin(network, store, bundleID: "app.dev"),
      try webLogin(network, store, environment: "Production"),
      try webLogin(network, store, container: "iCloud.other"),
    ]
    for login in separate {
      let session = login.session(id: id, account: "other")
      await expectWebError(.notAuthenticated) { try await session.install(otherCredential) }
      await network.reply(200, #"{"users":[{"userRecordName":"other"}]}"#)
      try await session.install(login.authenticate(token: "separate"))
    }
    let independent = login.session(id: UUID(), account: "other")
    try await independent.install(otherCredential)
    XCTAssertEqual(store.count, 5)
    await network.reply(200, "{}")
    _ = try await original.request(.changes, body: Data())
    let calls = await network.calls
    XCTAssertEqual(calls.map(\.token), ["t0", "other", "separate", "separate", "separate", "t0"])
  }

  func testLockedKeychainPausesEvenAnAlreadyVerifiedSession() async throws {
    let store = WebStore()
    let network = WebNetwork()
    let session = try await installedSession(network, store)
    store.locked.withLock { $0 = true }
    await expectWebError(.accountTemporarilyUnavailable) { _ = try await session.request(.modifyRecords, body: Data()) }
    store.locked.withLock { $0 = false }
    await network.reply(200, "{}")
    _ = try await session.request(.changes, body: Data())
    let calls = await network.calls
    XCTAssertEqual(calls.map(\.token), ["t0", "t0"])
    XCTAssertTrue(calls.last?.request.url?.path.hasSuffix("/changes/zone") == true)
  }

  func testLockDuringReconnectRechecksTheStoredAccountAfterUnlock() async throws {
    let store = WebStore()
    let network = WebNetwork()
    let session = try await installedSession(network, store)
    await network.reply(200, #"{"userRecordName":"additional"}"#)
    let credential = try await webLogin(network, store).authenticate(token: "unsaved")
    store.locked.withLock { $0 = true }
    await expectWebError(.accountTemporarilyUnavailable) { try await session.install(credential) }

    store.locked.withLock { $0 = false }
    await network.reply(200, #"{"userRecordName":"additional"}"#)
    await network.reply(200, "{}")
    _ = try await session.request(.changes, body: Data())
    let calls = await network.calls
    XCTAssertEqual(calls.map(\.token), ["t0", "unsaved", "t0", "t0"])
    XCTAssertTrue(calls.dropFirst(2).first?.request.url?.path.hasSuffix("/public/users/caller") == true)
  }
}
