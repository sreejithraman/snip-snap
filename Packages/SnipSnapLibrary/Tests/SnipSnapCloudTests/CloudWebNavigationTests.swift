import Foundation
import XCTest
@testable import SnipSnapCloud

final class CloudWebNavigationTests: XCTestCase {
  private let source = URL(string: "https://idmsa.apple.com/auth")
  private let callback = "https://snip-snap.invalid/cloud-dev?ckWebAuthToken=a%2Bb%2Fc%3D"

  func testOnlyAnExactTopLevelAppleCallbackCanFinishSignIn() throws {
    let redirect = try XCTUnwrap(URL(string: callback))
    XCTAssertEqual(CloudWebNavigation.policy(for: redirect, source: source, mainFrame: true,
      callbackPath: "/cloud-dev"), .complete("a+b/c="))
    for address in [
      callback.replacingOccurrences(of: "https:", with: "http:"),
      callback.replacingOccurrences(of: ".invalid/", with: ".invalid.evil.example/"),
      callback.replacingOccurrences(of: ".invalid/", with: ".invalid:443/"),
      callback.replacingOccurrences(of: "//", with: "//user@"),
      callback.replacingOccurrences(of: "-dev?", with: "?"),
      callback.replacingOccurrences(of: "/cloud", with: "/%63loud"),
      callback + "#fragment",
    ] {
      XCTAssertEqual(CloudWebNavigation.policy(for: try XCTUnwrap(URL(string: address)),
        source: source, mainFrame: true, callbackPath: "/cloud-dev"), .cancel)
    }
    for origin in [nil, URL(string: "https://apple.com.example"), URL(string: "https://account.example")] {
      XCTAssertEqual(CloudWebNavigation.policy(for: redirect, source: origin, mainFrame: true,
        callbackPath: "/cloud-dev"), .cancel)
    }
    XCTAssertEqual(CloudWebNavigation.policy(for: redirect, source: source, mainFrame: false,
      callbackPath: "/cloud-dev"), .cancel)
  }

  func testNoTokenOrMultipleTokensFailWithoutStartingNavigation() throws {
    for address in ["https://snip-snap.invalid/cloud-dev", "https://snip-snap.invalid/cloud-dev?ckWebAuthToken=",
                    callback + "&ckWebAuthToken=b"] {
      XCTAssertEqual(CloudWebNavigation.policy(for: try XCTUnwrap(URL(string: address)),
        source: source, mainFrame: true, callbackPath: "/cloud-dev"), .failed)
    }
  }
}
