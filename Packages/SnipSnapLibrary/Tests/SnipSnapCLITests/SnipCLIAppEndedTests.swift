import Foundation
import SnipSnapCore
import SnipSnapPersistence
import Synchronization
import XCTest
@testable import SnipSnapCLI

/// The app looks ready, then ends while a command waits for it.
final class SnipCLIAppEndedTests: XCTestCase {
  private static let app = URL(fileURLWithPath: "/tmp/Example.app")
  private var root: URL!

  override func setUp() {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  override func tearDown() { try? FileManager.default.removeItem(at: root) }

  func testACommandTheAppNeverStartedRunsOnceInTheReopenedApp() async throws {
    let system = EndingApp()
    let oldApp = SnipCLIRequestStore(rootURL: root)
    try await Self.start(Self.process(pid: 123), store: oldApp, in: system)
    let newApp = SnipCLIRequestStore(rootURL: root)
    let runtime = SnipCLIApplicationRuntime(
      applications: { _ in system.applications },
      launch: { _, _ in
        system.launched()
        try await Self.start(Self.process(pid: 456), store: newApp, in: system)
      },
      wait: { try await Task.sleep(for: .milliseconds(1)) },
      isAlive: { pid in
        if pid == 123 { system.end(pid) }
        return pid != 123
      }
    )
    let answering = Task {
      while !Task.isCancelled {
        if system.launches > 0 {
          await newApp.processPending { request in
            system.handled()
            return SnipCLIReceipt(request: request, status: .success)
          }
        }
        try? await Task.sleep(for: .milliseconds(1))
      }
    }
    defer { answering.cancel() }
    let request = SnipCLIRequest(action: .createList(name: "Once"))

    let receipt = try await SnipCLIService.run(
      request, at: location(), store: SnipCLIRequestStore(rootURL: root), runtime: runtime)

    XCTAssertEqual(receipt.requestID, request.requestID)
    XCTAssertEqual(system.launches, 1)
    XCTAssertEqual(system.handledRequests, 1)
  }

  func testACommandTheAppHadStartedIsNotSentAgain() async throws {
    let system = EndingApp()
    let oldApp = SnipCLIRequestStore(rootURL: root)
    try await Self.start(Self.process(pid: 123), store: oldApp, in: system)
    let runtime = SnipCLIApplicationRuntime(
      applications: { _ in system.applications },
      launch: { _, _ in system.launched() },
      wait: { try await Task.sleep(for: .milliseconds(1)) },
      isAlive: { _ in system.handledRequests == 0 }
    )
    let answering = Task {
      while !Task.isCancelled, system.handledRequests == 0 {
        await oldApp.processPending { _ in
          system.handled()
          throw SnipCLIOutcomeUncertain()
        }
        try? await Task.sleep(for: .milliseconds(1))
      }
    }
    defer { answering.cancel() }
    let request = SnipCLIRequest(action: .createList(name: "Once"))

    do {
      _ = try await SnipCLIService.run(
        request, at: location(), store: SnipCLIRequestStore(rootURL: root), runtime: runtime)
      XCTFail("The app may have run the command, so its outcome is unknown.")
    } catch let error as SnipSnapCLIError {
      XCTAssertTrue(
        [.outcomeUnknown(request.requestID), .commandInProgress(request.requestID)].contains(error), "\(error)")
    }

    XCTAssertEqual(system.launches, 0)
    XCTAssertEqual(system.handledRequests, 1)
  }

  private func location() throws -> SnipCLIApplicationLocation {
    try SnipCLIApplicationLocation(executableURL: root.appendingPathComponent("tool"), environment: [:])
  }

  private static func process(pid: Int32) -> SnipCLIAppProcess {
    SnipCLIAppProcess(pid: pid, launchDate: Date(timeIntervalSince1970: TimeInterval(pid)), applicationURL: app)
  }

  private static func start(
    _ process: SnipCLIAppProcess, store: SnipCLIRequestStore, in system: EndingApp
  ) async throws {
    try await store.beginAppSession(SnipCLIAppInstance(
      pid: process.pid, launchDate: process.launchDate, applicationURL: process.applicationURL))
    try await store.publishActiveScopeToken("local")
    system.register(process)
  }

  private final class EndingApp: Sendable {
    private let state = Mutex(State())

    private struct State {
      var applications: [SnipCLIAppProcess] = []
      var launches = 0
      var handledRequests = 0
    }

    var applications: [SnipCLIAppProcess] { state.withLock { $0.applications } }
    var launches: Int { state.withLock { $0.launches } }
    var handledRequests: Int { state.withLock { $0.handledRequests } }
    func register(_ process: SnipCLIAppProcess) { state.withLock { $0.applications = [process] } }
    func end(_ pid: Int32) { state.withLock { $0.applications.removeAll { $0.pid == pid } } }
    func launched() { state.withLock { $0.launches += 1 } }
    func handled() { state.withLock { $0.handledRequests += 1 } }
  }
}
