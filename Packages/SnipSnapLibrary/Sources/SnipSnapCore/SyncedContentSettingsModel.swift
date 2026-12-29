import Foundation
import Observation

public enum SyncedContentMode: Equatable, Sendable {
  case localOnly
  case iCloudSync
}

public enum SyncedContentSyncIssue: Codable, Equatable, Sendable {
  case waitingForConnection
  case iCloudUnavailable
  case retryingSoon
  case checkingAccount
  case signInRequired
  case accountRestricted
  case accountTemporarilyUnavailable
  case iCloudStorageFull
  case updateRequired
  case accessDenied
  case someChangesPending
  case attachmentMissing
  case attachmentUnavailable
  case attachmentStorageUnavailable
  case setupBlocked(String)
  case iCloudDataReset
  case iCloudAccountChanged
  case appDataIssue

  fileprivate var statusTitle: String {
    switch self {
    case .waitingForConnection:
      String(localized: "Waiting for connection", bundle: .main)
    case .iCloudUnavailable:
      String(localized: "iCloud unavailable", bundle: .main)
    case .retryingSoon:
      String(localized: "Sync paused", bundle: .main)
    case .checkingAccount:
      String(localized: "Checking iCloud…", bundle: .main)
    case .signInRequired:
      String(localized: "Sign in to iCloud", bundle: .main)
    case .accountRestricted:
      String(localized: "iCloud restricted", bundle: .main)
    case .accountTemporarilyUnavailable:
      String(localized: "Sync paused", bundle: .main)
    case .iCloudStorageFull:
      String(localized: "iCloud storage full", bundle: .main)
    case .updateRequired:
      String(localized: "Update Snip Snap", bundle: .main)
    case .accessDenied:
      String(localized: "Can’t access iCloud", bundle: .main)
    case .someChangesPending:
      String(localized: "Some changes haven’t synced", bundle: .main)
    case .attachmentMissing:
      String(localized: "Couldn’t sync an attachment", bundle: .main)
    case .attachmentUnavailable:
      String(localized: "Attachment unavailable", bundle: .main)
    case .attachmentStorageUnavailable:
      String(localized: "Couldn’t save an attachment", bundle: .main)
    case .setupBlocked:
      String(localized: "Couldn’t set up sync", bundle: .main)
    case .iCloudDataReset:
      String(localized: "Sync turned off", bundle: .main)
    case .iCloudAccountChanged:
      String(localized: "iCloud account changed", bundle: .main)
    case .appDataIssue:
      String(localized: "Couldn’t sync", bundle: .main)
    }
  }

  fileprivate func detail(mode: SyncedContentMode) -> String {
    return switch self {
    case .waitingForConnection:
      mode == .localOnly
        ? String(localized: "Connect to the internet to finish setup.", bundle: .main)
        : String(localized: "Your changes will sync when you’re back online.", bundle: .main)
    case .iCloudUnavailable:
      mode == .localOnly
        ? String(localized: "iCloud isn’t available right now. Setup will try again.", bundle: .main)
        : String(localized: "iCloud isn’t available right now. Sync will try again.", bundle: .main)
    case .retryingSoon:
      String(localized: "Sync will resume when iCloud is ready.", bundle: .main)
    case .checkingAccount:
      String(localized: "Can’t check your iCloud account right now. Sync will try again.", bundle: .main)
    case .signInRequired:
      String(localized: "Sign in to iCloud in your device settings to sync your snips.", bundle: .main)
    case .accountRestricted:
      String(localized: "Check your device’s iCloud restrictions or ask your administrator.", bundle: .main)
    case .accountTemporarilyUnavailable:
      String(localized: "Sync will resume when your iCloud account is available.", bundle: .main)
    case .iCloudStorageFull:
      String(localized: "Free up iCloud storage, then retry sync.", bundle: .main)
    case .updateRequired:
      String(localized: "Update Snip Snap to keep syncing.", bundle: .main)
    case .accessDenied:
      String(localized: "Check your device’s iCloud permissions for Snip Snap.", bundle: .main)
    case .someChangesPending:
      String(localized: "Sync will retry the remaining changes.", bundle: .main)
    case .attachmentMissing:
      String(localized: "Can’t read an attachment. Retry sync. If it still fails, contact support.", bundle: .main)
    case .attachmentUnavailable:
      String(localized: "iCloud can’t provide this attachment yet. Sync will try again.", bundle: .main)
    case .attachmentStorageUnavailable:
      String(localized: "Retry sync. If it still fails, contact support.", bundle: .main)
    case .setupBlocked(let message):
      String(localized: "\(message) Remove or replace these attachments, then retry sync.", bundle: .main)
    case .iCloudDataReset:
      String(localized: "iCloud reset Snip Snap’s synced data. Sync is off, and your library is kept on this device.", bundle: .main)
    case .iCloudAccountChanged:
      String(localized: "The Apple Account changed. Sync is off and your snips are kept on this device.", bundle: .main)
    case .appDataIssue:
      String(localized: "Retry sync. If it still fails, update Snip Snap or contact support.", bundle: .main)
    }
  }

  package var canRetry: Bool {
    switch self {
    case .signInRequired, .accountRestricted, .updateRequired, .accessDenied,
         .iCloudDataReset, .iCloudAccountChanged:
      false
    default:
      true
    }
  }

  package var retriesAutomatically: Bool {
    switch self {
    case .waitingForConnection, .iCloudUnavailable, .retryingSoon, .checkingAccount,
         .accountTemporarilyUnavailable, .someChangesPending, .attachmentUnavailable:
      true
    default:
      false
    }
  }

  public var diagnosticCode: String {
    switch self {
    case .waitingForConnection: "sync.waitingForConnection"
    case .iCloudUnavailable: "sync.iCloudUnavailable"
    case .retryingSoon: "sync.retryingSoon"
    case .checkingAccount: "sync.checkingAccount"
    case .signInRequired: "sync.signInRequired"
    case .accountRestricted: "sync.accountRestricted"
    case .accountTemporarilyUnavailable: "sync.accountTemporarilyUnavailable"
    case .iCloudStorageFull: "sync.iCloudStorageFull"
    case .updateRequired: "sync.updateRequired"
    case .accessDenied: "sync.accessDenied"
    case .someChangesPending: "sync.someChangesPending"
    case .attachmentMissing: "sync.attachmentMissing"
    case .attachmentUnavailable: "sync.attachmentUnavailable"
    case .attachmentStorageUnavailable: "sync.attachmentStorageUnavailable"
    case .setupBlocked: "sync.setupBlocked"
    case .iCloudDataReset: "sync.iCloudDataReset"
    case .iCloudAccountChanged: "sync.iCloudAccountChanged"
    case .appDataIssue: "sync.appDataIssue"
    }
  }
}

public enum SyncedContentSettingsState: Equatable, Sendable {
  case ready
  case enabling(SyncedContentSyncIssue? = nil)
  case syncing
  case disabling
  case failed(SyncedContentSyncIssue)
}

public enum SyncedContentEnableOutcome: Equatable, Sendable {
  case enabled
  case settingUp(SyncedContentSyncIssue? = nil)
}

public enum SyncedContentSetupCancellation: Equatable, Sendable {
  case cancelled
  case switched
}

public enum SyncedContentDisableChoice: Equatable, Sendable {
  case refreshThenCopy
  case useCurrentCache
}

/// The Settings session in which a sync request started. A sync stop, an enable, a cancel and
/// a disable each start a new session.
public struct SyncedContentSyncStart: Sendable {
  fileprivate let session: UUID
}

@MainActor
@Observable
public final class SyncedContentSettingsModel {
  public typealias IssueMapper = @Sendable (any Error) -> SyncedContentSyncIssue
  public typealias EnableAction = @Sendable () async throws -> SyncedContentEnableOutcome
  public typealias CancelEnableAction = @Sendable () async throws -> SyncedContentSetupCancellation
  public typealias DisableAction = @Sendable (SyncedContentDisableChoice) async throws -> Void
  public typealias CompletionAction = @MainActor @Sendable () async throws -> Void

  /// What Settings shows. Every transition replaces it whole.
  private struct Status: Equatable {
    var mode: SyncedContentMode
    var state: SyncedContentSettingsState
  }

  private var status: Status
  public var mode: SyncedContentMode { status.mode }
  public var state: SyncedContentSettingsState { status.state }
  /// A sync stop, an enable, a cancel and a disable each start a new session. An operation
  /// started in an earlier session still finishes its work, but its late result can't show.
  @ObservationIgnored private var statusSession = UUID()
  private var isPerformingExplicitSync = false
  private let enableAction: EnableAction?
  private let issueMapper: IssueMapper
  private let cancelEnableAction: CancelEnableAction?
  private let hasFailedPendingEnable: @MainActor () -> Bool
  private let disableAction: DisableAction?
  private let isSyncActive: @MainActor () -> Bool
  private let diagnostics: AppDiagnosticRecorder
  private var enableCompletionAction: CompletionAction?
  private var disableCompletionAction: CompletionAction?
  /// Set once an enable has switched to the iCloud store while Settings still shows local mode.
  /// Sync already runs on that store, so its latest issue waits for the completion that shows it.
  /// Only an explicit retry may replace a failure Settings already shows meanwhile.
  @ObservationIgnored private var hasUnshownSwitch = false
  @ObservationIgnored private var switchSyncIssue: SyncedContentSyncIssue?

  public init(
    mode: SyncedContentMode,
    initialState: SyncedContentSettingsState = .ready,
    issueMapper: @escaping IssueMapper = { _ in .appDataIssue },
    enableAction: EnableAction? = nil,
    cancelEnableAction: CancelEnableAction? = nil,
    hasFailedPendingEnable: @escaping @MainActor () -> Bool = { false },
    disableAction: DisableAction? = nil,
    isSyncActive: @escaping @MainActor () -> Bool = { false },
    diagnostics: AppDiagnosticRecorder = AppDiagnosticRecorder.live
  ) {
    status = Status(mode: mode, state: initialState)
    self.issueMapper = issueMapper
    self.enableAction = enableAction
    self.cancelEnableAction = cancelEnableAction
    self.hasFailedPendingEnable = hasFailedPendingEnable
    self.disableAction = disableAction
    self.isSyncActive = isSyncActive
    self.diagnostics = diagnostics
    switch initialState {
    case .failed(let issue): record(issue, operation: "sync.run")
    case .enabling(let issue?): record(issue, operation: "sync.setup")
    default: break
    }
  }

  public func setEnableCompletionAction(_ action: @escaping CompletionAction) {
    enableCompletionAction = action
  }

  public func setDisableCompletionAction(_ action: @escaping CompletionAction) {
    disableCompletionAction = action
  }

  public var canEnable: Bool {
    guard mode == .localOnly, enableAction != nil else { return false }
    return switch state {
    case .ready, .failed: true
    case .enabling, .syncing, .disabling: false
    }
  }

  public var canCancelEnable: Bool {
    guard mode == .localOnly, cancelEnableAction != nil else { return false }
    switch state {
    case .enabling: return true
    case .failed: return hasFailedPendingEnable()
    default: return false
    }
  }

  public var isSyncRequested: Bool {
    if case .enabling = state { return true }
    return mode == .iCloudSync || canCancelEnable
  }

  public var canEnableClipboardSync: Bool {
    guard mode == .iCloudSync else { return false }
    return switch state {
    case .ready, .syncing, .failed: true
    case .enabling, .disabling: false
    }
  }

  public var canSyncNow: Bool {
    guard mode == .iCloudSync, !isPerformingExplicitSync else { return false }
    return switch state {
    case .ready, .failed: true
    case .enabling, .syncing, .disabling: false
    }
  }

  public var canDisable: Bool {
    guard mode == .iCloudSync, disableAction != nil else { return false }
    return switch state {
    case .ready, .failed: true
    case .enabling, .syncing, .disabling: false
    }
  }

  public var statusTitle: String {
    switch (mode, state) {
    case (_, .failed(let issue)): issue.statusTitle
    case (_, .enabling(let issue?)): issue.statusTitle
    case (.localOnly, .enabling): String(localized: "Setting up sync…", bundle: .main)
    case (.localOnly, _): String(localized: "Sync off", bundle: .main)
    case (_, .ready): String(localized: "Sync on", bundle: .main)
    case (_, .enabling): String(localized: "Setting up sync…", bundle: .main)
    case (_, .syncing): String(localized: "Syncing with iCloud…", bundle: .main)
    case (_, .disabling): String(localized: "Turning off sync…", bundle: .main)
    }
  }

  public var detail: String {
    switch (mode, state) {
    case (_, .failed(let issue)), (_, .enabling(let issue?)):
      issue.detail(mode: mode)
    case (.localOnly, .enabling):
      String(localized: "Getting your snips from iCloud…", bundle: .main)
    case (.iCloudSync, .enabling):
      String(localized: "Finishing sync setup…", bundle: .main)
    case (.iCloudSync, .syncing):
      String(localized: "Checking for changes…", bundle: .main)
    case (.iCloudSync, .disabling):
      String(localized: "Saving a copy on this device. Your iCloud data stays.", bundle: .main)
    case (.localOnly, _):
      String(localized: "Your snips aren’t syncing with iCloud.", bundle: .main)
    case (_, .ready):
      String(localized: "Your snips and attachments sync through iCloud.", bundle: .main)
    }
  }

  public var canRetryFailedSync: Bool {
    guard case .failed(let issue) = state else { return false }
    return issue.canRetry
  }

  public func enableICloudSync() async {
    guard canEnable, let enableAction else { return }
    statusSession = UUID()
    status.state = .enabling()
    let session = statusSession
    do {
      switch try await enableAction() {
      case .enabled:
        try await completeSwitch(reload: { try await enableCompletionAction?() }) {
          session == statusSession
        }
      case .settingUp(let issue):
        guard session == statusSession else { return }
        if let issue { record(issue, operation: "sync.setup") }
        status = Status(mode: .localOnly, state: .enabling(issue))
      }
    } catch {
      diagnostics.record(.failure(
        operation: "sync.enable",
        error: error,
        visibility: .user
      ))
      guard session == statusSession else { return }
      status.state = .failed(issueMapper(error))
    }
  }

  public func disableICloudSync(_ choice: SyncedContentDisableChoice) async {
    guard canDisable, let disableAction else { return }
    // New sessions before and after the disable, so an enable that finishes after it, even one
    // whose sync started during it, can't switch back to iCloud.
    statusSession = UUID()
    status.state = .disabling
    let session = statusSession
    do {
      try await disableAction(choice)
      try await disableCompletionAction?()
      guard session == statusSession else { return }
      statusSession = UUID()
      status = Status(mode: .localOnly, state: .ready)
    } catch {
      diagnostics.record(.failure(
        operation: "sync.disable",
        error: error,
        visibility: .user
      ))
      guard session == statusSession else { return }
      status.state = .failed(issueMapper(error))
    }
  }

  public func cancelICloudSyncSetup() async {
    guard canCancelEnable, let cancelEnableAction else { return }
    statusSession = UUID()
    let session = statusSession
    do {
      switch try await cancelEnableAction() {
      case .cancelled:
        guard session == statusSession else { return }
        status = Status(mode: .localOnly, state: .ready)
      case .switched:
        try await completeSwitch(reload: { try await enableCompletionAction?() }) {
          session == statusSession
        }
      }
    } catch {
      diagnostics.record(.failure(
        operation: "sync.cancel_setup",
        error: error,
        visibility: .user
      ))
      guard session == statusSession else { return }
      status.state = .failed(issueMapper(error))
    }
  }

  /// Shares admission across user retry controls without clearing an outstanding issue.
  public func performExplicitSync(_ action: @MainActor () async -> Void) async {
    guard !isPerformingExplicitSync else { return }
    isPerformingExplicitSync = true
    defer { isPerformingExplicitSync = false }
    await action()
  }

  public func recordSyncStarted() -> SyncedContentSyncStart {
    let start = SyncedContentSyncStart(session: statusSession)
    guard mode == .iCloudSync, state == .ready else { return start }
    status.state = .syncing
    return start
  }

  /// Records that a normal sync request finished.
  public func recordSyncCompleted() {
    guard mode == .iCloudSync, state == .syncing else { return }
    status.state = .ready
  }

  /// Records that the sync engine reports no work or failures remain.
  public func recordOutstandingSyncRecovered() {
    if hasUnshownSwitch { switchSyncIssue = nil }
    guard mode == .iCloudSync else { return }
    switch state {
    case .syncing, .failed:
      status.state = .ready
    default:
      break
    }
  }

  public func recordSyncFailure(_ issue: SyncedContentSyncIssue) {
    if hasUnshownSwitch {
      if issue != switchSyncIssue { record(issue, operation: "sync.run") }
      switchSyncIssue = issue
      // A failure Settings already shows, such as a failed reload, gives way to a retry's new one.
      if case .failed(let shown) = state, isPerformingExplicitSync, shown != issue {
        status.state = .failed(issue)
      }
      return
    }
    switch (mode, state) {
    case (.iCloudSync, .failed(let existing)) where existing == issue:
      break
    case (.iCloudSync, .ready), (.iCloudSync, .syncing), (.iCloudSync, .failed):
      record(issue, operation: "sync.run")
      status.state = .failed(issue)
    case (.localOnly, .enabling(let existing)) where existing == issue:
      break
    case (.localOnly, .enabling) where issue.retriesAutomatically:
      record(issue, operation: "sync.setup")
      status.state = .enabling(issue)
    case (.localOnly, .enabling):
      record(issue, operation: "sync.setup")
      status.state = .failed(issue)
    case (.localOnly, .failed(let previous)) where isPerformingExplicitSync && previous != issue:
      record(issue, operation: "sync.setup")
      status.state = .failed(issue)
    default:
      break
    }
  }

  public func recordSyncStopped(_ issue: SyncedContentSyncIssue) {
    statusSession = UUID()
    forgetUnshownSwitch()
    if mode == .localOnly, state == .failed(issue) { return }
    record(issue, operation: "sync.stop")
    status = Status(mode: .localOnly, state: .failed(issue))
  }

  public func recordEnableSettingUp(_ issue: SyncedContentSyncIssue? = nil) {
    if mode == .localOnly, state == .enabling(issue) { return }
    if let issue { record(issue, operation: "sync.setup") }
    status = Status(mode: .localOnly, state: .enabling(issue))
  }

  package func acceptsEnableCompletion(started: SyncedContentSyncStart) -> Bool {
    guard started.session == statusSession else { return false }
    switch state {
    case .ready, .enabling, .syncing, .failed: return true
    case .disabling: return false
    }
  }

  /// Reloads the library for an enable that switched to the iCloud store, then shows iCloud.
  /// Returns false when `started` belongs to an earlier session, a disable is running, or the
  /// reload fails. A failed reload shows as this sync's failure.
  package func completeEnable(
    started: SyncedContentSyncStart,
    reload: @MainActor () async throws -> Void
  ) async -> Bool {
    do {
      return try await completeSwitch(reload: reload) { acceptsEnableCompletion(started: started) }
    } catch {
      diagnostics.record(.failure(operation: "sync.enable", error: error, visibility: .user))
      guard acceptsEnableCompletion(started: started) else { return false }
      status.state = .failed(issueMapper(error))
      return false
    }
  }

  /// At launch, an activation file that can't be read looks like sync is off. Once the library
  /// opens, this shows the sync it uses and keeps any issue. A change in progress sets its own status.
  public func showActiveSync() {
    guard mode == .localOnly, !hasUnshownSwitch, isSyncActive() else { return }
    switch state {
    case .ready, .failed: status.mode = .iCloudSync
    case .enabling, .syncing, .disabling: break
    }
  }

  public func recordEnableCompleted() {
    defer { forgetUnshownSwitch() }
    // A failure already shown for the iCloud store stays until sync reports settled work.
    if mode == .iCloudSync, case .failed = state { return }
    status = Status(mode: .iCloudSync, state: switchSyncIssue.map { .failed($0) } ?? .ready)
  }

  @discardableResult
  private func completeSwitch(
    reload: @MainActor () async throws -> Void,
    accepts: () -> Bool
  ) async throws -> Bool {
    if mode == .localOnly, accepts() { hasUnshownSwitch = true }
    try await reload()
    guard accepts() else { return false }
    recordEnableCompleted()
    return true
  }

  private func forgetUnshownSwitch() {
    hasUnshownSwitch = false
    switchSyncIssue = nil
  }

  private func record(_ issue: SyncedContentSyncIssue, operation: StaticString) {
    diagnostics.record(.failure(
      operation: operation,
      errorCode: issue.diagnosticCode,
      visibility: .user
    ))
  }
}
