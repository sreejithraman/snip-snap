import Foundation
import SnipSnapCore
import SnipSnapPersistence
import Synchronization
import XCTest
@testable import SnipSnapCLI

/// The app looks ready, then ends while a command waits for it.
final class SnipCLIAppEndedTests: XCTestCase {
  private static let oldPID: Int32 = 123
  private var root: URL!

  override func setUp() {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  override func tearDown() { try? FileManager.default.removeItem(at: root) }

  func testACommandTheAppNeverStartedRunsOnceInTheReopenedApp() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Once"))
    let system = System()
    try await Self.open(Self.oldPID, showing: "library", store: SnipCLIRequestStore(rootURL: root), in: system)
    let newApp = SnipCLIRequestStore(rootURL: root)
    let runtime = makeRuntime(system, launch: {
      let leftOver = try await newApp.state(for: request.requestID)
      XCTAssertEqual(leftOver, .missing, "The first copy must be gone before the app reopens.")
      try await Self.open(456, showing: "library", store: newApp, in: system)
    })
    let answering = Task {
      while !Task.isCancelled {
        if system.isOpen(456) { await newApp.processPending { system.run($0) } }
        try? await Task.sleep(for: .milliseconds(1))
      }
    }
    defer { answering.cancel() }

    let receipt = try await SnipCLIService.run(
      request, at: location(), store: SnipCLIRequestStore(rootURL: root), runtime: runtime)

    XCTAssertEqual(receipt.requestID, request.requestID)
    XCTAssertEqual(system.launches, 1)
    XCTAssertEqual(system.requestsRun, 1)
  }

  func testACommandIsNotSentToADifferentLibraryAfterReopening() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Once"))
    let system = System()
    try await Self.open(Self.oldPID, showing: "library", store: SnipCLIRequestStore(rootURL: root), in: system)
    let newApp = SnipCLIRequestStore(rootURL: root)
    let runtime = makeRuntime(system, launch: {
      try await Self.open(456, showing: "another library", store: newApp, in: system)
    })

    do {
      _ = try await SnipCLIService.run(
        request, at: location(), store: SnipCLIRequestStore(rootURL: root), runtime: runtime)
      XCTFail("The command was meant for the first library.")
    } catch SnipCLIRequestError.scopeChanged {}

    XCTAssertEqual(system.launches, 1)
    await newApp.processPending { system.run($0) }
    XCTAssertEqual(system.requestsRun, 0)
  }

  func testACommandTheAppHadStartedIsNotSentAgain() async throws {
    // A saved result is hidden while the app checks which library is active.
    for resultIsHidden in [false, true] {
      let folder = root.appendingPathComponent("\(resultIsHidden)")
      let request = SnipCLIRequest(action: .createList(name: "Once"))
      let system = System()
      let app = SnipCLIRequestStore(rootURL: folder)
      try await Self.open(Self.oldPID, showing: "library", store: app, in: system)
      let started = DispatchSemaphore(value: 0)
      let runtime = makeRuntime(system, launch: {}, beforeDeath: {
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        started.signal()
      })
      let answering = Task {
        while !Task.isCancelled, system.requestsRun == 0 {
          await app.processPending { request in
            let receipt = system.run(request)
            guard resultIsHidden else { throw SnipCLIOutcomeUncertain() }
            try await app.suspendActiveScope()
            return receipt
          }
          try? await Task.sleep(for: .milliseconds(1))
        }
        started.signal()
      }
      defer { answering.cancel() }

      do {
        _ = try await SnipCLIService.run(
          request, at: location(), store: SnipCLIRequestStore(rootURL: folder), runtime: runtime)
        XCTFail("The app may have run the command.")
      } catch {
        XCTAssertEqual(error as? SnipSnapCLIError, .outcomeUnknown(request.requestID))
      }

      XCTAssertEqual(system.launches, 0)
      XCTAssertEqual(system.requestsRun, 1)
    }
  }

  func testWorkDoneDuringTheLastWaitIsNotReportedAsNeverQueued() async throws {
    for appDies in [true, false] {
      let folder = root.appendingPathComponent("\(appDies)")
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/cat")
      process.standardInput = Pipe()
      try process.run()
      defer { process.terminate() }
      let system = System()
      let app = SnipCLIRequestStore(rootURL: folder)
      try await Self.open(process.processIdentifier, showing: "library", store: app, in: system)
      let ready = try await app.appReadiness()
      let request = SnipCLIRequest(action: .createList(name: "Once"))
      let clock = ManualWaitClock()
      let execution = Task {
        try await SnipCLIService.execute(
          request, store: SnipCLIRequestStore(rootURL: folder), readiness: ready, clock: clock)
      }
      try await clock.waitUntilSomeoneSleeps()
      await app.processPending { request in
        try await app.suspendActiveScope()
        return system.run(request)
      }
      if appDies {
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
      }
      clock.advance(by: .seconds(5))

      do {
        _ = try await execution.value
        XCTFail("The result is hidden, so the command can't report success.")
      } catch {
        XCTAssertEqual(error as? SnipSnapCLIError, .outcomeUnknown(request.requestID))
      }
      XCTAssertEqual(system.requestsRun, 1)
    }
  }

  func testWithdrawingFailsWhenEarlierWorkCannotBeChecked() async throws {
    let system = System()
    let store = SnipCLIRequestStore(rootURL: root)
    try await Self.open(Self.oldPID, showing: "library", store: store, in: system)
    let request = SnipCLIRequest(action: .createList(name: "Once"), scopeToken: "library")
    _ = try await store.enqueue(request)
    await store.processPending { system.run($0) }

    // The folder can be listed, but nothing in it can be looked up.
    let receipts = root.appendingPathComponent("Agent/Commands/Receipts").path
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: receipts)
    let unchecked = try? await store.withdraw(request.requestID)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: receipts)

    XCTAssertNil(unchecked)
    let withdrawn = try await store.withdraw(request.requestID)
    XCTAssertFalse(withdrawn)
  }

  private func location() throws -> SnipCLIApplicationLocation {
    try SnipCLIApplicationLocation(executableURL: root.appendingPathComponent("tool"), environment: [:])
  }

  /// The first app is gone the first time a waiting command checks on it.
  private func makeRuntime(
    _ system: System, launch: @escaping @Sendable () async throws -> Void,
    beforeDeath: @escaping @Sendable () -> Void = {}
  ) -> SnipCLIApplicationRuntime {
    SnipCLIApplicationRuntime(
      applications: { _ in system.applications },
      launch: { _, _ in
        system.countLaunch()
        try await launch()
      },
      wait: { try await Task.sleep(for: .milliseconds(1)) },
      isAlive: { pid in
        guard pid == Self.oldPID else { return true }
        beforeDeath()
        system.close(pid)
        return false
      }
    )
  }

  private static func open(
    _ pid: Int32, showing library: String, store: SnipCLIRequestStore, in system: System
  ) async throws {
    let process = SnipCLIAppProcess(
      pid: pid, launchDate: Date(timeIntervalSince1970: TimeInterval(pid)),
      applicationURL: URL(fileURLWithPath: "/tmp/Example.app"))
    try await store.beginAppSession(SnipCLIAppInstance(
      pid: pid, launchDate: process.launchDate, applicationURL: process.applicationURL))
    try await store.publishActiveScopeToken(library)
    system.open(process)
  }

  private final class System: Sendable {
    private struct State {
      var applications: [SnipCLIAppProcess] = []
      var launches = 0
      var requestsRun = 0
    }

    private let state = Mutex(State())

    var applications: [SnipCLIAppProcess] { state.withLock { $0.applications } }
    var launches: Int { state.withLock { $0.launches } }
    var requestsRun: Int { state.withLock { $0.requestsRun } }
    func isOpen(_ pid: Int32) -> Bool { applications.contains { $0.pid == pid } }
    func open(_ process: SnipCLIAppProcess) { state.withLock { $0.applications.append(process) } }
    func close(_ pid: Int32) { state.withLock { $0.applications.removeAll { $0.pid == pid } } }
    func countLaunch() { state.withLock { $0.launches += 1 } }

    func run(_ request: SnipCLIRequest) -> SnipCLIReceipt {
      state.withLock { $0.requestsRun += 1 }
      return SnipCLIReceipt(request: request, status: .success)
    }
  }
}
