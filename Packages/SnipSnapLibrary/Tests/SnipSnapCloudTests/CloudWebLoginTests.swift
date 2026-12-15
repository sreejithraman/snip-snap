import CloudKit
import Foundation
import XCTest
@testable import SnipSnapCloud

final class CloudWebLoginTests: XCTestCase {
  func testSignInAsksAppleForAnAuthenticationChallengeWithoutAUserToken() async throws {
    let network = WebNetwork()
    await network.reply(401, #"{"serverErrorCode":"AUTHENTICATION_REQUIRED","redirectURL":"https://www.icloud.com/auth"}"#)
    let login = try CloudWebLogin(container: "iCloud.example", environment: "Development",
      apiToken: "api+/=", bundleID: "example.app", network: network)
    let url = try await login.signInURL()
    XCTAssertEqual(url.absoluteString, "https://www.icloud.com/auth")
    let calls = await network.calls
    XCTAssertEqual(calls.map(\.request.httpMethod), ["GET"])
    XCTAssertEqual(calls.map(\.request.url?.absoluteString), [
      "https://api.apple-cloudkit.com/database/1/iCloud.example/development/public/users/caller?ckAPIToken=api%2B%2F%3D"
    ])
  }

  func testRequiresAValidAppleChallengeAndConfiguration() async throws {
    let network = WebNetwork()
    let login = try CloudWebLogin(container: "iCloud.example", environment: "production",
      apiToken: "api", bundleID: "app", network: network)
    let badURLs = ["http://www.icloud.com", "https://apple.com.evil.org", "https://evil.org@www.icloud.com",
      "https://www.icloud.com:444", "https://assets.icloud-content.com", "https://invalid..apple.com"]
    for address in badURLs {
      await network.reply(401, #"{"serverErrorCode":"AUTHENTICATION_REQUIRED","redirectURL":"\#(address)"}"#)
      await expectWebError(.serverRejectedRequest) { _ = try await login.signInURL() }
    }
    await network.reply(302, #"{"serverErrorCode":"AUTHENTICATION_REQUIRED","redirectURL":"https://www.icloud.com"}"#)
    await expectWebError(.serverRejectedRequest) { _ = try await login.signInURL() }
    await network.reply(403, #"{"serverErrorCode":"ACCESS_DENIED","redirectURL":"https://www.icloud.com"}"#)
    await expectWebError(.permissionFailure) { _ = try await login.signInURL() }
    for (container, environment, token) in [
      ("iCloud.example", "staging", "api"), ("iCloud.bad/path", "production", "api"),
      ("iCloud.example", "development", " "), ("iCloud.example", "production", "")
    ] {
      XCTAssertThrowsError(try CloudWebLogin(container: container, environment: environment, apiToken: token,
        bundleID: "app", network: network))
    }
  }

  func testOnlyAuthenticatedAccountCanBeReturned() async throws {
    let network = WebNetwork()
    let login = try CloudWebLogin(container: "iCloud.example", environment: "Production",
      apiToken: "api", bundleID: "app", network: network)
    await expectWebError(.notAuthenticated) { _ = try await login.authenticate(token: "") }
    await network.reply(200, #"{"userRecordName":"additional"}"#)
    let credential = try await login.authenticate(token: "callback+/=&")
    XCTAssertEqual(credential.account, "additional")
    XCTAssertFalse(String(reflecting: credential).contains("callback"))
    let calls = await network.calls
    XCTAssertEqual(calls.map(\.request.url?.absoluteString), [
      "https://api.apple-cloudkit.com/database/1/iCloud.example/production/public/users/caller?ckAPIToken=api&ckWebAuthToken=callback%2B%2F%3D%26"
    ])
    await network.reply(200, #"{"users":[{"userRecordName":"wrapped"}]}"#)
    let wrapped = try await login.authenticate(token: "callback")
    XCTAssertEqual(wrapped.account, "wrapped")
    await network.reply(200, #"{"userRecordName":"a","users":[{"userRecordName":"b"}]}"#)
    await expectWebError(.notAuthenticated) { _ = try await login.authenticate(token: "callback") }
    await network.reply(200, #"{"users":[{"userRecordName":""}]}"#)
    await expectWebError(.notAuthenticated) { _ = try await login.authenticate(token: "callback") }
    await network.reply(200, #"{"users":[{"userRecordName":"a"},{"userRecordName":"b"}]}"#)
    await expectWebError(.notAuthenticated) { _ = try await login.authenticate(token: "callback") }
    await network.reply(200, #"{"serverErrorCode":"AUTHENTICATION_REQUIRED","users":[{"userRecordName":"additional"}]}"#)
    await expectWebError(.notAuthenticated) { _ = try await login.authenticate(token: "callback") }
    await network.reply(401, "no body")
    await expectWebError(.notAuthenticated) { _ = try await login.authenticate(token: "callback") }
    await network.reply(200, "invalid JSON")
    await expectWebError(.serverRejectedRequest) { _ = try await login.authenticate(token: "callback") }
    await expectWebError(.networkUnavailable) { _ = try await login.authenticate(token: "callback") }
  }
}
