import CloudKit
import CryptoKit
import Foundation

/// Production uses a public CloudKit client identifier in the signed app.
/// Debug receives the separate Development identifier only at launch.
struct CloudWebConfiguration {
  let scope: String
  let login: CloudWebLogin?
  let device: (any ICloudAccountStateSource)?
  let callbackPath: String

  static func live(bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) -> Self? {
    #if DEBUG
    if environment["SNIP_SNAP_UI_TEST_ACCOUNTS"] == "1",
       environment["SNIP_SNAP_UI_TESTING"] == "1" || bundle.bundleIdentifier?.contains(".dev") == true {
      return .fixture
    }
    #endif
    guard let container = bundle.object(forInfoDictionaryKey: "SnipSnapCloudKitContainerIdentifier") as? String,
          container.hasPrefix("iCloud."), !container.contains("$("),
          let deployment = (bundle.object(forInfoDictionaryKey: "SnipSnapCloudKitEnvironment") as? String)?.lowercased()
    else { return nil }
    #if DEBUG
    guard deployment == "development" else { return nil }
    let token = environment["SNIP_SNAP_CLOUDKIT_WEB_API_TOKEN"]
    #else
    guard deployment == "production" else { return nil }
    let token = bundle.object(forInfoDictionaryKey: "SnipSnapCloudKitWebAPIToken") as? String
    #endif
    let client = token.flatMap { $0.isEmpty || $0.contains("$(") ? nil : $0 }
    guard let login = try? CloudWebLogin(container: container, environment: deployment, apiToken: client)
    else { return nil }
    let scope = SHA256.hash(data: Data("\(container)/\(deployment)".utf8))
      .map { String(format: "%02x", $0) }.joined()
    return Self(
      scope: scope,
      login: login,
      device: CloudKitICloudAccountStateSource(container: CKContainer(identifier: container)),
      callbackPath: deployment == "development" ? "/cloud-dev" : "/cloud"
    )
  }

  #if DEBUG
  static let fixture = Self(scope: "UITests", login: nil, device: nil, callbackPath: "/cloud-dev")
  #endif
}

/// The login web view never follows an app callback. Only an Apple-initiated,
/// top-level navigation to the configured HTTPS URL can complete sign-in.
public enum CloudWebNavigation: Equatable {
  case allow
  case cancel
  case complete(String)
  case failed

  public static func policy(for url: URL, source: URL?, mainFrame: Bool, callbackPath: String) -> Self {
    if url.absoluteString == "about:blank" || CloudWebLogin.appleURL(url) { return .allow }
    guard mainFrame, let source, CloudWebLogin.appleURL(source),
          let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
          parts.scheme == "https", parts.host == "snip-snap.invalid",
          parts.port == nil, parts.user == nil, parts.password == nil,
          parts.percentEncodedPath == callbackPath, parts.fragment == nil else { return .cancel }
    let tokens = parts.queryItems?.filter { $0.name == "ckWebAuthToken" } ?? []
    guard tokens.count == 1, let token = tokens.first?.value, !token.isEmpty else { return .failed }
    return .complete(token)
  }
}
