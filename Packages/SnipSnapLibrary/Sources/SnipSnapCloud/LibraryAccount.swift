import CloudKit
import Foundation
import Observation
import SnipSnapCore
import SnipSnapPersistence

/// The sync lifecycle is created before its account can be referenced.
@MainActor
private final class DownloadReceiver {
  weak var account: LibraryAccount?
}

/// One connected library. All callbacks, including late downloads and sync
/// completions, stay bound to this instance even when another library is shown.
@MainActor @Observable
public final class LibraryAccount: Identifiable, LibrarySyncing {
  public nonisolated let id: UUID
  public internal(set) var name: String
  public let rootURL: URL
  public let defaults: UserDefaults
  public static func defaultsSuite(_ id: UUID) -> String {
    "snipsnap.library." + id.uuidString
  }
  public let assembly: SnipLibraryAssembly
  public private(set) var recoveryScope: SnipRecoveryScope?
  public let shareImports: ShareImportStore?
  public let settings: SyncedContentSettingsModel
  public private(set) var attachmentHandler: (any SyncedAttachmentHandling)?
  @ObservationIgnored public var onReload: (@MainActor @Sendable (UnreadSnipLibrary?) async -> Void)?
  /// A download was saved while its sync is still running.
  @ObservationIgnored public var onDownload: (@MainActor @Sendable () async -> Void)?

  let client: CloudWebSession?
  let operationGate = AsyncOperationGate()
  private let session: SnipSnapCloudSyncSession?
  @ObservationIgnored private var scheduled: Task<Void, Never>?
  @ObservationIgnored private var showingDownload: Task<Void, Never>?
  @ObservationIgnored private var connected = true

  public var needsSignIn: Bool {
    switch settings.state {
    case .failed(.signInRequired), .enabling(.signInRequired),
         .failed(.checkingAccount), .enabling(.checkingAccount): true
    default: false
    }
  }

  public var canSyncNow: Bool {
    guard connected, !needsSignIn, settings.state != .failed(.iCloudDataReset),
          settings.state != .failed(.iCloudAccountChanged) else { return false }
    return settings.canSyncNow || settings.canEnable
  }

  init(
    entry: LibraryAccountIndex.Entry, rootURL: URL, cacheRootURL: URL?,
    shareImports: ShareImportStore?, client: CloudWebSession?,
    control: CloudRecordID = CloudCollectionAssembly.productionControlID,
    fixedDescriptor: CloudCollectionDescriptor? = nil
  ) throws {
    guard let name = entry.name else { throw LibraryAccountIssue.unavailable }
    guard let defaults = UserDefaults(suiteName: Self.defaultsSuite(entry.id)) else {
      throw LibraryAccountIssue.unavailable
    }
    id = entry.id
    self.defaults = defaults
    self.name = name
    self.rootURL = rootURL
    self.shareImports = shareImports
    self.client = client
    let location = SnipLibraryLocation.appContainer(applicationSupportURL: rootURL)
    let syncRoot = location.syncModeRootURL
    if let binding = SyncModeActivationManifestReader.recoveryNamespace(at: syncRoot),
       binding.accountLineage != entry.account {
      throw LibraryAccountIssue.wrongAccount
    }
    let source = try SwiftDataSnipLibrary(storeURL: location.storeURL)
    assembly = SnipLibraryAssembly(
      library: source, syncModeRootURL: syncRoot, attachmentCacheRootURL: cacheRootURL
    )
    recoveryScope = assembly.recoveryScope
    guard !assembly.libraryUnavailable, let store = assembly.syncModeStore else {
      throw LibraryAccountIssue.unavailable
    }
    guard let client, client.canConnect else {
      session = nil
      settings = SyncedContentSettingsModel(mode: .localOnly)
      return
    }
    let downloads = DownloadReceiver()
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: syncRoot, attachmentCacheRootURL: cacheRootURL, sourceLibrary: source, syncModeStore: store,
      cloudScope: "private", accountLineage: entry.account,
      accountStateSource: FixedICloudAccountStateSource(state: .available(accountLineage: entry.account)),
      ownerName: CKCurrentUserDefaultName,
      controlTransport: CloudWebCollectionControlTransport(
        client: client, controlID: control, account: entry.account, fixedDescriptor: fixedDescriptor
      ),
      makeRecordTransport: { context in
        CloudWebRecordTransport(client: client, namespace: context.namespace, metadataZone: context.metadataZone)
      },
      makeDescriptor: { fixedDescriptor ?? CloudCollectionDescriptor.fresh(ownerName: CKCurrentUserDefaultName) },
      reservedZones: [control.zone],
      // `refresh` applies every other result when the transfer ends.
      automaticResultHandler: { result in
        guard result == .contentUpdated else { return }
        Task { @MainActor in downloads.account?.showDownload() }
      }
    )
    let sync = SnipSnapCloudSyncSession(
      synchronize: { try await lifecycle.transferChanges() },
      retry: { try await lifecycle.retrySynchronization() },
      enable: { try await lifecycle.enableICloudSync() },
      activeLibrary: { try await lifecycle.activeLibrary() },
      unreadActiveLibrary: { try await lifecycle.unreadActiveLibrary() },
      activeRecoveryScope: { try await lifecycle.activeRecoveryScope() },
      operationGate: operationGate
    )
    session = sync
    let launch = SnipSnapCloudAppAssembly.settingsStartupState(
      rootURL: syncRoot, startupState: SyncModeActivationManifestReader.iCloudStartupState(atSyncModeRootURL: syncRoot)
    )
    settings = SyncedContentSettingsModel(
      mode: launch.mode, initialState: launch.state,
      issueMapper: Self.issue(for:), enableAction: { try await sync.enableICloudSync() }
    )
    settings.setEnableCompletionAction { [weak self] in
      try await self?.reloadStore()
    }
    attachmentHandler = lifecycle.makeAttachmentHandler(operationGate: operationGate)
    downloads.account = self
  }

  private nonisolated static func issue(for error: any Error) -> SyncedContentSyncIssue {
    webIssue(SnipSnapCloudSyncIssueMapper.issue(for: error))
  }

  // Native authentication failures can be resolved by the system. A web
  // credential that Apple rejects requires an interactive sign-in.
  private nonisolated static func webIssue(_ issue: SyncedContentSyncIssue) -> SyncedContentSyncIssue {
    issue == .checkingAccount ? .signInRequired : issue
  }

  private func reloadStore() async throws {
    guard connected, let session else { return }
    let library = try await session.unreadActiveLibrary()
    let read = try await library.read(.chronological)
    guard connected else { return }
    recoveryScope = read.recoveryScope
    await onReload?(library)
  }

  private func showDownload() {
    let previous = showingDownload
    showingDownload = Task { [weak self] in
      await previous?.value
      await self?.onDownload?()
    }
  }

  /// Nil when this device can't connect the account.
  public var librarySync: (any LibrarySyncing)? { session == nil ? nil : self }

  public func scheduleAfterLocalChange() async { schedule() }

  /// Coalesce local edits without keeping the editor waiting for the network.
  func schedule() {
    guard connected, session != nil, scheduled == nil else { return }
    scheduled = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled, let self else { return }
      self.scheduled = nil
      await self.refresh()
    }
  }

  func disconnect() {
    connected = false
    scheduled?.cancel()
    scheduled = nil
    onReload = nil
    onDownload = nil
  }

  func waitForDisconnect() async {
    await operationGate.close()
    await showingDownload?.value
  }

  public func activeRecoveryScope() async throws -> SnipRecoveryScope? {
    guard connected else { throw LibraryAccountIssue.unavailable }
    guard let session else { return recoveryScope }
    return try await session.activeRecoveryScope()
  }

  public func retry() async {
    await settings.performExplicitSync { await refresh(retry: true) }
  }

  public func resumeAfterReset() async {
    guard connected, settings.state == .failed(.iCloudDataReset) else { return }
    await settings.enableICloudSync()
    if settings.mode == .iCloudSync, settings.state == .ready { await refresh() }
  }

  @discardableResult
  func refresh(retry: Bool = false) async -> Bool {
    guard connected, !Task.isCancelled, let session else { return false }
    if !retry, needsSignIn { return false }
    if case .failed(let issue) = settings.state {
      guard issue != .iCloudDataReset, issue != .iCloudAccountChanged,
            retry || issue.retriesAutomatically else { return false }
    }
    if settings.canEnable {
      await settings.enableICloudSync()
      guard connected, !Task.isCancelled, settings.mode == .iCloudSync, settings.state == .ready else { return false }
    }
    func transfer() async throws -> SnipSnapCloudSyncResult {
      try await (retry ? session.retrySynchronization() : session.synchronize())
    }
    let start = settings.recordSyncStarted()
    do {
      var result = try await transfer()
      guard connected else { return false }
      // A resumed setup can finish the store swap instead of fetching and
      // sending. A web account has no engine to send those edits later.
      if result == .iCloudSyncEnabled {
        guard await result.applyEnableProgress(to: settings, started: start, reload: reloadStore),
              connected, !Task.isCancelled, settings.state == .ready else { return false }
        _ = settings.recordSyncStarted()
        result = try await transfer()
        guard connected else { return false }
      }
      switch result {
      case .syncCompleted:
        settings.recordOutstandingSyncRecovered()
        await onReload?(nil)
        return true
      case .contentUpdated:
        settings.recordSyncCompleted()
        await onReload?(nil)
      case .iCloudSyncEnabled, .iCloudSyncSettingUp:
        await result.applyEnableProgress(to: settings, started: start, reload: reloadStore)
      case .iCloudDataReset, .iCloudAccountChanged, .iCloudSignedOut:
        settings.recordSyncStopped(result.syncStopIssue ?? .iCloudAccountChanged)
        try await reloadStore()
      case .syncIssue(let issue):
        settings.recordSyncFailure(Self.webIssue(issue))
        await onReload?(nil)
      case .noChange, .syncScheduled:
        settings.recordSyncCompleted()
      }
    } catch is CancellationError {
      settings.recordSyncCompleted()
    } catch {
      guard connected else { return false }
      settings.recordSyncFailure(Self.issue(for: error))
      // Fetch commits its batch before the send. An upload error must not
      // leave a remote edit or deletion hidden behind an advanced cursor.
      await onReload?(nil)
    }
    return false
  }
}
