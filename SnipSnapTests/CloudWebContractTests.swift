import AppKit
@_spi(Maintainer) import SnipSnapCloud
@testable import SnipSnap
import WebKit
import XCTest

private typealias ProbeFailure = CloudWebDevelopmentContract.Failure

/// Run the writer and reader in separate signed test hosts, with no shared cookies.
final class CloudWebContractTests: XCTestCase {
  @MainActor
  func testAdditionalAccount() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let action = env["SNIP_SNAP_WEB_PROBE"], ["keychain", "write", "verify", "cleanup"].contains(action),
          Bundle.main.object(forInfoDictionaryKey: "SnipSnapCloudDevTransportContractEnabled") as? String == "YES",
          Bundle.main.object(forInfoDictionaryKey: "SnipSnapCloudKitEnvironment") as? String == "Development",
          let container = Bundle.main.object(forInfoDictionaryKey: "SnipSnapCloudKitContainerIdentifier") as? String,
          let path = env["SNIP_SNAP_STORE_PATH"], path.hasPrefix("/") else {
      throw XCTSkip("Run the signed Cloud Dev web probe.")
    }
    if action == "keychain" {
      try CloudWebDevelopmentContract.checkKeychain()
      return
    }
    do {
      let pipe = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("api-token")
      var info = stat()
      guard lstat(pipe.path, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
            let handle = try? FileHandle(forReadingFrom: pipe) else { throw ProbeFailure("API token pipe") }
      defer { try? handle.close() }
      let apiToken = String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let window = ProbeSignIn()
      try await CloudWebDevelopmentContract.run(action, container: container, apiToken: apiToken,
                                              signIn: window.start)
    } catch let failure as ProbeFailure {
      XCTFail(failure.description)
    } catch {
      XCTFail("Cloud Dev web probe failed outside the transport")
    }
  }
}

@MainActor
private final class ProbeSignIn: NSObject, NSWindowDelegate {
  private let page = AppleSignInPage(callbackPath: "/cloud-dev")

  func start(_ url: URL) async throws -> String {
    let previousPolicy = NSApp.activationPolicy()
    guard NSApp.setActivationPolicy(.accessory) else { throw ProbeFailure("Cannot activate sign-in window") }
    defer { NSApp.setActivationPolicy(previousPolicy) }
    let bounds = NSRect(x: 0, y: 0, width: 640, height: 760)
    let window = NSWindow(contentRect: bounds, styleMask: [.closable, .titled, .resizable],
                          backing: .buffered, defer: false)
    window.title = "Snip Snap Cloud Dev — Sign in to the additional test account"
    window.isReleasedWhenClosed = false
    window.contentView = page.webView
    window.delegate = self
    window.center()
    window.makeFirstResponder(page.webView)
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
    defer { window.close() }
    return try await page.start(url)
  }

  func windowWillClose(_ notification: Notification) {
    page.finish(.failure(CancellationError()))
  }
}
