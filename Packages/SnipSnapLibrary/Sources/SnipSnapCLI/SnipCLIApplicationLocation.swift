import AppKit
import Foundation
import SnipSnapPersistence

struct SnipCLIAppProcess: Sendable {
  let pid: Int32
  let launchDate: Date
  let applicationURL: URL
}

struct SnipCLIApplicationRuntime: Sendable {
  var applications: @Sendable (String) async -> [SnipCLIAppProcess]
  var launch: @Sendable (URL?, String) async throws -> Void
  var wait: @Sendable () async throws -> Void
  var isAlive: @Sendable (Int32) -> Bool = SnipCLIRequestStore.processIsAlive

  static let live = Self(
    applications: { bundleID in
      NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).compactMap {
        // macOS can keep listing a killed app for seconds after it's gone.
        guard !$0.isTerminated, SnipCLIRequestStore.processIsAlive($0.processIdentifier),
          let date = $0.launchDate, let url = $0.bundleURL else { return nil }
        return SnipCLIAppProcess(pid: $0.processIdentifier, launchDate: date, applicationURL: url)
      }
    },
    launch: { applicationURL, bundleID in
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
      process.arguments = applicationURL.map { ["-g", $0.path] } ?? ["-g", "-b", bundleID]
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else { throw SnipSnapCLIError.appUnavailable }
    },
    wait: { try await Task.sleep(for: .milliseconds(50)) }
  )
}

/// Resolve the app and its store together, including a symlinked Homebrew CLI.
struct SnipCLIApplicationLocation {
  let applicationURL: URL?
  let rootURL: URL
  let canLaunch: Bool
  private let allowsUnhostedStore: Bool
  private let diagnosticTarget: (bundleIdentifier: String, appVersion: String, appBuild: String)?
  private let canReadDiagnostics: Bool

  init(
    executableURL: URL,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    fileManager: FileManager = .default
  ) throws {
    if let explicit = environment["SNIP_SNAP_APP_PATH"], !explicit.isEmpty {
      let url = URL(fileURLWithPath: explicit).standardizedFileURL
      guard explicit.hasPrefix("/"), Self.info(at: url) != nil else {
        throw SnipSnapCLIError.usage("SNIP_SNAP_APP_PATH must name an existing app bundle using an absolute path.")
      }
      applicationURL = url
    } else {
      var candidate = executableURL.resolvingSymlinksInPath().deletingLastPathComponent()
      var found: URL?
      while candidate.path != "/" {
        if candidate.pathExtension == "app", Self.info(at: candidate) != nil {
          found = candidate
          break
        }
        candidate.deleteLastPathComponent()
      }
      applicationURL = found
    }
    let info = applicationURL.flatMap(Self.info)
    if let path = LocalSnipStorePaths.storePathOverride(environment: environment, infoDictionary: info) {
      rootURL = URL(fileURLWithPath: path).deletingLastPathComponent()
    } else {
      rootURL = LocalSnipStorePaths(storeURL: SwiftDataSnipLibrary.defaultStoreURL()).rootDirectory
    }
    // An arbitrary store override must never cause the production app to launch.
    let embeddedPath = info?["SnipSnapDevelopmentStorePath"] as? String
    let overridden = environment["SNIP_SNAP_STORE_PATH"].flatMap { $0.isEmpty ? nil : $0 }
    let isolatedDiagnostics = environment["SNIP_SNAP_DIAGNOSTICS_DIRECTORY"]?.hasPrefix("/") == true
    let explicitApp = environment["SNIP_SNAP_APP_PATH"].map { !$0.isEmpty } ?? false
    canReadDiagnostics = explicitApp || overridden == nil || embeddedPath == overridden || isolatedDiagnostics
    if let info {
      if let identifier = info["CFBundleIdentifier"] as? String,
         !identifier.isEmpty, !identifier.contains("/"), identifier != ".", identifier != ".." {
        diagnosticTarget = (identifier,
          info["CFBundleShortVersionString"] as? String ?? "unknown",
          info["CFBundleVersion"] as? String ?? "unknown")
      } else { diagnosticTarget = nil }
    } else { diagnosticTarget = ("world.sree.snipsnap", "unknown", "unknown") }
    canLaunch = environment["SNIP_SNAP_CLI_NO_LAUNCH"] != "1"
      && (overridden == nil || embeddedPath == overridden)
    allowsUnhostedStore = applicationURL == nil && overridden != nil
      && environment["SNIP_SNAP_CLI_NO_LAUNCH"] == "1"
  }

  /// Diagnostics belong to the selected app, independent of library readiness or sync scope.
  func diagnosticIdentity() throws -> (bundleIdentifier: String, appVersion: String, appBuild: String) {
    guard canReadDiagnostics else {
      throw SnipSnapCLIError.usage("Choose SNIP_SNAP_APP_PATH or an isolated SNIP_SNAP_DIAGNOSTICS_DIRECTORY when overriding the store.")
    }
    guard let diagnosticTarget else {
      throw SnipSnapCLIError.usage("The selected app bundle has no valid diagnostic identity.")
    }
    return diagnosticTarget
  }

  private static func info(at applicationURL: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: applicationURL.appendingPathComponent("Contents/Info.plist")),
          let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          info["CFBundlePackageType"] as? String == "APPL" else { return nil }
    return info
  }

  func launchIfNeeded(
    store: SnipCLIRequestStore, runtime: SnipCLIApplicationRuntime = .live,
    timeout: Duration = .seconds(10)
  ) async throws -> SnipCLIAppReadiness? {
    let bundleID = applicationURL.flatMap(Self.info)?["CFBundleIdentifier"] as? String
      ?? "world.sree.snipsnap"
    func isRunning(_ instance: SnipCLIAppInstance) async -> Bool {
      await runtime.applications(bundleID).contains {
        $0.pid == instance.pid && $0.launchDate == instance.launchDate
          && $0.applicationURL.resolvingSymlinksInPath().standardizedFileURL.path == instance.applicationPath
      }
    }
    func currentReadiness() async throws -> SnipCLIAppReadiness? {
      let expectedPath = applicationURL?.resolvingSymlinksInPath().standardizedFileURL.path
      // Only one copy opens a library, so launching this one would just switch to the open one.
      func isThisApp(_ instance: SnipCLIAppInstance) async throws -> Bool {
        guard let expectedPath, instance.applicationPath != expectedPath else { return true }
        if await isRunning(instance) { throw SnipSnapCLIError.otherCopyOpen(instance.applicationPath) }
        return false
      }
      if let last = SnipCLIRequestStore.lastAppInstance(rootURL: rootURL) { _ = try await isThisApp(last) }
      guard let ready = try await store.appReadiness(), try await isThisApp(ready.instance),
        await isRunning(ready.instance) else { return nil }
      return ready
    }
    if let ready = try await currentReadiness() { return ready }
    // Standalone, explicitly isolated test hosts retain their existing scope-only seam.
    // A bundled CLI always requires its current app, even with automatic launch disabled.
    if allowsUnhostedStore, try await store.appReadiness() == nil,
      try await store.activeScopeToken() != nil { return nil }
    guard canLaunch else { throw SnipSnapCLIError.appUnavailable }
    // Opening an app that's already running counts as a Dock click, which shows its panel.
    func isAppRunning() async -> Bool {
      let applications = await runtime.applications(bundleID)
      guard let path = applicationURL?.resolvingSymlinksInPath().standardizedFileURL.path else { return !applications.isEmpty }
      return applications.contains { $0.applicationURL.resolvingSymlinksInPath().standardizedFileURL.path == path }
    }
    // Held until the app is ready, so commands started together open it only once.
    var claim: SnipCLILaunchClaim?
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
      // The app may be quitting, so check again until it's gone.
      if claim == nil, await !isAppRunning(), let acquired = try await store.claimLaunch(), await !isAppRunning() {
        claim = acquired
        do { try await runtime.launch(applicationURL, bundleID) } catch SnipSnapCLIError.appUnavailable {
          // Opening the app fails while macOS still lists a killed copy, so try again until the deadline.
          // Pausing before giving up the claim spaces out attempts by every waiting command.
          try await runtime.wait()
          claim = nil
        }
      }
      if let ready = try await currentReadiness() { return ready }
      try await runtime.wait()
    }
    throw SnipSnapCLIError.appUnavailable
  }
}
