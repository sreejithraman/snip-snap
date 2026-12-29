import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest
@testable import SnipSnapCLI

final class SnipCLIAppReadinessTests: XCTestCase {
  func testUnavailableReadinessHasAnActionableMessageAndStableDiagnostic() {
    let error = SnipCLIAppReadinessError.unavailable
    XCTAssertTrue(error.localizedDescription.contains("Quit and reopen Snip Snap"))
    let event = AppDiagnosticEvent.failure(operation: "cli.readiness", error: error, visibility: .user)
    XCTAssertEqual(event.operation, "cli.readiness")
    XCTAssertEqual(event.errorCode, "cli.unavailable")
  }

  func testSuspensionBetweenReadinessAndEnqueueLeavesNoQueuedMutation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SnipCLIRequestStore(rootURL: root)
    let instance = SnipCLIAppInstance(pid: 123, launchDate: Date(timeIntervalSince1970: 10),
                                     applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
    try await store.beginAppSession(instance)
    try await store.publishActiveScopeToken("local")
    let published = try await store.appReadiness()
    let ready = try XCTUnwrap(published)
    try await store.suspendActiveScope()
    let request = SnipCLIRequest(action: .createList(name: "Must not be queued"))
    do {
      _ = try await SnipCLIService.execute(request, store: store, readiness: ready)
      XCTFail("Suspension during admission must reject the command.")
    } catch SnipCLIRequestError.scopeChanged {}
    try await store.publishActiveScopeToken("local")
    let state = try await store.state(for: request.requestID)
    XCTAssertEqual(state, .missing)
    await store.processPending { request in
      XCTFail("Rejected admission must not execute later.")
      return SnipCLIReceipt(request: request, status: .success)
    }
  }

  func testTerminatedOwnerCannotPublishOrRemoveReplacementReadiness() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = SnipCLIRequestStore(rootURL: root)
    let old = SnipCLIAppInstance(pid: 123, launchDate: Date(timeIntervalSince1970: 10),
                                applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
    try await first.beginAppSession(old)
    try await first.publishActiveScopeToken("local")
    try await first.endAppSession()
    let offlineScope = try await first.activeScopeToken()
    XCTAssertEqual(offlineScope, "local", "Termination preserves receipt lookup in the last library.")
    let second = SnipCLIRequestStore(rootURL: root)
    let current = SnipCLIAppInstance(pid: 456, launchDate: Date(timeIntervalSince1970: 20),
                                    applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
    try await second.beginAppSession(current)
    try await second.publishActiveScopeToken("local")
    do {
      try await first.publishActiveScopeToken("old")
      XCTFail("An old completion must not publish availability.")
    } catch SnipCLIAppReadinessError.unavailable {}
    try await first.suspendActiveScope()
    try await first.endAppSession()
    let ready = try await second.appReadiness()
    XCTAssertEqual(ready?.instance, current)
    XCTAssertEqual(ready?.scopeToken, "local")
  }

  func testBundledCLIRequiresTheExactAppEvenWhenAutomaticLaunchIsDisabled() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = try Self.bundledCLI(in: root)
    let app = root.appendingPathComponent("Expected.app")
    let store = SnipCLIRequestStore(rootURL: root)
    let wrong = SnipCLIAppInstance(pid: 123, launchDate: Date(timeIntervalSince1970: 10),
                                  applicationURL: root.appendingPathComponent("Other.app"))
    try await store.beginAppSession(wrong)
    try await store.publishActiveScopeToken("local")
    let runtime = SnipCLIApplicationRuntime(applications: { _ in [SnipCLIAppProcess(
      pid: wrong.pid, launchDate: wrong.launchDate, applicationURL: URL(fileURLWithPath: wrong.applicationPath)
    )] }, launch: { _, _ in XCTFail("Automatic launch was disabled.") }, wait: {})
    let location = try SnipCLIApplicationLocation(executableURL: executable,
      environment: ["SNIP_SNAP_CLI_NO_LAUNCH": "1"])
    do {
      _ = try await location.launchIfNeeded(store: store, runtime: runtime, timeout: .zero)
      XCTFail("A matching bundle ID at another path must not grant readiness.")
    } catch SnipSnapCLIError.otherCopyOpen(let path) { XCTAssertEqual(path, wrong.applicationPath) }
    let correctApp = SnipCLIRequestStore(rootURL: root)
    let correct = SnipCLIAppInstance(pid: 456, launchDate: wrong.launchDate, applicationURL: app)
    try await correctApp.beginAppSession(correct)
    try await correctApp.publishActiveScopeToken("local")
    let currentRuntime = SnipCLIApplicationRuntime(applications: { _ in [SnipCLIAppProcess(
      pid: correct.pid, launchDate: correct.launchDate, applicationURL: app
    )] }, launch: { _, _ in XCTFail("A ready app needs no launch.") }, wait: {})
    let ready = try await location.launchIfNeeded(store: store, runtime: currentRuntime)
    XCTAssertEqual(ready?.instance, correct)
  }

  /// Opening this command's own app would only switch to the open copy, so the command stops at once.
  func testACommandDoesNotLaunchItsAppWhileAnotherCopyIsOpen() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = try Self.bundledCLI(in: root)
    let store = SnipCLIRequestStore(rootURL: root)
    let other = SnipCLIAppInstance(pid: 123, launchDate: Date(timeIntervalSince1970: 10),
                                   applicationURL: root.appendingPathComponent("Other.app"))
    try await store.beginAppSession(other)
    let runtime = SnipCLIApplicationRuntime(applications: { _ in [SnipCLIAppProcess(
      pid: other.pid, launchDate: other.launchDate, applicationURL: URL(fileURLWithPath: other.applicationPath)
    )] }, launch: { _, _ in XCTFail("The other copy has the library open.") },
      wait: { XCTFail("Waiting can't help.") })
    let location = try SnipCLIApplicationLocation(executableURL: executable, environment: [:])
    do {
      _ = try await location.launchIfNeeded(store: store, runtime: runtime, timeout: .milliseconds(200))
      XCTFail("The command must not reach another copy.")
    } catch SnipSnapCLIError.otherCopyOpen(let path) {
      XCTAssertEqual(path, other.applicationPath)
    }
  }

  func testACopyThatBecomesReadyDuringTheCheckIsNotUsed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = try Self.bundledCLI(in: root)
    let store = SnipCLIRequestStore(rootURL: root)
    let launchDate = Date(timeIntervalSince1970: 10)
    try await SnipCLIRequestStore(rootURL: root).beginAppSession(SnipCLIAppInstance(
      pid: 123, launchDate: launchDate, applicationURL: root.appendingPathComponent("Crashed.app")))
    let other = SnipCLIAppInstance(
      pid: 456, launchDate: launchDate, applicationURL: root.appendingPathComponent("Other.app"))
    let otherApp = SnipCLIRequestStore(rootURL: root)
    let runtime = SnipCLIApplicationRuntime(applications: { _ in
      try? await otherApp.beginAppSession(other)
      try? await otherApp.publishActiveScopeToken("local")
      return [SnipCLIAppProcess(
        pid: other.pid, launchDate: other.launchDate, applicationURL: URL(fileURLWithPath: other.applicationPath))]
    }, launch: { _, _ in XCTFail("Automatic launch was disabled.") }, wait: {})
    let location = try SnipCLIApplicationLocation(executableURL: executable,
      environment: ["SNIP_SNAP_CLI_NO_LAUNCH": "1"])
    do {
      _ = try await location.launchIfNeeded(store: store, runtime: runtime, timeout: .zero)
      XCTFail("The command must not reach another copy.")
    } catch SnipSnapCLIError.otherCopyOpen(let path) { XCTAssertEqual(path, other.applicationPath) }
  }

  func testADamagedRecordOfTheLastAppDoesNotStopALaunch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = try Self.bundledCLI(in: root)
    let app = root.appendingPathComponent("Expected.app")
    let store = SnipCLIRequestStore(rootURL: root)
    let current = SnipCLIAppInstance(pid: 456, launchDate: Date(timeIntervalSince1970: 20), applicationURL: app)
    try await SnipCLIRequestStore(rootURL: root).beginAppSession(current)
    try Data("{".utf8).write(to: root.appendingPathComponent("Agent/Commands/app-instance.json"))
    let system = SlowLaunch()
    let newApp = SnipCLIRequestStore(rootURL: root)
    let runtime = SnipCLIApplicationRuntime(
      applications: { _ in await system.applications },
      launch: { _, _ in
        await system.launch()
        try await newApp.beginAppSession(current)
        try await newApp.publishActiveScopeToken("local")
        await system.register(
          SnipCLIAppProcess(pid: current.pid, launchDate: current.launchDate, applicationURL: app))
      },
      wait: {})
    let location = try SnipCLIApplicationLocation(executableURL: executable, environment: [:])
    let ready = try await location.launchIfNeeded(store: store, runtime: runtime)
    XCTAssertEqual(ready?.instance, current)
  }

  private static func bundledCLI(in root: URL) throws -> URL {
    let app = root.appendingPathComponent("Expected.app")
    let executable = app.appendingPathComponent("Contents/MacOS/snipsnap")
    try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(),
                                          withIntermediateDirectories: true)
    let info: [String: String] = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": "test.app",
      "SnipSnapDevelopmentStorePath": root.appendingPathComponent("items.json").path]
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
      .write(to: app.appendingPathComponent("Contents/Info.plist"))
    return executable
  }

  func testColdLaunchWaitsForTheCurrentInstanceInsteadOfAcceptingTheOldMarker() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SnipCLIRequestStore(rootURL: root)
    let old = SnipCLIAppInstance(pid: 123, launchDate: Date(timeIntervalSince1970: 10),
                                 applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
    try await store.beginAppSession(old)
    try await store.publishActiveScopeToken("local")
    let current = SnipCLIAppInstance(pid: 123, launchDate: Date(timeIntervalSince1970: 20),
                                     applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
    let newApp = SnipCLIRequestStore(rootURL: root)
    let runtime = SnipCLIApplicationRuntime(
      applications: { _ in [SnipCLIAppProcess(pid: current.pid, launchDate: current.launchDate,
                                              applicationURL: URL(fileURLWithPath: current.applicationPath))] },
      launch: { _, _ in },
      wait: {
        try await newApp.beginAppSession(current)
        try await newApp.publishActiveScopeToken("local")
      }
    )
    let location = try SnipCLIApplicationLocation(executableURL: root.appendingPathComponent("tool"),
                                                  environment: [:])
    let ready = try await location.launchIfNeeded(store: store, runtime: runtime)
    XCTAssertEqual(ready?.instance, current)
  }

  func testARunningAppIsOnlyLaunchedOnceItHasQuit() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SnipCLIRequestStore(rootURL: root)
    let app = URL(fileURLWithPath: "/tmp/Example.app")
    let current = SnipCLIAppInstance(pid: 456, launchDate: Date(timeIntervalSince1970: 20), applicationURL: app)
    let system = QuittingApp(
      old: SnipCLIAppProcess(pid: 123, launchDate: Date(timeIntervalSince1970: 10), applicationURL: app),
      new: SnipCLIAppProcess(pid: current.pid, launchDate: current.launchDate, applicationURL: app)
    )
    let newApp = SnipCLIRequestStore(rootURL: root)
    let runtime = SnipCLIApplicationRuntime(
      applications: { _ in await system.applications },
      launch: { _, _ in
        await system.launch()
        try await newApp.beginAppSession(current)
        try await newApp.publishActiveScopeToken("local")
      },
      wait: { await system.wait() }
    )
    let location = try SnipCLIApplicationLocation(executableURL: root.appendingPathComponent("tool"), environment: [:])

    let ready = try await location.launchIfNeeded(store: store, runtime: runtime)

    XCTAssertEqual(ready?.instance, current)
    let launchedAfterWaits = await system.launchedAfterWaits
    XCTAssertEqual(launchedAfterWaits, [2])
  }

  /// Runs until the second wait.
  private actor QuittingApp {
    let old: SnipCLIAppProcess
    let new: SnipCLIAppProcess
    private var waits = 0
    private(set) var launchedAfterWaits: [Int] = []

    init(old: SnipCLIAppProcess, new: SnipCLIAppProcess) {
      self.old = old
      self.new = new
    }

    var applications: [SnipCLIAppProcess] { launchedAfterWaits.isEmpty ? (waits < 2 ? [old] : []) : [new] }
    func launch() { launchedAfterWaits.append(waits) }
    func wait() { waits += 1 }
  }

  func testAFailedLaunchIsTriedAgain() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let app = URL(fileURLWithPath: "/tmp/Example.app")
    let current = SnipCLIAppInstance(pid: 456, launchDate: Date(timeIntervalSince1970: 20), applicationURL: app)
    let system = SlowLaunch()
    let newApp = SnipCLIRequestStore(rootURL: root)
    let runtime = SnipCLIApplicationRuntime(
      applications: { _ in await system.applications },
      launch: { _, _ in
        await system.launch()
        guard await system.launches == 3 else { throw SnipSnapCLIError.appUnavailable }
        try await newApp.beginAppSession(current)
        try await newApp.publishActiveScopeToken("local")
        await system.register(
          SnipCLIAppProcess(pid: current.pid, launchDate: current.launchDate, applicationURL: app))
      },
      wait: {}
    )
    let location = try SnipCLIApplicationLocation(executableURL: root.appendingPathComponent("tool"), environment: [:])

    let ready = try await location.launchIfNeeded(store: SnipCLIRequestStore(rootURL: root), runtime: runtime)

    XCTAssertEqual(ready?.instance, current)
    let launches = await system.launches
    XCTAssertEqual(launches, 3)
  }

  func testAnAppThatNeverOpensIsReportedAtTheDeadline() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let system = SlowLaunch()
    let runtime = SnipCLIApplicationRuntime(
      applications: { _ in [] },
      launch: { _, _ in
        await system.launch()
        throw SnipSnapCLIError.appUnavailable
      },
      wait: { try await Task.sleep(for: .milliseconds(1)) }
    )
    let location = try SnipCLIApplicationLocation(executableURL: root.appendingPathComponent("tool"), environment: [:])
    let store = SnipCLIRequestStore(rootURL: root)
    do {
      _ = try await location.launchIfNeeded(store: store, runtime: runtime, timeout: .milliseconds(500))
      XCTFail("An app that never opens must be reported.")
    } catch SnipSnapCLIError.appUnavailable {}
    let launches = await system.launches
    XCTAssertGreaterThan(launches, 1)
    let claim = try await store.claimLaunch()
    XCTAssertNotNil(claim, "Giving up must let the next command open the app.")
  }

  func testAKilledProcessIsNotAlive() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/cat")
    process.standardInput = Pipe()
    try process.run()
    XCTAssertTrue(SnipCLIRequestStore.processIsAlive(process.processIdentifier))
    kill(process.processIdentifier, SIGKILL)
    process.waitUntilExit()
    XCTAssertFalse(SnipCLIRequestStore.processIsAlive(process.processIdentifier))
  }

  func testCommandsStartedTogetherLaunchTheAppOnce() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let app = URL(fileURLWithPath: "/tmp/Example.app")
    let current = SnipCLIAppInstance(pid: 456, launchDate: Date(timeIntervalSince1970: 20), applicationURL: app)
    let system = SlowLaunch()
    let newApp = SnipCLIRequestStore(rootURL: root)
    let first = SnipCLIApplicationRuntime(
      applications: { _ in await system.applications },
      launch: { _, _ in
        await system.launch()
        // The app isn't visible yet when the second command looks for it.
        await Self.wait(for: "the second command to look") { await system.secondHasTried }
        try await newApp.beginAppSession(current)
        try await newApp.publishActiveScopeToken("local")
        await system.register(
          SnipCLIAppProcess(pid: current.pid, launchDate: current.launchDate, applicationURL: app))
      },
      wait: { try await Task.sleep(for: .milliseconds(1)) }
    )
    let second = SnipCLIApplicationRuntime(
      applications: { _ in
        await Self.wait(for: "the first launch") { await system.launches > 0 }
        return await system.applications
      },
      launch: { _, _ in
        await system.launch()
        await system.secondTried()
      },
      wait: {
        await system.secondTried()
        try await Task.sleep(for: .milliseconds(1))
      }
    )
    let location = try SnipCLIApplicationLocation(executableURL: root.appendingPathComponent("tool"), environment: [:])

    async let firstReady = location.launchIfNeeded(store: SnipCLIRequestStore(rootURL: root), runtime: first)
    async let secondReady = location.launchIfNeeded(store: SnipCLIRequestStore(rootURL: root), runtime: second)
    let ready = try await [firstReady, secondReady]

    XCTAssertEqual(ready.map { $0?.instance }, [current, current])
    let launches = await system.launches
    XCTAssertEqual(launches, 1)
  }

  /// Gives up after five seconds, so a broken launch fails the test instead of hanging it.
  private static func wait(for event: String, until isDone: @Sendable () async -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while await !isDone() {
      guard ContinuousClock.now < deadline, (try? await Task.sleep(for: .milliseconds(1))) != nil else {
        return XCTFail("Stopped waiting for \(event).")
      }
    }
  }

  private actor SlowLaunch {
    private(set) var applications: [SnipCLIAppProcess] = []
    private(set) var launches = 0
    private(set) var secondHasTried = false

    func launch() { launches += 1 }
    func secondTried() { secondHasTried = true }
    func register(_ application: SnipCLIAppProcess) { applications = [application] }
  }

  func testAdmissionRejectsPreviousLaunchEvenWhenScopeAndPIDAreUnchanged() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let firstApp = SnipCLIRequestStore(rootURL: root)
    let first = SnipCLIAppInstance(pid: 123, launchDate: Date(timeIntervalSince1970: 10),
                                   applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
    try await firstApp.beginAppSession(first)
    try await firstApp.publishActiveScopeToken("local")
    let published = try await firstApp.appReadiness()
    let readiness = try XCTUnwrap(published)
    let secondApp = SnipCLIRequestStore(rootURL: root)
    let second = SnipCLIAppInstance(pid: 123, launchDate: Date(timeIntervalSince1970: 20),
                                    applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
    try await secondApp.beginAppSession(second)
    try await secondApp.publishActiveScopeToken("local")
    let request = SnipCLIRequest(action: .listLists, scopeToken: "local")
    do {
      _ = try await firstApp.enqueue(request, readiness: readiness)
      XCTFail("A previous launch must not admit a request into the new app.")
    } catch SnipCLIAppReadinessError.unavailable {}
    let state = try await secondApp.state(for: request.requestID)
    XCTAssertEqual(state, .missing)
    _ = try await secondApp.enqueue(request, readiness: try await secondApp.appReadiness())
    let admitted = try await secondApp.state(for: request.requestID)
    XCTAssertEqual(admitted, .pending)
  }

  func testEndingBeforeAnyAppSessionBlocksSessionsButKeepsPlainScopePublication() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SnipCLIRequestStore(rootURL: root)
    try await store.endAppSession()
    do {
      try await store.beginAppSession(instance(launchedAt: 10))
      XCTFail("An ended store must not begin an app session.")
    } catch SnipCLIAppReadinessError.unavailable {}
    try await store.publishActiveScopeToken("local")
    let scope = try await store.activeScopeToken()
    XCTAssertEqual(scope, "local")
    let ready = try await store.appReadiness()
    XCTAssertNil(ready)
    let revision = try await store.beginReadinessCheck()
    let published = try await store.publishActiveScopeToken("next", ifUnchangedSince: revision)
    XCTAssertFalse(published)
    let suspended = try await store.activeScopeToken()
    XCTAssertNil(suspended)
  }

  func testEndedAppSessionCannotPublishOrSuspendItsLastScope() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SnipCLIRequestStore(rootURL: root)
    let app = instance(launchedAt: 10)
    try await store.beginAppSession(app)
    try await store.publishActiveScopeToken("local")
    try await store.endAppSession()
    do {
      try await store.publishActiveScopeToken("later")
      XCTFail("An ended app session must not publish availability.")
    } catch SnipCLIAppReadinessError.unavailable {}
    try await store.suspendActiveScope()
    let revision = try await store.beginReadinessCheck()
    let published = try await store.publishActiveScopeToken("later", ifUnchangedSince: revision)
    XCTAssertFalse(published)
    let scope = try await store.activeScopeToken()
    XCTAssertEqual(scope, "local", "Termination preserves receipt lookup in the last library.")
    let ready = try await store.appReadiness()
    XCTAssertNil(ready)
    do {
      try await store.beginAppSession(app)
      XCTFail("An ended app session cannot begin again.")
    } catch SnipCLIAppReadinessError.unavailable {}
  }

  func testRepeatedAppSessionStartAdoptsTheLatestInstance() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SnipCLIRequestStore(rootURL: root)
    try await store.beginAppSession(instance(launchedAt: 10))
    let latest = instance(launchedAt: 20)
    try await store.beginAppSession(latest)
    try await store.publishActiveScopeToken("local")
    let ready = try await store.appReadiness()
    XCTAssertEqual(ready, SnipCLIAppReadiness(instance: latest, scopeToken: "local"))
  }

  private func instance(launchedAt seconds: TimeInterval) -> SnipCLIAppInstance {
    SnipCLIAppInstance(pid: 123, launchDate: Date(timeIntervalSince1970: seconds),
                       applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
  }
}
