import Foundation
import XCTest
@testable import SnipSnapCloud
import SnipSnapCore
import SnipSnapPersistence

final class CloudSyncSessionTests: XCTestCase {
  func testTryAgainWaitsForCurrentSyncInsteadOfReportingPause() async throws {
    let probe = SessionWorkProbe()
    let session = makeSession(probe)
    let first = Task { try await session.synchronize() }
    await probe.waitUntilPaused()
    let prematureCompletion = expectation(description: "Retry must wait for active work")
    prematureCompletion.isInverted = true
    let retry = Task {
      defer { prematureCompletion.fulfill() }
      return try await session.retrySynchronization()
    }
    await fulfillment(of: [prematureCompletion], timeout: 0.05)
    await probe.resume()

    _ = try await first.value
    let result = try await retry.value
    XCTAssertEqual(result, .contentUpdated)
    let events = await probe.events()
    XCTAssertEqual(events, ["sync", "retry"])
  }

  func testLocalChangesDuringSyncBecomeOneFollowUpRequest() async throws {
    let probe = SessionWorkProbe()
    let session = makeSession(probe)
    let first = Task { try await session.synchronize() }
    await probe.waitUntilPaused()
    for _ in 0..<20 { await session.scheduleAutomaticSync() }
    await probe.resume()
    _ = try await first.value
    await probe.waitForEvent("schedule")

    let events = await probe.events()
    XCTAssertEqual(events, ["sync", "schedule"])
  }

  func testRemoteChangeRequestSurvivesNormalSyncButTryAgainAnswersIt() async throws {
    let probe = SessionWorkProbe()
    let session = makeSession(probe)
    let first = Task { try await session.synchronize() }
    await probe.waitUntilPaused()
    await session.scheduleAutomaticSync()
    await session.requestRemoteChanges()
    await session.requestRemoteChanges()
    let second = Task { try await session.synchronize() }
    try await waitForQueuedRequests(4, in: session)
    await probe.resume()
    _ = try await first.value
    _ = try await second.value
    await probe.waitForEvent("remote")
    let beforeRetry = await probe.events()
    XCTAssertEqual(beforeRetry, ["sync", "sync", "remote"])

    await session.requestRemoteChanges()
    _ = try await session.retrySynchronization()
    let events = await probe.events()
    XCTAssertEqual(events.last, "retry")
  }

  func testCancelledCallerDoesNotCancelSharedSyncWork() async throws {
    let probe = SessionWorkProbe()
    let session = makeSession(probe)
    let first = Task { try await session.synchronize() }
    await probe.waitUntilPaused()
    first.cancel()
    do {
      _ = try await first.value
      XCTFail("Expected the caller to stop waiting")
    } catch is CancellationError {}
    await session.scheduleAutomaticSync()
    await probe.resume()
    await probe.waitForEvent("schedule")

    let events = await probe.events()
    XCTAssertEqual(events, ["sync", "schedule"])
  }

  func testDisableWaitsForSyncAndCancelledQueuedDisableDoesNotRun() async throws {
    let probe = SessionWorkProbe()
    let session = makeSession(probe)
    let first = Task { try await session.synchronize() }
    await probe.waitUntilPaused()
    let prematureDisable = expectation(description: "Disable must wait for sync")
    prematureDisable.isInverted = true
    let disabling = Task {
      defer { prematureDisable.fulfill() }
      try await session.disableICloudSync(.useCurrentCache)
    }
    await fulfillment(of: [prematureDisable], timeout: 0.05)
    disabling.cancel()
    do {
      try await disabling.value
      XCTFail("Expected cancelled disable to stop")
    } catch is CancellationError {}
    await probe.resume()
    _ = try await first.value

    let events = await probe.events()
    XCTAssertEqual(events, ["sync"])
  }

  func testQueuedSyncAndTryAgainShareOneTryAgainRun() async throws {
    let probe = SessionWorkProbe()
    let session = makeSession(probe)
    let first = Task { try await session.synchronize() }
    await probe.waitUntilPaused()
    let sync = Task { try await session.synchronize() }
    let retry = Task { try await session.retrySynchronization() }
    try await waitForQueuedRequests(2, in: session)
    await probe.resume()

    _ = try await first.value
    let syncResult = try await sync.value
    let retryResult = try await retry.value
    XCTAssertEqual(syncResult, .contentUpdated)
    XCTAssertEqual(retryResult, .contentUpdated)
    let events = await probe.events()
    XCTAssertEqual(events, ["sync", "retry"])
  }

  func testCancelledQueuedRequestNeverRunsAndLaterRequestsStillSync() async throws {
    let probe = SessionWorkProbe()
    let session = makeSession(probe)
    let first = Task { try await session.synchronize() }
    await probe.waitUntilPaused()
    let retry = Task { try await session.retrySynchronization() }
    try await waitForQueuedRequests(1, in: session)
    retry.cancel()
    try await waitForQueuedRequests(0, in: session)
    await probe.resume()
    do {
      _ = try await retry.value
      XCTFail("Expected the cancelled Try Again to stop waiting")
    } catch is CancellationError {}
    _ = try await first.value

    let later = try await session.synchronize()
    XCTAssertEqual(later, .contentUpdated)
    let events = await probe.events()
    XCTAssertEqual(events, ["sync", "sync"])
  }

  func testFailureReachesAutomaticErrorHandlerOnlyWhenScheduledSyncJoinedTheRun() async throws {
    let probe = SessionWorkProbe()
    let reports = ErrorReports()
    let handlerRelease = Latch()
    let callerResumed = Latch()
    let session = SnipSnapCloudSyncSession(
      synchronize: { try await probe.run("sync"); return .contentUpdated },
      retry: { try await probe.run("retry"); throw SessionTestError("retry") },
      scheduleAutomaticSync: {
        try await probe.run("schedule")
        throw SessionTestError("schedule")
      },
      enable: { try await probe.run("enable"); return .enabled },
      activeLibrary: { throw SyncModePersistenceError.missingStore },
      activeRecoveryScope: { throw SyncModePersistenceError.missingStore },
      automaticErrorHandler: { error in
        await reports.record(error as? SessionTestError ?? SessionTestError("unexpected \(error)"))
        await handlerRelease.wait()
      }
    )
    let first = Task { try await session.synchronize() }
    await probe.waitUntilPaused()
    let retry = Task { () async -> Result<SnipSnapCloudSyncResult, any Error> in
      let result: Result<SnipSnapCloudSyncResult, any Error>
      do {
        result = .success(try await session.retrySynchronization())
      } catch {
        result = .failure(error)
      }
      await callerResumed.open()
      return result
    }
    await session.scheduleAutomaticSync()
    try await waitForQueuedRequests(2, in: session)
    await probe.resume()
    _ = try await first.value

    try await waitUntil("the automatic error handler receives the failure") {
      await reports.values() == [SessionTestError("retry")]
    }
    try await Task.sleep(for: .milliseconds(50))
    let resumedDuringReport = await callerResumed.isOpen
    XCTAssertFalse(resumedDuringReport, "The caller must wait for the automatic error report")
    await handlerRelease.open()
    switch await retry.value {
    case .success:
      XCTFail("Expected Try Again that absorbed scheduled sync to fail")
    case .failure(let error):
      XCTAssertEqual(error as? SessionTestError, SessionTestError("retry"))
    }
    do {
      _ = try await session.retrySynchronization()
      XCTFail("Expected Try Again alone to fail")
    } catch let error as SessionTestError {
      XCTAssertEqual(error, SessionTestError("retry"))
      let reported = await reports.values()
      XCTAssertEqual(reported, [SessionTestError("retry")])
    }
    await session.scheduleAutomaticSync()
    await probe.waitForEvent("schedule")
    // Queued while scheduled sync runs, so it returns only after that run reports its failure.
    let later = try await session.synchronize()
    XCTAssertEqual(later, .contentUpdated)

    let reported = await reports.values()
    XCTAssertEqual(reported, [SessionTestError("retry"), SessionTestError("schedule")])
    let events = await probe.events()
    XCTAssertEqual(events, ["sync", "retry", "retry", "schedule", "sync"])
  }

  /// The session runs mode operations one at a time through its gate.
  func testDisableAndCancelSetupWaitForAnEnableInFlight() async throws {
    let probe = SessionWorkProbe()
    let session = SnipSnapCloudSyncSession(
      synchronize: { .noChange },
      enable: { try await probe.run("enable"); return .enabled },
      cancelEnable: { try await probe.run("cancel setup"); return .cancelled },
      disable: { _ in try await probe.run("disable") },
      activeLibrary: { throw SyncModePersistenceError.missingStore },
      activeRecoveryScope: { throw SyncModePersistenceError.missingStore }
    )
    let enable = Task { try await session.enableICloudSync() }
    await probe.waitUntilPaused()

    let disableWaits = expectation(description: "Disable waits for the enable in flight")
    disableWaits.isInverted = true
    let cancelWaits = expectation(description: "Cancel setup waits for the enable in flight")
    cancelWaits.isInverted = true
    let disable = Task {
      defer { disableWaits.fulfill() }
      try await session.disableICloudSync(.useCurrentCache)
    }
    let cancelSetup = Task {
      defer { cancelWaits.fulfill() }
      try await session.cancelICloudSyncSetup()
    }
    await fulfillment(of: [disableWaits, cancelWaits], timeout: 0.05)
    let whileEnabling = await probe.events()
    XCTAssertEqual(whileEnabling, ["enable"])

    await probe.resume()
    let enabled = try await enable.value
    try await disable.value
    try await cancelSetup.value
    XCTAssertEqual(enabled, .enabled)
    let events = await probe.events()
    XCTAssertEqual(events.first, "enable")
    XCTAssertEqual(Set(events.dropFirst()), ["disable", "cancel setup"])
  }

  /// The app gives the account handler the session's gate, so the handler's calls also wait for
  /// a mode operation in flight.
  @MainActor
  func testAccountHandlerWaitsForAnEnableInFlight() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("SharedModeGate-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let probe = SessionWorkProbe()
    let local = try SwiftDataSnipLibrary(
      storeURL: root.appendingPathComponent("source.store", isDirectory: false)
    )
    let services = SnipSnapCloudAppAssembly.simulatedLocalOnlyServices(
      rootURL: root.appendingPathComponent("SyncMode", isDirectory: true),
      sourceLibrary: PausingSourceLibrary(base: local, probe: probe)
    )
    let session = try XCTUnwrap(services.syncSession)
    let handler = try XCTUnwrap(services.makeCloudSyncHandler(
      syncWhenPossible: {},
      retrySyncWhenPossible: {},
      scheduleSyncAfterLocalChange: {}
    ))
    let enable = Task {
      do {
        let outcome = try await session.enableICloudSync()
        await probe.heldWorkFinished()
        return outcome
      } catch {
        await probe.heldWorkFinished()
        throw error
      }
    }
    await probe.waitUntilPaused()
    guard await probe.events() == ["source read"] else {
      _ = try await enable.value
      XCTFail("The enable finished without reaching its local-library read")
      return
    }

    let checkWaits = expectation(description: "The account handler waits for the enable in flight")
    checkWaits.isInverted = true
    let check = Task {
      defer { checkWaits.fulfill() }
      return try await handler.isCloudSyncActive()
    }
    await fulfillment(of: [checkWaits], timeout: 0.05)

    await probe.resume()
    let enabled = try await enable.value
    let isActive = try await check.value
    XCTAssertEqual(enabled, .enabled)
    XCTAssertTrue(isActive)
  }

  /// Waits for callers to join the queue rather than for a fixed time.
  private func waitForQueuedRequests(
    _ count: Int,
    in session: SnipSnapCloudSyncSession,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    try await waitUntil("\(count) sync requests are queued", file: file, line: line) {
      await session.queuedRequestCount == count
    }
  }

  /// Fails instead of hanging when the condition doesn't hold within two seconds.
  private func waitUntil(
    _ description: String,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () async -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while await !condition() {
      guard ContinuousClock.now < deadline else {
        XCTFail("Timed out waiting until \(description)", file: file, line: line)
        return
      }
      try await Task.sleep(for: .milliseconds(1))
    }
  }

  private func makeSession(_ probe: SessionWorkProbe) -> SnipSnapCloudSyncSession {
    SnipSnapCloudSyncSession(
      synchronize: { try await probe.run("sync"); return .contentUpdated },
      retry: { try await probe.run("retry"); return .contentUpdated },
      scheduleAutomaticSync: { try await probe.run("schedule") },
      requestRemoteChanges: { try await probe.run("remote") },
      enable: { try await probe.run("enable"); return .enabled },
      disable: { _ in try await probe.run("disable") },
      activeLibrary: { throw SyncModePersistenceError.missingStore },
      activeRecoveryScope: { throw SyncModePersistenceError.missingStore }
    )
  }
}

private struct SessionTestError: Error, Equatable {
  let name: String

  init(_ name: String) {
    self.name = name
  }
}

private actor ErrorReports {
  private var recorded: [SessionTestError] = []

  func record(_ error: SessionTestError) {
    recorded.append(error)
  }

  func values() -> [SessionTestError] { recorded }
}

/// Suspends callers of `wait()` until `open()`, then lets every later call through.
private actor Latch {
  private(set) var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  func open() {
    isOpen = true
    waiters.forEach { $0.resume() }
    waiters = []
  }
}

private actor SessionWorkProbe {
  private var active = false
  private var paused = false
  private var pauseNext = true
  private var heldWorkIsDone = false
  private var recorded: [String] = []
  private var release: CheckedContinuation<Void, Never>?
  private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
  private var eventWaiters: [(String, CheckedContinuation<Void, Never>)] = []

  func run(_ name: String) async throws {
    guard !active else { throw CloudTransportError.syncAlreadyRunning }
    active = true
    defer { active = false }
    recorded.append(name)
    let ready = eventWaiters.filter { $0.0 == name }
    eventWaiters.removeAll { $0.0 == name }
    ready.forEach { $0.1.resume() }
    if pauseNext {
      pauseNext = false
      paused = true
      pauseWaiters.forEach { $0.resume() }
      pauseWaiters = []
      await withCheckedContinuation { release = $0 }
    }
  }

  func waitUntilPaused() async {
    if paused || heldWorkIsDone { return }
    await withCheckedContinuation { pauseWaiters.append($0) }
  }

  /// Ends `waitUntilPaused()` for work that finished without reaching `run`.
  func heldWorkFinished() {
    heldWorkIsDone = true
    pauseWaiters.forEach { $0.resume() }
    pauseWaiters = []
  }

  func resume() {
    paused = false
    release?.resume()
    release = nil
  }

  func waitForEvent(_ name: String) async {
    if recorded.contains(name) { return }
    await withCheckedContinuation { eventWaiters.append((name, $0)) }
  }

  func events() -> [String] { recorded }
}

/// Holds the enable at its read of the local library until `probe.resume()`.
private struct PausingSourceLibrary: SnipLibrary {
  let base: any SnipLibrary
  let probe: SessionWorkProbe

  func snapshot(sortedBy sortMode: SnipSortMode) async -> SnipLibrarySnapshot {
    await base.snapshot(sortedBy: sortMode)
  }

  func checkedSnapshot(sortedBy sortMode: SnipSortMode) async throws -> SnipLibrarySnapshot {
    try await base.checkedSnapshot(sortedBy: sortMode)
  }

  func perform(
    _ command: SnipLibraryCommand,
    sortedBy sortMode: SnipSortMode
  ) async throws -> SnipLibraryUpdate {
    try await base.perform(command, sortedBy: sortMode)
  }

  func transferSnapshot(revision: UInt64) async throws -> SnipLibraryTransferSnapshot {
    try await probe.run("source read")
    return try await base.transferSnapshot(revision: revision)
  }
}
