import SnipSnapCore

/// Clipboard sync follows this device's library. Each app chooses which moments start one.
public enum DeviceLibrarySyncMoment: Equatable, Sendable {
  /// A sync this app asked for ended. It failed or reported an issue unless `succeeded`.
  case requestedSyncEnded(succeeded: Bool)
  /// Automatic sync has no work or failures left.
  case automaticSyncSettled
}

/// What `DeviceLibrarySync` needs each app to do. It decides when and in what order.
@MainActor
public protocol DeviceLibrarySyncHost: AnyObject {
  /// `duringSync` is true for an automatic result, which can arrive before its sync ends.
  func reloadLibraryContents(duringSync: Bool) async

  /// Shows the library sync mode uses now, which can be a different store.
  func adoptActiveLibrary() async throws

  /// Runs before a stop adopts the kept library. The clipboard leaves the old account here.
  func prepareForSyncStop() async

  func syncClipboard(at moment: DeviceLibrarySyncMoment) async

  /// Automatic sync stopped, but the app couldn't adopt the kept library.
  func automaticSyncStopCouldNotAdoptLibrary(_ error: any Error)
}

extension DeviceLibrarySyncHost {
  public func automaticSyncStopCouldNotAdoptLibrary(_ error: any Error) {}
}

/// Runs iCloud sync for this device's library and applies every result to Settings and the app.
/// Additional accounts sync through `LibraryAccount`.
@MainActor
public final class DeviceLibrarySync: LibrarySyncing {
  private let session: SnipSnapCloudSyncSession
  private let settings: SyncedContentSettingsModel
  private weak var host: (any DeviceLibrarySyncHost)?
  private var automaticResults: Task<Void, Never>?

  public init(session: SnipSnapCloudSyncSession, settings: SyncedContentSettingsModel) {
    self.session = session
    self.settings = settings
  }

  /// Turning sync on or off in Settings also adopts the library through this host.
  public func connect(_ host: any DeviceLibrarySyncHost) {
    self.host = host
    let adopt: SyncedContentSettingsModel.CompletionAction = { [weak self] in
      try await self?.host?.adoptActiveLibrary()
    }
    settings.setEnableCompletionAction(adopt)
    settings.setDisableCompletionAction(adopt)
  }

  public func startApplyingAutomaticResults() {
    guard automaticResults == nil else { return }
    let results = session.automaticSyncResults
    automaticResults = Task { [weak self] in
      for await result in results {
        guard let self, !Task.isCancelled else { return }
        await applyAutomatic(result)
      }
    }
  }

  public func stopApplyingAutomaticResults() {
    automaticResults?.cancel()
    automaticResults = nil
  }

  /// Syncs now. Pass false when the caller handles clipboard sync itself.
  public func sync(includingClipboard: Bool = true) async {
    await run(includingClipboard: includingClipboard) { try await $0.synchronize() }
  }

  /// The user's Try Again. A retry during another does nothing.
  public func retry() async {
    await settings.performExplicitSync {
      await run(includingClipboard: true) { try await $0.retrySynchronization() }
    }
  }

  public func scheduleAfterLocalChange() async {
    await session.scheduleAutomaticSync()
  }

  /// For launch and return to the front, since a push can be late or missed.
  public func requestRemoteChanges() async {
    await session.requestRemoteChanges()
  }

  private func run(
    includingClipboard: Bool,
    _ transfer: (SnipSnapCloudSyncSession) async throws -> SnipSnapCloudSyncResult
  ) async {
    guard let host else { return }
    let succeeded = await applyRequested(host: host, transfer)
    if includingClipboard {
      await host.syncClipboard(at: .requestedSyncEnded(succeeded: succeeded))
    }
  }

  private func applyRequested(
    host: any DeviceLibrarySyncHost,
    _ transfer: (SnipSnapCloudSyncSession) async throws -> SnipSnapCloudSyncResult
  ) async -> Bool {
    let start = settings.recordSyncStarted()
    var stopIssue: SyncedContentSyncIssue?
    do {
      let result = try await transfer(session)
      switch result {
      case .noChange, .syncScheduled:
        break
      case .contentUpdated:
        await host.reloadLibraryContents(duringSync: false)
      case .syncCompleted:
        await host.reloadLibraryContents(duringSync: false)
        settings.recordOutstandingSyncRecovered()
      case .iCloudDataReset, .iCloudSignedOut, .iCloudAccountChanged:
        let issue = result.syncStopIssue ?? .iCloudAccountChanged
        stopIssue = issue
        await host.prepareForSyncStop()
        try await host.adoptActiveLibrary()
        settings.recordSyncStopped(issue)
      case .syncIssue(let issue):
        settings.recordSyncFailure(issue)
        return false
      case .iCloudSyncSettingUp, .iCloudSyncEnabled:
        guard await result.applyEnableProgress(
          to: settings, started: start, reload: { try await host.adoptActiveLibrary() }
        ) else { return false }
      }
      settings.recordSyncCompleted()
      return true
    } catch {
      settings.recordSyncFailure(SnipSnapCloudSyncIssueMapper.issue(for: error))
      // The stop itself happened, so sync turns off even when the app couldn't adopt the library.
      if let stopIssue { settings.recordSyncStopped(stopIssue) }
      return false
    }
  }

  private func applyAutomatic(_ result: SnipSnapCloudSyncResult) async {
    guard let host else { return }
    switch result {
    case .contentUpdated:
      await host.reloadLibraryContents(duringSync: true)
    case .syncCompleted:
      await host.reloadLibraryContents(duringSync: true)
      settings.recordOutstandingSyncRecovered()
      await host.syncClipboard(at: .automaticSyncSettled)
    case .iCloudDataReset, .iCloudSignedOut, .iCloudAccountChanged:
      await host.prepareForSyncStop()
      do {
        try await host.adoptActiveLibrary()
      } catch {
        host.automaticSyncStopCouldNotAdoptLibrary(error)
      }
      settings.recordSyncStopped(result.syncStopIssue ?? .iCloudAccountChanged)
    case .syncIssue(let issue):
      // An unresolved issue can arrive with downloaded snips.
      await host.reloadLibraryContents(duringSync: true)
      settings.recordSyncFailure(issue)
    case .noChange, .syncScheduled, .iCloudSyncSettingUp, .iCloudSyncEnabled:
      break
    }
  }
}
