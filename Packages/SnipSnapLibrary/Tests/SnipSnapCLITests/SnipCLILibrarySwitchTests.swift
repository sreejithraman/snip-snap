import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest
@testable import SnipSnapCLI

/// The active library changes while a command waits, so its result is hidden.
final class SnipCLILibrarySwitchTests: XCTestCase {
  private var root: URL!
  private var store: SnipCLIRequestStore!

  override func setUp() async throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    store = SnipCLIRequestStore(rootURL: root)
    try await store.publishActiveScopeToken("first")
  }

  override func tearDown() { try? FileManager.default.removeItem(at: root) }

  func testSwitchAfterTheLastCheckReportsAnUnknownOutcome() async throws {
    let error = try await failure(of: .createList(name: "Private"), advancing: .seconds(5))
    try await assertHidden(error)
  }

  func testSwitchDuringTheWaitReportsAnUnknownOutcome() async throws {
    let error = try await failure(of: .createList(name: "Private"), advancing: .milliseconds(50))
    try await assertHidden(error)
  }

  func testSwitchAfterASyncCommandReportsAnUnknownOutcome() async throws {
    let error = try await failure(of: .extended(.application(.retrySync)), advancing: .seconds(5))
    try await assertHidden(error)
  }

  func testSwitchBeforeTheAppStartsMeansTheCommandNeverRuns() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Private"), scopeToken: "first")
    let clock = ManualWaitClock()
    let execution = Task { [store = store!] in
      try await SnipCLIService.execute(request, store: store, clock: clock)
    }
    try await clock.waitUntilSomeoneSleeps()
    try await store.publishActiveScopeToken("second")
    clock.advance(by: .milliseconds(50))
    do {
      _ = try await execution.value
      XCTFail("The command was meant for the first library.")
    } catch SnipCLIRequestError.scopeChanged {}

    try await store.publishActiveScopeToken("first")
    await store.processPending { received in
      XCTFail("A command reported as not run must not run later.")
      return SnipCLIReceipt(request: received, status: .success)
    }
  }

  func testRetryInAnotherLibraryReportsAnUnknownOutcome() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Private"))
    _ = try await store.enqueue(request.scoped(to: "first"))
    await store.processPending { SnipCLIReceipt(request: $0, status: .success) }
    try await store.publishActiveScopeToken("second")
    do {
      _ = try await SnipCLIService.execute(request, store: store)
      XCTFail("The request ID belongs to the first library.")
    } catch {
      XCTAssertEqual(error as? SnipSnapCLIError, .outcomeUnknown(request.requestID))
    }
  }

  func testRejectedRetryLeavesTheOtherLibrarysCommandQueued() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Private"))
    _ = try await store.enqueue(request.scoped(to: "first"))
    try await store.publishActiveScopeToken("second")
    do {
      _ = try await SnipCLIService.execute(request, store: store)
      XCTFail("The request ID belongs to the first library.")
    } catch {
      XCTAssertEqual(error as? SnipSnapCLIError, .outcomeUnknown(request.requestID))
    }
    try await store.publishActiveScopeToken("first")
    let state = try await store.state(for: request.requestID)
    XCTAssertEqual(state, .pending)
  }

  func testAReadClearedByAnotherCommandIsNotReportedAsNeverQueued() async throws {
    let request = SnipCLIRequest(action: .listLists, scopeToken: "first")
    let clock = ManualWaitClock()
    let execution = Task { [store = store!] in
      try await SnipCLIService.execute(request, store: store, clock: clock)
    }
    try await clock.waitUntilSomeoneSleeps()
    await store.processPending { SnipCLIReceipt(request: $0, status: .success) }
    try await store.releaseReceipt(request.requestID)
    clock.advance(by: .seconds(5))
    do {
      _ = try await execution.value
      XCTFail("The result is gone.")
    } catch {
      XCTAssertEqual(error as? SnipSnapCLIError, .outcomeUnknown(request.requestID))
    }
  }

  func testAStaleWaitLeavesALaterCommandQueuedAfterASwitch() async throws {
    try await assertStaleWaitLeavesALaterCommandQueued(advancing: .milliseconds(50))
  }

  func testAStaleWaitLeavesALaterCommandQueuedAtItsDeadline() async throws {
    try await assertStaleWaitLeavesALaterCommandQueued(advancing: .seconds(5))
  }

  func testSwitchBeforeAResultIsShownReportsAnUnknownOutcome() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Private"), scopeToken: "first")
    _ = try await store.enqueue(request)
    await store.processPending { SnipCLIReceipt(request: $0, status: .success) }
    let found = try await SnipCLIService.status(request.requestID, store: store)
    try await store.publishActiveScopeToken("second")
    do {
      try await SnipCLIService.deliver(found, requestID: request.requestID, json: true, store: store)
      XCTFail("A result from the first library must stay hidden.")
    } catch {
      XCTAssertEqual(error as? SnipSnapCLIError, .outcomeUnknown(request.requestID))
      let message = SnipCLIErrorReport(error: error, requestID: request.requestID).message
      XCTAssertTrue(message.contains("snipsnap status \(request.requestID)"), message)
    }
  }

  func testSwitchWhileTheAppRunsTheCommandReportsAnUnknownOutcome() async throws {
    let request = SnipCLIRequest(action: .createList(name: "Private"), scopeToken: "first")
    let clock = ManualWaitClock()
    let execution = Task { [store = store!] in
      try await SnipCLIService.execute(request, store: store, clock: clock)
    }
    try await clock.waitUntilSomeoneSleeps()
    await store.processPending { [store = store!] received in
      try await store.publishActiveScopeToken("second")
      clock.advance(by: .milliseconds(50))
      let result = await execution.result
      XCTAssertThrowsError(try result.get()) {
        XCTAssertEqual($0 as? SnipSnapCLIError, .outcomeUnknown(request.requestID))
      }
      return SnipCLIReceipt(request: received, status: .success)
    }
    try await store.publishActiveScopeToken("first")
    guard case .completed = try await SnipCLIService.status(request.requestID, store: store) else {
      return XCTFail("The command must finish even though its caller stopped waiting.")
    }
  }

  func testStatusInAnotherLibraryDoesNotSayTheRequestNeverExisted() {
    let message = SnipSnapCLIError.requestNotFound.description
    XCTAssertTrue(message.contains("in the library Snip Snap is showing"), message)
  }

  /// The first library's read is finished and cleared before the second library reuses its ID.
  private func assertStaleWaitLeavesALaterCommandQueued(advancing time: Duration) async throws {
    let read = SnipCLIRequest(action: .listLists, scopeToken: "first")
    let clock = ManualWaitClock()
    let execution = Task { [store = store!] in
      try await SnipCLIService.execute(read, store: store, clock: clock)
    }
    try await clock.waitUntilSomeoneSleeps()
    await store.processPending { SnipCLIReceipt(request: $0, status: .success) }
    try await store.releaseReceipt(read.requestID)
    try await store.publishActiveScopeToken("second")
    let write = SnipCLIRequest(
      action: .createList(name: "Later"), requestID: read.requestID, scopeToken: "second")
    _ = try await store.enqueue(write)
    clock.advance(by: time)
    do {
      _ = try await execution.value
      XCTFail("The read's result is gone.")
    } catch {
      XCTAssertEqual(error as? SnipSnapCLIError, .outcomeUnknown(read.requestID))
    }
    let state = try await store.state(for: write.requestID)
    XCTAssertEqual(state, .pending)
  }

  private struct Failure {
    let request: SnipCLIRequest
    let error: any Error
  }

  /// Runs a command that finishes in the first library just before the second one opens.
  private func failure(of action: SnipCLIAction, advancing time: Duration) async throws -> Failure {
    let request = SnipCLIRequest(action: action, scopeToken: "first")
    let clock = ManualWaitClock()
    let execution = Task { [store = store!] in
      try await SnipCLIService.execute(request, store: store, clock: clock)
    }
    try await clock.waitUntilSomeoneSleeps()
    await store.processPending {
      SnipCLIReceipt(request: $0, status: .success, lists: [
        SnipList(id: UUID(), name: "Private", systemImage: "folder", position: 1)
      ])
    }
    try await store.publishActiveScopeToken("second")
    clock.advance(by: time)
    do {
      _ = try await execution.value
    } catch { return Failure(request: request, error: error) }
    XCTFail("A result from the first library must stay hidden.")
    throw CancellationError()
  }

  private func assertHidden(_ failure: Failure) async throws {
    let id = failure.request.requestID
    XCTAssertEqual(failure.error as? SnipSnapCLIError, .outcomeUnknown(id))
    let report = SnipCLIErrorReport(error: SnipCLIRequestFailure(
      requestID: id, mayHaveEarlierAttempt: false, cause: failure.error))
    XCTAssertEqual(report.code, "outcome_unknown")
    XCTAssertTrue(report.message.contains("snipsnap status \(id.uuidString)"), report.message)
    XCTAssertTrue(report.message.contains("switch back"), report.message)
    XCTAssertFalse(report.message.contains("Private"), report.message)

    try await store.publishActiveScopeToken("first")
    guard case .completed(let receipt) = try await SnipCLIService.status(id, store: store) else {
      return XCTFail("The first library must still show the result.")
    }
    XCTAssertTrue(receipt.matches(failure.request))
  }
}
