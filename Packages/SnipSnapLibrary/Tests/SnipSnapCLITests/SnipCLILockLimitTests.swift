import Foundation
import SnipSnapCore
import SnipSnapPersistence
import Synchronization
import XCTest
@testable import SnipSnapCLI

final class SnipCLILockLimitTests: XCTestCase {
  private let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("snipsnap-cli-lock-tests-\(UUID().uuidString)")

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  func testCommandsWaitTenSecondsForTheLock() {
    XCTAssertEqual(SnipCLIService.store(rootURL: root).lockWait?.limit, .seconds(10))
  }

  func testHeldLockBeforeSendingStopsTheCommandWithoutQueueingIt() async throws {
    let app = SnipCLIRequestStore(rootURL: root)
    try await app.publishActiveScopeToken("test")
    let location = try SnipCLIApplicationLocation(
      executableURL: root.appendingPathComponent("tool"),
      environment: ["SNIP_SNAP_STORE_PATH": root.appendingPathComponent("items.json").path,
                    "SNIP_SNAP_CLI_NO_LAUNCH": "1"])
    let ready = SnipCLIAppReadiness(
      instance: SnipCLIAppInstance(pid: getpid(), launchDate: Date(), applicationURL: root),
      scopeToken: "test")

    // The lock is first needed to find the app, or to queue the request once the app is known.
    for findsApp in [true, false] {
      let expiry = ImmediateExpiry()
      let store = SnipCLIRequestStore(rootURL: root, lockWait: expiry.wait)
      let request = addRequest()
      let lock = try HeldRequestLock(root: root)
      do {
        if findsApp {
          _ = try await SnipCLIService.run(request, at: location, store: store)
        } else {
          _ = try await SnipCLIService.execute(request, store: store, readiness: ready)
        }
        XCTFail("A held lock must stop the command")
      } catch {
        XCTAssertEqual(error as? SnipSnapCLIError, .busyBeforeSending)
        let report = SnipCLIErrorReport(
          error: SnipCLIRequestFailure(requestID: request.requestID, cause: error))
        XCTAssertEqual(report.code, "app_unavailable")
        XCTAssertEqual(report.requestID, request.requestID)
        XCTAssertTrue(report.message.contains("did not run"))
        XCTAssertTrue(report.message.contains("safe to run the same command again"))
      }
      XCTAssertEqual(expiry.limits, [.seconds(10)])
      lock.release()
      XCTAssertTrue(expiry.lateLockArrives(), "The abandoned wait must still get the lock")
      let state = try await app.state(for: request.requestID)
      XCTAssertEqual(state, .missing)
    }
  }

  func testHeldLockAfterSendingReportsAnUnknownOutcomeAndRetryRunsOnce() async throws {
    let app = SnipCLIRequestStore(rootURL: root)
    try await app.publishActiveScopeToken("test")
    let expiry = ImmediateExpiry()
    let store = SnipCLIRequestStore(rootURL: root, lockWait: expiry.wait)
    let request = addRequest()
    let lock = Mutex<HeldRequestLock?>(nil)
    let storeRoot = root
    let clock = SleepHookClock {
      try lock.withLock { if $0 == nil { $0 = try HeldRequestLock(root: storeRoot) } }
    }
    do {
      _ = try await SnipCLIService.execute(request, store: store, clock: clock)
      XCTFail("A held lock must stop the command")
    } catch {
      XCTAssertEqual(error as? SnipSnapCLIError, .busyAfterSending(request.requestID))
      let report = SnipCLIErrorReport(
        error: SnipCLIRequestFailure(requestID: request.requestID, cause: error))
      XCTAssertEqual(report.code, "outcome_unknown")
      XCTAssertEqual(report.requestID, request.requestID)
      XCTAssertTrue(report.message.contains("snipsnap status \(request.requestID)"))
      XCTAssertFalse(report.message.contains("safe to run"))
    }
    XCTAssertEqual(expiry.limits, [.seconds(10)])
    lock.withLock { $0?.release() }

    let runs = Mutex(0)
    await app.processPending { received in
      runs.withLock { $0 += 1 }
      return SnipCLIReceipt(request: received, status: .success)
    }
    let retried = try await SnipCLIService.execute(request, store: store)
    XCTAssertTrue(retried.matches(request))
    await app.processPending { received in
      runs.withLock { $0 += 1 }
      return SnipCLIReceipt(request: received, status: .success)
    }
    XCTAssertEqual(runs.withLock { $0 }, 1)
  }

  func testStatusBehindAHeldLockNeverSaysTheRequestDidNotRun() async throws {
    try await SnipCLIRequestStore(rootURL: root).publishActiveScopeToken("test")
    let store = SnipCLIRequestStore(rootURL: root, lockWait: ImmediateExpiry().wait)
    let lock = try HeldRequestLock(root: root)
    defer { lock.release() }
    let id = UUID()
    do {
      _ = try await SnipCLIService.status(id, store: store)
      XCTFail("A held lock must stop the status check")
    } catch {
      XCTAssertEqual(error as? SnipSnapCLIError, .busyAfterSending(id))
      XCTAssertEqual(SnipCLIErrorReport(error: error, requestID: id).code, "outcome_unknown")
    }
  }

  func testLockReleasedJustBeforeTheLimitLetsTheCommandContinue() async throws {
    let app = SnipCLIRequestStore(rootURL: root)
    try await app.publishActiveScopeToken("test")
    let lock = try HeldRequestLock(root: root)
    let store = SnipCLIRequestStore(
      rootURL: root,
      lockWait: SnipStoreLockWait(limit: .seconds(10), waitUntilFinished: { finished, _ in
        lock.release()
        return finished.wait(timeout: .now() + 5) == .success
      }))

    let request = addRequest()
    let state = try await store.enqueue(request)

    XCTAssertEqual(state, .pending)
    let stored = try await app.state(for: request.requestID)
    XCTAssertEqual(stored, .pending)
  }

  private func addRequest() -> SnipCLIRequest {
    SnipCLIRequest(action: .add(content: "Once", list: nil, agentContext: nil), scopeToken: "test")
  }
}

/// Reaches the limit as soon as a wait starts, and can then watch for the lock arriving late.
private final class ImmediateExpiry: Sendable {
  private let waits = Mutex<[(limit: Duration, finished: DispatchSemaphore)]>([])

  var limits: [Duration] { waits.withLock { $0.map { $0.limit } } }

  var wait: SnipStoreLockWait {
    SnipStoreLockWait(limit: .seconds(10), waitUntilFinished: { finished, limit in
      self.waits.withLock { $0.append((limit, finished)) }
      return false
    })
  }

  func lateLockArrives() -> Bool {
    let finished = waits.withLock { $0.last?.finished }
    return finished?.wait(timeout: .now() + 5) == .success
  }
}

/// Holds the request lock as another process would. Without a wait limit the caller would hang,
/// so the lock lets go by itself after five seconds and the test fails instead.
private final class HeldRequestLock: Sendable {
  private let descriptor: Mutex<Int32?>

  init(root: URL) throws {
    let path = root.appendingPathComponent("Agent/Commands/requests.lock").path
    let opened = open(path, O_RDWR)
    guard opened >= 0, flock(opened, LOCK_EX) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    descriptor = Mutex(opened)
    DispatchQueue.global().asyncAfter(deadline: .now() + 5) { self.release() }
  }

  func release() {
    descriptor.withLock {
      if let opened = $0 { close(opened) }
      $0 = nil
    }
  }
}

private struct SleepHookClock: Clock {
  let onSleep: @Sendable () throws -> Void

  var now: ContinuousClock.Instant { .now }
  var minimumResolution: Duration { .zero }

  func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
    try onSleep()
  }
}
