import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

@MainActor
final class DeviceLibrarySyncTests: XCTestCase {
  func testRequestedStopLeavesTheOldAccountBeforeAdoptingTheKeptLibrary() async {
    for result in Self.stops {
      let fixture = Fixture(result: result)

      await fixture.sync.sync()

      XCTAssertEqual(
        fixture.host.events,
        [.preparedForStop, .adoptedLibrary, .syncedClipboard(.requestedSyncEnded(succeeded: true))],
        "\(result)"
      )
      XCTAssertEqual(fixture.settings.mode, .localOnly, "\(result)")
      XCTAssertEqual(fixture.settings.state, result.syncStopIssue.map { .failed($0) }, "\(result)")
    }
  }

  func testRequestedStopTurnsSyncOffWhenTheAppCannotAdoptTheLibrary() async {
    for result in Self.stops {
      let fixture = Fixture(result: result)
      fixture.host.adoptError = SnipLibraryError.storeUnavailable

      await fixture.sync.sync()

      XCTAssertEqual(fixture.settings.mode, .localOnly, "\(result)")
      XCTAssertEqual(fixture.settings.state, result.syncStopIssue.map { .failed($0) }, "\(result)")
      XCTAssertEqual(
        fixture.host.events.last, .syncedClipboard(.requestedSyncEnded(succeeded: false)), "\(result)"
      )
    }
  }

  func testAutomaticStopTurnsSyncOffAndReportsAnUnadoptedLibrary() async {
    for result in Self.stops {
      let fixture = Fixture(result: .noChange)
      fixture.host.adoptError = SnipLibraryError.storeUnavailable
      fixture.sync.startApplyingAutomaticResults()

      await fixture.deliverAutomatic(
        result, until: [.preparedForStop, .reportedUnadoptedLibrary]
      )

      XCTAssertEqual(fixture.settings.mode, .localOnly, "\(result)")
      XCTAssertEqual(fixture.settings.state, result.syncStopIssue.map { .failed($0) }, "\(result)")
    }
  }

  func testSettledAutomaticSyncReloadsClearsTheWarningAndOffersClipboardSync() async {
    let fixture = Fixture(result: .noChange)
    fixture.settings.recordSyncFailure(.retryingSoon)
    fixture.sync.startApplyingAutomaticResults()

    await fixture.deliverAutomatic(.contentUpdated, until: [.reloaded(duringSync: true)])
    XCTAssertEqual(fixture.settings.state, .failed(.retryingSoon))
    await fixture.deliverAutomatic(
      .syncCompleted,
      until: [
        .reloaded(duringSync: true), .reloaded(duringSync: true),
        .syncedClipboard(.automaticSyncSettled),
      ]
    )

    XCTAssertEqual(fixture.settings.state, .ready)
  }

  func testAutomaticIssueShowsSnipsDownloadedWithIt() async {
    let fixture = Fixture(result: .noChange)
    fixture.sync.startApplyingAutomaticResults()

    await fixture.deliverAutomatic(.syncIssue(.retryingSoon), until: [.reloaded(duringSync: true)])
    await fixture.waitForState(.failed(.retryingSoon))
    await fixture.deliverAutomatic(
      .syncCompleted,
      until: [
        .reloaded(duringSync: true), .reloaded(duringSync: true),
        .syncedClipboard(.automaticSyncSettled),
      ]
    )
    XCTAssertEqual(fixture.settings.state, .ready)
  }

  func testRemoteChangesAreRequestedFromTheSession() async {
    let requested = expectation(description: "remote changes")
    let fixture = Fixture(result: .noChange, requestRemoteChanges: { requested.fulfill() })

    await fixture.sync.requestRemoteChanges()

    await fulfillment(of: [requested], timeout: 30)
  }

  func testRequestedSyncReportsAnIssueAndItsClipboardMoment() async {
    let fixture = Fixture(result: .syncIssue(.iCloudStorageFull))

    await fixture.sync.sync()

    XCTAssertEqual(fixture.settings.state, .failed(.iCloudStorageFull))
    XCTAssertEqual(
      fixture.host.events, [.syncedClipboard(.requestedSyncEnded(succeeded: false))]
    )
  }

  func testSyncCanLeaveTheClipboardToItsCaller() async {
    let fixture = Fixture(result: .contentUpdated)

    await fixture.sync.sync(includingClipboard: false)

    XCTAssertEqual(fixture.host.events, [.reloaded(duringSync: false)])
    XCTAssertEqual(fixture.settings.state, .ready)
  }

  func testRetryRunsTheRetryTransferOnly() async {
    let fixture = Fixture(result: .syncIssue(.retryingSoon), retryResult: .syncCompleted)
    fixture.settings.recordSyncFailure(.iCloudStorageFull)

    await fixture.sync.retry()

    XCTAssertEqual(fixture.settings.state, .ready)
  }

  func testTurningSyncOffInSettingsAdoptsTheLibraryThroughTheHost() async {
    let fixture = Fixture(result: .noChange)

    await fixture.settings.disableICloudSync(.refreshThenCopy)

    XCTAssertEqual(fixture.host.events, [.adoptedLibrary])
    XCTAssertEqual(fixture.settings.mode, .localOnly)
  }

  private static let stops: [SnipSnapCloudSyncResult] = [
    .iCloudDataReset, .iCloudSignedOut, .iCloudAccountChanged,
  ]
}

@MainActor
private final class Fixture {
  let host = Host()
  let settings = SyncedContentSettingsModel(mode: .iCloudSync, disableAction: { _ in })
  let sync: DeviceLibrarySync
  private let automatic = AsyncStream.makeStream(of: SnipSnapCloudSyncResult.self)

  init(
    result: SnipSnapCloudSyncResult, retryResult: SnipSnapCloudSyncResult = .noChange,
    requestRemoteChanges: @escaping @Sendable () async throws -> Void = {}
  ) {
    sync = DeviceLibrarySync(
      session: SnipSnapCloudSyncSession(
        synchronize: { result },
        retry: { retryResult },
        requestRemoteChanges: requestRemoteChanges,
        enable: { .enabled },
        activeLibrary: { throw SnipLibraryError.storeUnavailable },
        activeRecoveryScope: { nil },
        automaticSyncResults: automatic.stream
      ),
      settings: settings
    )
    sync.connect(host)
  }

  /// Returns once the host has seen `events`, or after a deadline so the caller's checks can fail.
  func deliverAutomatic(_ result: SnipSnapCloudSyncResult, until events: [Host.Event]) async {
    automatic.continuation.yield(result)
    let deadline = ContinuousClock.now + .seconds(30)
    while host.events != events, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertEqual(host.events, events, "\(result)")
  }

  /// The warning is recorded just after the reload the host sees.
  func waitForState(_ state: SyncedContentSettingsState) async {
    let deadline = ContinuousClock.now + .seconds(30)
    while settings.state != state, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertEqual(settings.state, state)
  }
}

@MainActor
private final class Host: DeviceLibrarySyncHost {
  enum Event: Equatable {
    case reloaded(duringSync: Bool), adoptedLibrary, preparedForStop, reportedUnadoptedLibrary
    case syncedClipboard(DeviceLibrarySyncMoment)
  }

  var adoptError: (any Error)?
  private(set) var events: [Event] = []

  func reloadLibraryContents(duringSync: Bool) async { events.append(.reloaded(duringSync: duringSync)) }

  func adoptActiveLibrary() async throws {
    if let adoptError { throw adoptError }
    events.append(.adoptedLibrary)
  }

  func prepareForSyncStop() async { events.append(.preparedForStop) }

  func syncClipboard(at moment: DeviceLibrarySyncMoment) async {
    events.append(.syncedClipboard(moment))
  }

  func automaticSyncStopCouldNotAdoptLibrary(_ error: any Error) {
    events.append(.reportedUnadoptedLibrary)
  }
}
