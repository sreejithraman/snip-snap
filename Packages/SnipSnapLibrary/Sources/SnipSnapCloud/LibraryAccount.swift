import CloudKit
import Foundation
import Observation
import SnipSnapCore
import SnipSnapPersistence

/// One connected library. All callbacks, including late downloads and sync
/// completions, stay bound to this instance even when another library is shown.
@MainActor @Observable
public final class LibraryAccount: Identifiable {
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
  public private(set) var syncHandler: (any OptionalCloudSyncHandling)?
  @ObservationIgnored public var onReload: (@MainActor @Sendable (SnipSnapCloudActiveLibrary?) async -> Void)?

  let client: CloudWebSession?
  private let session: SnipSnapCloudSyncSession?
  @ObservationIgnored private var scheduled: Task<Void, Never>?
  @ObservationIgnored private var connected = true

  public var needsSignIn: Bool {
    switch settings.state {
    case .failed(.signInRequired), .enabling(.signInRequired),
         .failed(.checkingAccount), .enabling(.checkingAccount): true
    default: false
    }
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
      reservedZones: [control.zone]
    )
    let gate = AsyncOperationGate()
    let sync = SnipSnapCloudSyncSession(
      synchronize: { try await lifecycle.transferChanges() },
      retry: { try await lifecycle.retrySynchronization() },
      enable: { try await lifecycle.enableICloudSync() },
      activeLibrary: { try await lifecycle.activeLibrary() },
      activeRecoveryScope: { try await lifecycle.activeRecoveryScope() },
      operationGate: gate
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
    syncHandler = lifecycle.makeCloudSyncHandler(
      operationGate: gate, syncWhenPossible: { [weak self] in await self?.refresh() },
      retrySyncWhenPossible: { [weak self] in await self?.retry() },
      scheduleSyncAfterLocalChange: { [weak self] in self?.schedule() }
    )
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
    let active = try await session.activeLibrary()
    guard connected else { return }
    recoveryScope = active.recoveryScope
    await onReload?(active)
  }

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
  }

  public func retry() async {
    await settings.performExplicitSync { await refresh(retry: true) }
  }

  public func resumeAfterReset() async {
    guard connected, settings.state == .failed(.iCloudDataReset) else { return }
    await settings.enableICloudSync()
  }

  func refresh(retry: Bool = false) async {
    guard connected, !Task.isCancelled, let session else { return }
    if !retry, needsSignIn { return }
    if case .failed(let issue) = settings.state {
      guard issue != .iCloudDataReset, issue != .iCloudAccountChanged,
            retry || issue.retriesAutomatically else { return }
    }
    if settings.canEnable {
      await settings.enableICloudSync()
      return
    }
    let start = settings.recordSyncStarted()
    do {
      let result = try await (retry ? session.retrySynchronization() : session.synchronize())
      guard connected else { return }
      switch result {
      case .syncCompleted, .contentUpdated:
        await onReload?(nil)
        settings.recordOutstandingSyncRecovered()
      case .iCloudSyncEnabled, .iCloudSyncSettingUp:
        await result.applyEnableProgress(to: settings, started: start, reload: reloadStore)
      case .iCloudDataReset, .iCloudAccountChanged, .iCloudSignedOut:
        settings.recordSyncStopped(result.syncStopIssue ?? .iCloudAccountChanged)
        try await reloadStore()
      case .syncIssue(let issue):
        settings.recordSyncFailure(Self.webIssue(issue))
      case .noChange, .syncScheduled:
        settings.recordSyncCompleted()
      }
    } catch is CancellationError {
      settings.recordSyncCompleted()
    } catch {
      guard connected else { return }
      settings.recordSyncFailure(Self.issue(for: error))
    }
  }
}
