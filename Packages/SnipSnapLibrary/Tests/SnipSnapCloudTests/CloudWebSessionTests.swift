import CloudKit
import Foundation
import XCTest
@testable import SnipSnapCloud

final class CloudWebSessionTests: XCTestCase {
  func testRestoreConfirmsTheSavedAccountBeforeSendingAnyPrivateData() async throws {
    let store = WebStore()
    let network = WebNetwork()
    let login = try webLogin(network, store)
    let id = UUID()
    await network.reply(200, #"{"users":[{"userRecordName":"additional"}]}"#,
      headers: ["X-Apple-CloudKit-Web-Auth-Token": "initial"])
    let credential = try await login.authenticate(token: "callback")
    XCTAssertEqual(store.count, 0)
    try await login.session(id: id, account: "additional").install(credential)
    XCTAssertEqual(store.count, 1)

    let restored = try webLogin(network, store).session(id: id, account: "additional")
    await network.reply(200, #"{"users":[{"userRecordName":"additional"}]}"#, headers: ["X-Apple-CloudKit-Session": "restored"])
    await network.reply(200, #"{"records":[]}"#)
    let body = Data(#"{"operations":[]}"#.utf8)
    let returned = try await restored.request(.modifyRecords, body: body)
    XCTAssertEqual(returned, Data(#"{"records":[]}"#.utf8))
    let calls = await network.calls
    XCTAssertEqual(calls.map(\.token), ["callback", "initial", "restored"])
    XCTAssertEqual(calls.map(\.request.url?.path), [
      "/database/1/iCloud.example/development/public/users/caller",
      "/database/1/iCloud.example/development/public/users/caller",
      "/database/1/iCloud.example/development/private/records/modify",
    ])
    XCTAssertEqual(calls.map(\.request.httpBody), [nil, nil, body])
    XCTAssertEqual(calls.last?.request.httpMethod, "POST")
    XCTAssertEqual(calls.last?.request.value(forHTTPHeaderField: "Content-Type"), "application/json")
  }

  func testConcurrentRequestsRotateBothKindsOfTokensEvenOnRetryableErrors() async throws {
    let store = WebStore()
    let network = WebNetwork()
    let id = UUID()
    let session = try await installedSession(network, store, id: id)
    for step in 1...12 {
      let header = step.isMultiple(of: 2) ? "X-Apple-CloudKit-Session" : "X-Apple-CloudKit-Web-Auth-Token"
      await network.reply(200, "{}", headers: [header: "t\(step)"])
    }
    try await withThrowingTaskGroup(of: Data.self) { group in
      for _ in 1...12 {
        group.addTask { try await session.request(.changes, body: Data()) }
      }
      try await group.waitForAll()
    }
    await network.reply(429, #"{"serverErrorCode":"THROTTLED"}"#, headers: ["X-Apple-CloudKit-Session": "t13"])
    await expectWebError(.requestRateLimited) { _ = try await session.request(.changes, body: Data()) }
    await network.reply(200, #"{"users":[{"userRecordName":"additional"}]}"#)
    try await webLogin(network, store).session(id: id, account: "additional").verify()
    let tokens = await network.calls.map(\.token)
    XCTAssertEqual(tokens, ["t0"] + (0...13).map { "t\($0)" })
  }

  func testMismatchedRestoreCannotReplaceTokenOrSendUntilReauthenticated() async throws {
    let store = WebStore()
    let network = WebNetwork()
    let id = UUID()
    _ = try await installedSession(network, store, id: id)
    let login = try webLogin(network, store)
    let session = login.session(id: id, account: "additional")
    await network.reply(200, #"{"users":[{"userRecordName":"other"}]}"#,
      headers: ["X-Apple-CloudKit-Session": "wrong-account"])
    await expectWebError(.notAuthenticated) { _ = try await session.request(.modifyRecords, body: Data()) }
    await expectWebError(.notAuthenticated) { _ = try await session.request(.modifyRecords, body: Data()) }
    let calls = await network.calls
    XCTAssertEqual(calls.map(\.token), ["t0", "t0"])
    XCTAssertTrue(calls.allSatisfy { $0.request.httpMethod == "GET" })

    await network.reply(200, #"{"users":[{"userRecordName":"additional"}]}"#)
    try await login.session(id: id, account: "additional").verify()
    await network.reply(200, #"{"users":[{"userRecordName":"other"}]}"#)
    let wrong = try await login.authenticate(token: "other-token")
    await expectWebError(.notAuthenticated) { try await session.install(wrong) }
    await network.reply(200, #"{"users":[{"userRecordName":"additional"}]}"#)
    try await session.install(login.authenticate(token: "reauthenticated"))
    await network.reply(200, "{}")
    _ = try await session.request(.changes, body: Data())
    let tokens = await network.calls.suffix(4).map(\.token)
    XCTAssertEqual(tokens, ["t0", "other-token", "reauthenticated", "reauthenticated"])
  }

  func testAuthenticationFailureAndUnsavedTokenBothBlockFurtherRequests() async throws {
    for saveFailure in [false, true] {
      let store = WebStore()
      let network = WebNetwork()
      let session = try await installedSession(network, store)
      store.failWrites.withLock { $0 = saveFailure }
      await network.reply(saveFailure ? 200 : 401, "{}", headers: ["X-Apple-CloudKit-Session": "unsaved"])
      await expectWebError(.notAuthenticated) { _ = try await session.request(.lookupRecords, body: Data()) }
      store.failWrites.withLock { $0 = false }
      await expectWebError(.notAuthenticated) { _ = try await session.request(.modifyRecords, body: Data()) }
      let calls = await network.calls
      XCTAssertEqual(calls.map(\.token), ["t0", "t0"])
    }
  }

  func testLockDuringRotationRequiresFreshIdentityCheckAfterUnlock() async throws {
    let store = WebStore()
    let network = WebNetwork()
    let session = try await installedSession(network, store)
    let stall = CloudKitCallStall()
    defer { stall.release() }
    await network.reply(200, "{}", headers: ["X-Apple-CloudKit-Session": "not-saved"])
    await network.stallNextRequest(stall)
    let change = Task { try await session.request(.changes, body: Data()) }
    let entered = await stall.waitUntilEntered(within: .seconds(5))
    XCTAssertTrue(entered)
    store.locked.withLock { $0 = true }
    stall.release()
    await expectWebError(.accountTemporarilyUnavailable) { _ = try await change.value }
    await expectWebError(.accountTemporarilyUnavailable) { _ = try await session.request(.changes, body: Data()) }

    store.locked.withLock { $0 = false }
    await network.reply(200, #"{"userRecordName":"additional"}"#, headers: ["X-Apple-CloudKit-Session": "renewed"])
    await network.reply(200, "{}")
    _ = try await session.request(.changes, body: Data())
    let calls = await network.calls
    XCTAssertEqual(calls.map(\.token), ["t0", "t0", "t0", "renewed"])
    XCTAssertTrue(calls.dropFirst(2).first?.request.url?.path.hasSuffix("/public/users/caller") == true)
  }

  func testCancelledSignOutStillBlocksAResumingIdentityCheck() async throws {
    let network = WebNetwork()
    let store = WebStore()
    let id = UUID()
    _ = try await installedSession(network, store, id: id)
    let session = try webLogin(network, store).session(id: id, account: "additional")
    let stall = CloudKitCallStall()
    defer { stall.release() }
    await network.stallNextRequest(stall)
    await network.reply(200, #"{"users":[{"userRecordName":"additional"}]}"#, headers: ["X-Apple-CloudKit-Session": "late"])
    let request = Task { try await session.request(.modifyRecords, body: Data()) }
    let entered = await stall.waitUntilEntered(within: .seconds(5))
    XCTAssertTrue(entered)
    let removal = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await session.remove()
    }
    do {
      try await removal.value
      XCTFail("An interrupted sign-out must report that cleanup is pending")
    } catch is CancellationError {}
    stall.release()
    await expectWebError(.notAuthenticated) { _ = try await request.value }
    let calls = await network.calls
    XCTAssertTrue(calls.allSatisfy { $0.request.httpMethod == "GET" })
    try await session.remove()
    XCTAssertEqual(store.count, 0)
  }
}
