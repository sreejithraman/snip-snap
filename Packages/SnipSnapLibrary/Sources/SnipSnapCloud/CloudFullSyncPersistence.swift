import Foundation
import SnipSnapCore
import SnipSnapPersistence

package enum CloudFullSyncStatus: Sendable {
  case pending
  case settled
  case issue(SyncedContentSyncIssue)
  case purged
}

package protocol CloudFullSyncStore: Sendable {
  func loadEngineState() async throws -> CloudEngineStateEnvelope?
  func saveEngineState(_ state: CloudEngineStateEnvelope) async throws
  func clearEngineState() async throws
  /// Reset app-owned evidence before starting a new tokenless engine attempt.
  func prepareInitialFetch() async throws
  func stagedBatches() async throws -> [CloudFullBatchCommit]
  func stage(_ batch: CloudSyncBatch, outbound: CloudOutboundBatch?) async throws
  func applyStaged(_ id: UUID) async throws
  func pendingChanges() async throws -> CloudOutboundBatch
  func outboundAdmission() async throws -> CloudRecordOutboundAdmission
  func syncStatus() async throws -> CloudFullSyncStatus
  func destructiveResetSignal() async throws -> CloudZoneDeletionReason?
  func prepareManualRetry() async throws -> Bool
}

package extension CloudFullSyncStore {
  func outboundAdmission() async throws -> CloudRecordOutboundAdmission {
    CloudRecordOutboundAdmission(blocksAll: try await destructiveResetSignal() != nil)
  }
}

package struct CloudFullSyncOutcome: Sendable {
  package let issue: SyncedContentSyncIssue?
  package let blocksOutbound: Bool
  package let result: SnipSnapCloudSyncResult
  package let settled: Bool
}

/// Owns commit order, checkpoint durability, and the outcome of each request.
package actor CloudFullSyncCoordinator {
  private struct RunState {
    var fetched = false
    var fetchDeferred = false
    var processedEvents = false
    var fetchIssue: SyncedContentSyncIssue?
    var sendIssue: SyncedContentSyncIssue?
    var blocksOutbound = false
    var resetEngine = false

    var issue: SyncedContentSyncIssue? {
      CloudSyncIssueError.preferredIssue(from: [fetchIssue, sendIssue].compactMap { $0 })
    }
  }

  /// Whether this coordinator's engine runs, and whether that engine, or the next one,
  /// must finish the first fetch before sending. A run's own refetch after an expired
  /// token stays in `RunState`: it outlives the restart inside its run and ends with it.
  private enum EngineSession {
    case stopped(requiresInitialFetch: Bool)
    case running(requiresInitialFetch: Bool)

    var isRunning: Bool {
      if case .running = self { true } else { false }
    }

    var requiresInitialFetch: Bool {
      switch self {
      case .stopped(let required), .running(let required): required
      }
    }

    /// Try Again, an expired token, or an unreadable outbound plan dropped the engine.
    mutating func reset() {
      self = .stopped(requiresInitialFetch: true)
    }

    /// A stored engine state or checkpoint says whether the first fetch is done.
    mutating func adoptStoredState(requiresInitialFetch: Bool) {
      self = isRunning
        ? .running(requiresInitialFetch: requiresInitialFetch)
        : .stopped(requiresInitialFetch: requiresInitialFetch)
    }

    mutating func start() {
      self = .running(requiresInitialFetch: requiresInitialFetch)
    }

    mutating func startEmpty() {
      self = .running(requiresInitialFetch: true)
    }

    /// A committed fetch batch ended the first fetch.
    mutating func completeInitialFetch() {
      adoptStoredState(requiresInitialFetch: false)
    }
  }

  private let store: any CloudFullSyncStore
  private let transport: any CloudRecordTransport
  private let fetchScope: CloudFetchScope
  private let accountChanged: (@Sendable () async throws -> Void)?
  private let reportResult: @Sendable (SnipSnapCloudSyncResult) async throws -> Void
  private let diagnostics: AppDiagnosticRecorder
  private let operationGate = AsyncOperationGate()
  private var session = EngineSession.stopped(requiresInitialFetch: true)

  package init(
    store: any CloudFullSyncStore,
    transport: any CloudRecordTransport,
    fetchScope: CloudFetchScope = .all,
    diagnostics: AppDiagnosticRecorder = AppDiagnosticRecorder.live,
    accountChanged: (@Sendable () async throws -> Void)? = nil,
    reportResult: @escaping @Sendable (SnipSnapCloudSyncResult) async throws -> Void = { _ in }
  ) {
    self.store = store
    self.transport = transport
    self.fetchScope = fetchScope
    self.diagnostics = diagnostics
    self.accountChanged = accountChanged
    self.reportResult = reportResult
  }

  @discardableResult
  package func fetchRemote(
    beforeApply: @escaping @Sendable () async throws -> Void = {}
  ) async throws -> CloudFullSyncOutcome {
    try await run(fetch: true, send: false, drainOutbound: false, inspectSettlement: false,
      beforeApply: beforeApply, beforeSend: { _ in })
  }

  @discardableResult
  package func sendPendingUntilSettled(
    beforeApply: @escaping @Sendable () async throws -> Void = {},
    beforeSend: @escaping @Sendable (CloudOutboundBatch) async throws -> Void = { _ in }
  ) async throws -> CloudFullSyncOutcome {
    try await run(fetch: false, send: true, drainOutbound: true, inspectSettlement: true,
      beforeApply: beforeApply, beforeSend: beforeSend)
  }

  @discardableResult
  package func prepareAutomaticSync(
    beforeApply: @escaping @Sendable () async throws -> Void = {},
    beforeStateSave: @escaping @Sendable () async throws -> Void = {}
  ) async throws -> CloudFullSyncOutcome {
    guard transport is any CloudAutomaticSyncScheduling else {
      return try await run(fetch: true, send: true, drainOutbound: false,
        inspectSettlement: false, beforeApply: beforeApply,
        beforeSend: { _ in try await beforeApply() })
    }
    return try await automaticWork(beforeApply: beforeApply, beforeStateSave: beforeStateSave,
      schedulingRequest: true)
  }

  @discardableResult
  package func processAutomaticChanges(
    beforeApply: @escaping @Sendable () async throws -> Void = {},
    beforeStateSave: @escaping @Sendable () async throws -> Void = {}
  ) async throws -> CloudFullSyncOutcome {
    try await automaticWork(beforeApply: beforeApply, beforeStateSave: beforeStateSave,
      schedulingRequest: false)
  }

  package func prepareManualRetry(
    beforeApply: @escaping @Sendable () async throws -> Void = {},
    beforeStateSave: @escaping @Sendable () async throws -> Void = {}
  ) async throws {
    try await operationGate.withLease {
      try await self.prepareManualRetrySerially(beforeApply: beforeApply, beforeStateSave: beforeStateSave)
    }
  }

  private func prepareManualRetrySerially(
    beforeApply: @escaping @Sendable () async throws -> Void,
    beforeStateSave: @escaping @Sendable () async throws -> Void
  ) async throws {
    try await transport.finishCurrentSyncCycle()
    try await recoverStaged(beforeApply: beforeApply)
    var state = RunState()
    try await drainEvents(state: &state, beforeApply: beforeApply, beforeStateSave: beforeStateSave)
    try await beforeApply()
    if try await store.prepareManualRetry() {
      // A failed record may not change again. Drop its token so Try Again fetches it.
      try await beforeStateSave()
      try await store.clearEngineState()
      await transport.reset()
      session.reset()
    }
  }

  private func automaticWork(
    beforeApply: @escaping @Sendable () async throws -> Void,
    beforeStateSave: @escaping @Sendable () async throws -> Void,
    schedulingRequest: Bool
  ) async throws -> CloudFullSyncOutcome {
    try await operationGate.withLease {
      try await self.automaticWorkSerially(beforeApply: beforeApply, beforeStateSave: beforeStateSave, schedulingRequest: schedulingRequest)
    }
  }

  private func automaticWorkSerially(
    beforeApply: @escaping @Sendable () async throws -> Void,
    beforeStateSave: @escaping @Sendable () async throws -> Void,
    schedulingRequest: Bool
  ) async throws -> CloudFullSyncOutcome {
    var state = RunState()
    do {
      try await recoverStaged(beforeApply: beforeApply)
      try await drainEvents(state: &state, beforeApply: beforeApply, beforeStateSave: beforeStateSave)
      if !schedulingRequest, !state.processedEvents { return try await outcome(for: state) }
      try await ensureStarted()
      if !state.blocksOutbound, !session.requiresInitialFetch {
        try await schedulePendingChanges(beforeSchedule: beforeStateSave)
      }
      let outcome = try await outcome(for: state)
      try await reportResult(outcome.result)
      return outcome
    } catch {
      try? await reportResult(automaticSyncResult(for: error))
      throw error
    }
  }

  private func run(
    fetch: Bool,
    send: Bool,
    drainOutbound: Bool,
    inspectSettlement: Bool,
    beforeApply: @escaping @Sendable () async throws -> Void,
    beforeSend: @escaping @Sendable (CloudOutboundBatch) async throws -> Void
  ) async throws -> CloudFullSyncOutcome {
    try await operationGate.withLease {
      try await self.runSerially(fetch: fetch, send: send, drainOutbound: drainOutbound,
        inspectSettlement: inspectSettlement, beforeApply: beforeApply, beforeSend: beforeSend)
    }
  }

  private func runSerially(
    fetch: Bool,
    send: Bool,
    drainOutbound: Bool,
    inspectSettlement: Bool,
    beforeApply: @escaping @Sendable () async throws -> Void,
    beforeSend: @escaping @Sendable (CloudOutboundBatch) async throws -> Void
  ) async throws -> CloudFullSyncOutcome {
    var state = RunState()
    try await transport.finishCurrentSyncCycle()
    try await recoverStaged(beforeApply: beforeApply)
    try await drainEvents(state: &state, beforeApply: beforeApply, beforeStateSave: beforeApply)
    try await ensureStarted()
    if fetch || (send && session.requiresInitialFetch) {
      let fetched = try await transport.fetch(scope: fetch ? fetchScope : .all)
      try await applyReturned(.fetched(fetched), outbound: nil, state: &state, beforeApply: beforeApply)
      if state.resetEngine {
        state.resetEngine = false
        try await ensureStarted()
        let retry = try await transport.fetch(scope: .all)
        try await applyReturned(.fetched(retry), outbound: nil, state: &state, beforeApply: beforeApply)
      }
    }
    var sendCount = 0
    var emptySends = 0
    while send, !state.blocksOutbound, !session.requiresInitialFetch {
      let outbound = try await pendingChangesOrResetEngine(beforeSchedule: beforeApply)
      guard !outbound.operations.isEmpty || !outbound.zonesToSave.isEmpty else {
        // The engine can still hold work this plan leaves out, like the delete of a restored snip.
        // An engine that has stopped holds nothing.
        try? await (transport as? any CloudAutomaticSyncScheduling)?.scheduleAutomaticSync(outbound)
        break
      }
      guard sendCount < 16 else { break }
      guard emptySends < 2 else {
        state.sendIssue = .someChangesPending
        break
      }
      try await beforeSend(outbound)
      let sent = try await transport.send(outbound)
      try await applyReturned(.sent(sent), outbound: outbound, state: &state, beforeApply: beforeApply)
      sendCount += 1
      guard drainOutbound else { break }
      guard state.sendIssue == nil else { break }
      guard !sent.hasResults, outbound.operations.contains(where: \.isDelete) else { continue }
      // The deletes wait for a check, or a change arrived first.
      emptySends += 1
      guard emptySends == 1 else { continue }
      let fetched = try await transport.fetch(scope: fetchScope)
      try await applyReturned(.fetched(fetched), outbound: nil, state: &state, beforeApply: beforeApply)
      if state.resetEngine {
        // This fetch runs once per request, so this starts over at most once.
        try await ensureStarted()
        let retry = try await transport.fetch(scope: .all)
        try await applyReturned(.fetched(retry), outbound: nil, state: &state, beforeApply: beforeApply)
      }
      if session.requiresInitialFetch { state.sendIssue = .someChangesPending }
    }
    try await drainEvents(state: &state, beforeApply: beforeApply, beforeStateSave: beforeApply)
    return try await outcome(for: state, includeStoredStatus: false,
      inspectSettlement: inspectSettlement)
  }

  private func ensureStarted() async throws {
    guard !session.isRunning else { return }
    let state: CloudEngineStateEnvelope?
    do {
      state = try await store.loadEngineState()
    } catch CloudTransportError.invalidEngineState {
      try await restartEmptyEngine()
      return
    } catch CloudTransportError.stateNamespaceMismatch {
      try await restartEmptyEngine()
      return
    }
    let requiresInitialFetch = state == nil || state?.requiresInitialFetch == true
    session.adoptStoredState(requiresInitialFetch: requiresInitialFetch)
    if requiresInitialFetch { try await store.prepareInitialFetch() }
    let outbound = requiresInitialFetch ? nil : try await pendingChangesOrResetEngine()
    do {
      let admission = try await store.outboundAdmission()
      try await transport.start(state: requiresInitialFetch ? nil : state, initialOutbound: outbound,
        outboundAdmission: admission)
    } catch CloudTransportError.invalidEngineState {
      try await restartEmptyEngine()
      return
    } catch CloudTransportError.stateNamespaceMismatch {
      try await restartEmptyEngine()
      return
    }
    session.start()
  }

  private func restartEmptyEngine() async throws {
    try await store.clearEngineState()
    try await transport.start(state: nil, initialOutbound: nil,
      outboundAdmission: store.outboundAdmission())
    session.startEmpty()
  }

  private func recoverStaged(beforeApply: @escaping @Sendable () async throws -> Void) async throws {
    let staged = try await store.stagedBatches()
    guard !staged.isEmpty else { return }
    try await beforeApply()
    for batch in staged {
      let observed = diagnosticBatch(in: batch)
      do {
        try await store.applyStaged(batch.batchID)
        if await transport.pendingEvent()?.id == batch.batchID {
          try await transport.confirmApplied(batch.batchID, outboundAdmission: store.outboundAdmission())
        }
      } catch {
        if !CloudSyncDiagnostics.isCancellation(error) {
          diagnostics.record(.failure(operation: diagnosticOperation(for: observed),
            error: error, visibility: .background))
        }
        throw error
      }
      if let observed {
        recordCommittedBatch(observed)
        await reportDownload(in: observed)
      }
    }
    if let state = try await store.loadEngineState() {
      session.adoptStoredState(requiresInitialFetch: state.requiresInitialFetch)
    }
  }

  @discardableResult
  private func drainEvents(
    through lastID: UUID? = nil,
    state: inout RunState,
    beforeApply: @escaping @Sendable () async throws -> Void,
    beforeStateSave: @escaping @Sendable () async throws -> Void
  ) async throws -> Bool {
    while let event = await transport.pendingEvent() {
      switch event {
      case .accountChange:
        if let accountChanged { try await accountChanged() }
        else { try await beforeApply() }
        try await transport.confirmApplied(event.id)
      case .checkpoint(_, let checkpoint):
        try await beforeStateSave()
        try await store.saveEngineState(checkpoint)
        session.adoptStoredState(requiresInitialFetch: checkpoint.requiresInitialFetch)
        try await transport.confirmApplied(event.id)
      case .batch(let pending):
        try await beforeApply()
        try await commit(pending.batch, outbound: pending.outbound, state: &state)
      }
      state.processedEvents = true
      if event.id == lastID { return true }
    }
    return false
  }

  private func applyReturned(
    _ batch: CloudSyncBatch,
    outbound: CloudOutboundBatch?,
    state: inout RunState,
    beforeApply: @escaping @Sendable () async throws -> Void
  ) async throws {
    // Adapters may return a batch directly while queuing earlier checkpoints.
    let committed = try await drainEvents(through: batch.id, state: &state,
      beforeApply: beforeApply, beforeStateSave: beforeApply)
    if !committed {
      try await beforeApply()
      try await commit(batch, outbound: outbound, state: &state)
      state.processedEvents = true
    }
  }

  private func commit(
    _ batch: CloudSyncBatch,
    outbound: CloudOutboundBatch?,
    state: inout RunState
  ) async throws {
    let operation = diagnosticOperation(for: batch)
    do {
      try await store.stage(batch, outbound: outbound)
      try await store.applyStaged(batch.id)
      try await transport.confirmApplied(batch.id, outboundAdmission: store.outboundAdmission())
    } catch {
      if !CloudSyncDiagnostics.isCancellation(error) {
        diagnostics.record(.failure(operation: operation, error: error, visibility: .background))
      }
      throw error
    }
    recordCommittedBatch(batch)
    await reportDownload(in: batch)
    if CloudSyncIssueError.requiresEngineReset(batch) {
      try await store.clearEngineState()
      await transport.reset()
      session.reset()
      state.resetEngine = true
      return
    }
    let issue = CloudSyncIssueError.issue(in: batch)
    switch batch {
    case .fetched(let fetched):
      state.fetched = true
      state.fetchDeferred = fetched.deferredFailure != nil
      // A quiet background failure can't clear an issue this run already found.
      if issue != nil || !state.fetchDeferred { state.fetchIssue = issue }
      if !CloudSyncIssueError.blocksOutbound(in: batch), batch.engineState?.requiresInitialFetch == false {
        session.completeInitialFetch()
      }
    case .sent(let sent):
      if sent.hasResults { state.sendIssue = issue }
    }
    state.blocksOutbound = state.blocksOutbound || CloudSyncIssueError.blocksOutbound(in: batch)
  }

  /// Reports at commit: later events and uploads can be slow, fail, or wait while iOS suspends the app.
  private func reportDownload(in batch: CloudSyncBatch) async {
    guard case .fetched(let fetched) = batch,
      fetched.items.contains(where: { if case .failed = $0 { false } else { true } })
    else { return }
    try? await reportResult(.contentUpdated)
  }

  private func diagnosticBatch(in commit: CloudFullBatchCommit) -> CloudSyncBatch? {
    guard let data = commit.rawBatchData,
      let raw = try? JSONDecoder().decode(CloudFullSyncPersistence.RawStagedBatch.self, from: data),
      raw.storageVersion == 1, raw.batch.id == commit.batchID
    else { return nil }
    return raw.batch
  }

  private func diagnosticOperation(for batch: CloudSyncBatch?) -> StaticString {
    guard let batch else { return "sync.run" }
    return if case .fetched = batch { "sync.fetch" } else { "sync.send" }
  }

  private func recordCommittedBatch(_ batch: CloudSyncBatch) {
    if CloudSyncIssueError.requiresEngineReset(batch) {
      diagnostics.record(.started(operation: "sync.reset", reason: .recoveryBlocked))
      return
    }
    let operation = diagnosticOperation(for: batch)
    let issue = CloudSyncIssueError.issue(in: batch)
    if let issue {
      diagnostics.record(.failure(operation: operation, errorCode: issue.diagnosticCode, visibility: .background))
    } else if case .fetched(let fetched) = batch {
      // The transport already logged a deferred failure.
      if fetched.deferredFailure == nil { diagnostics.record(.succeeded(operation: operation)) }
    } else if case .sent(let sent) = batch, sent.hasResults {
      diagnostics.record(.succeeded(operation: operation))
    }
  }

  private func outcome(
    for state: RunState,
    includeStoredStatus: Bool = true,
    inspectSettlement: Bool = true
  ) async throws -> CloudFullSyncOutcome {
    let currentStatus = if includeStoredStatus || inspectSettlement {
      try await store.syncStatus()
    } else if try await store.destructiveResetSignal() != nil {
      CloudFullSyncStatus.purged
    } else {
      CloudFullSyncStatus.pending
    }
    let requiresInitialFetch = session.requiresInitialFetch
    let stored: CloudFullSyncStatus
    if includeStoredStatus {
      stored = currentStatus
    } else if case .purged = currentStatus {
      stored = .purged
    } else {
      stored = .pending
    }
    let issue: SyncedContentSyncIssue?
    let result: SnipSnapCloudSyncResult
    switch stored {
    case .purged:
      issue = nil
      result = .iCloudDataReset
    case .issue(let storedIssue):
      issue = storedIssue
      result = .syncIssue(storedIssue)
    case .pending, .settled:
      issue = state.issue
      if let issue {
        result = .syncIssue(issue)
      } else if case .settled = stored, !requiresInitialFetch, !state.fetchDeferred {
        result = .syncCompleted
      } else if state.fetched {
        result = .contentUpdated
      } else {
        result = .syncScheduled
      }
    }
    let settled = if case .settled = currentStatus { !requiresInitialFetch } else { false }
    if settled, issue == nil {
      diagnostics.record(.succeeded(operation: "sync.settlement", reason: .settled))
    } else {
      diagnostics.record(.started(operation: "sync.settlement",
        reason: result == .iCloudDataReset || issue != nil ? .recoveryBlocked
          : requiresInitialFetch ? .initialFetch : .pendingWork))
    }
    return CloudFullSyncOutcome(issue: issue,
      blocksOutbound: state.blocksOutbound || requiresInitialFetch || result == .iCloudDataReset,
      result: result,
      settled: settled)
  }

  private func schedulePendingChanges(beforeSchedule: @Sendable () async throws -> Void) async throws {
    guard let scheduler = transport as? any CloudAutomaticSyncScheduling else { return }
    let outbound = try await pendingChangesOrResetEngine(beforeSchedule: beforeSchedule)
    try await beforeSchedule()
    try await scheduler.scheduleAutomaticSync(outbound)
  }

  private func pendingChangesOrResetEngine(
    beforeSchedule: @Sendable () async throws -> Void = {}
  ) async throws -> CloudOutboundBatch {
    do { return try await store.pendingChanges() }
    catch is CloudRecordError {
      try await store.clearEngineState()
      await transport.reset()
      session.reset()
      throw CloudSyncRetryableError.itemFailure
    } catch let error as CloudSyncIssueError {
      // The plan set damaged records aside. A new plan replaces the work a running engine still
      // holds for them.
      if session.isRunning, let scheduler = transport as? any CloudAutomaticSyncScheduling {
        let held = try await store.pendingChanges()
        try await beforeSchedule()
        try await scheduler.scheduleAutomaticSync(held)
      }
      throw error
    }
  }


}

package actor CloudFullSyncPersistence: CloudFullSyncStore {
  package typealias ApplyHook = @Sendable () async throws -> Void

  struct RawStagedBatch: Codable, Equatable, Sendable {
    let storageVersion: Int
    let batch: CloudSyncBatch
    let outbound: CloudOutboundBatch?

    init(batch: CloudSyncBatch, outbound: CloudOutboundBatch?) {
      storageVersion = 1
      self.batch = batch
      self.outbound = outbound
    }
  }

  let library: SwiftDataSnipLibrary
  let namespace: CloudSyncNamespace
  let dataZone: CloudZoneID
  let payloadZone: CloudZoneID?
  let attachmentPolicy: CloudAttachmentCompatibilityPolicy
  let namespaceKey: CloudSyncNamespaceKey
  let now: @Sendable () -> Date
  let afterCommitHook: ApplyHook
  let diagnostics: AppDiagnosticRecorder
  private var observedDestructiveReset: CloudZoneDeletionReason?
  private let activeMutation: SyncModeActiveMutation?
  /// The accepted snips the last plan found unchanged. One store serves one library and account, and
  /// each plan replaces these, so they hold at most one proof per accepted snip.
  var snipMatches: [UUID: CloudSnipMatchProof] = [:]

  package init(
    library: SwiftDataSnipLibrary,
    namespace: CloudSyncNamespace,
    dataZone: CloudZoneID,
    payloadZone: CloudZoneID? = nil,
    activeMutation: SyncModeActiveMutation? = nil,
    attachmentPolicy: CloudAttachmentCompatibilityPolicy = .openSourceDefault,
    now: @escaping @Sendable () -> Date = Date.init,
    diagnostics: AppDiagnosticRecorder = AppDiagnosticRecorder.live,
    afterCommitHook: @escaping ApplyHook = {}
  ) {
    precondition(namespace.zones.contains(dataZone))
    precondition(payloadZone.map(namespace.zones.contains) ?? true)
    self.library = library
    self.namespace = namespace
    self.dataZone = dataZone
    self.payloadZone = payloadZone
    self.activeMutation = activeMutation
    self.attachmentPolicy = attachmentPolicy
    self.now = now
    self.diagnostics = diagnostics
    self.afterCommitHook = afterCommitHook
    namespaceKey = namespace.namespaceKey
  }
}

extension CloudFullSyncPersistence {
  func mutate<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
    if let activeMutation { return try await activeMutation.run(operation) }
    return try await operation()
  }

  /// Reads only. While a corrupt shadow needs recovery, no stored token may resume.
  package func loadEngineState() async throws -> CloudEngineStateEnvelope? {
    if try await needsCorruptShadowRecovery() { return nil }
    let stored = try await library.cloudTextSyncSnapshot(namespaceKey: namespaceKey).engineState
    guard let stored else { return nil }
    let value: CloudEngineStateEnvelope
    do {
      value = try JSONDecoder().decode(CloudEngineStateEnvelope.self, from: stored)
    } catch {
      throw CloudTransportError.invalidEngineState
    }
    guard value.namespace == namespace else { throw CloudTransportError.stateNamespaceMismatch }
    return value
  }

  package func saveEngineState(_ state: CloudEngineStateEnvelope) async throws {
    try await mutate { try await self.saveEngineStateWithinMutation(state) }
  }

  private func saveEngineStateWithinMutation(_ state: CloudEngineStateEnvelope) async throws {
    guard state.namespace == namespace else {
      throw CloudTransportError.stateNamespaceMismatch
    }
    try await library.saveCloudEngineState(
      namespaceKey: namespaceKey,
      envelopeData: JSONEncoder().encode(state),
      startsFullRecordInitialFetch: state.requiresInitialFetch
    )
  }

  package func clearEngineState() async throws {
    try await mutate { try await self.clearEngineStateWithinMutation() }
  }

  /// Recovery starts only with a fresh engine that has no token, never during a fetch.
  package func prepareInitialFetch() async throws {
    try await mutate {
      try await self.prepareCorruptShadowRecovery()
      try await self.clearEngineStateWithinMutation()
    }
  }

  private func clearEngineStateWithinMutation() async throws {
    snipMatches = [:]
    try await library.clearCloudEngineState(namespaceKey: namespaceKey, resetsFullRecordInitialFetch: true)
  }

  package func stagedBatches() async throws -> [CloudFullBatchCommit] {
    try await library.stagedCloudFullBatches(namespaceKey: namespaceKey)
  }

  package func applyStaged(_ id: UUID) async throws {
    try await mutate { try await self.applyStagedWithinMutation(id) }
  }

  private func applyStagedWithinMutation(_ id: UUID) async throws {
    guard let batch = try await stagedBatches().first(where: { $0.batchID == id }) else { return }
    if let rawData = batch.rawBatchData,
      let raw = try? JSONDecoder().decode(RawStagedBatch.self, from: rawData),
      let reason = Self.destructiveResetReason(raw.batch)
    {
      observedDestructiveReset = reason
    }
    do {
      if Self.keepsOldFileDetails(batch) { throw CloudAttachmentStorageError.staleTransition }
      if try await addsAFileToAMissingSnip(batch) { throw CloudFullStorageError.staleLocalEntity }
      try await commitStagedBatch(batch)
      try await clearRecoveredFailure(in: batch)
      try await afterCommitHook()
    } catch let error where (error as? CloudFullStorageError) == .staleLocalEntity
      || (error as? CloudFullStorageError) == .staleAcceptedEntity
      || (error as? CloudFullStorageError) == .invalidEnrollment
      || (error as? CloudAttachmentStorageError) == .staleTransition
      || (error as? CloudAttachmentStorageError) == .missingPublication
    {
      // Local edits, or setting a damaged record aside, can invalidate a staged plan. Recompute once from the raw result;
      // the fresh commit must still validate.
      guard let rawData = batch.rawBatchData else { throw error }
      let raw = try JSONDecoder().decode(RawStagedBatch.self, from: rawData)
      guard raw.storageVersion == 1, raw.batch.id == id else {
        throw CloudFullStorageError.invalidBatchReplay
      }
      let replacement = try await makeCommit(
        raw.batch,
        outbound: raw.outbound,
        rawBatchData: rawData
      )
      try await library.replaceStagedCloudFullBatch(replacement)
      try await commitStagedBatch(replacement)
      try await clearRecoveredFailure(in: replacement)
      try await afterCommitHook()
    }
  }

  /// An earlier version planned a file's refused delete without the file's new details. If the
  /// snip comes back in the same batch, the file needs them, so the batch is planned again.
  private static func keepsOldFileDetails(_ batch: CloudFullBatchCommit) -> Bool {
    batch.rawBatchData != nil
      && batch.attachmentTransitions.contains {
        if case .metadataDeleteConflict = $0 { true } else { false }
      }
      && batch.items.contains {
        if case .upsertSnip = $0.localMutation { $0.localPrecondition == .requireMissing } else { false }
      }
  }

  /// The snip can be deleted here after its new file was planned. A new plan brings it back.
  private func addsAFileToAMissingSnip(_ batch: CloudFullBatchCommit) async throws -> Bool {
    var parents = Set(batch.attachmentTransitions.compactMap { transition -> UUID? in
      if case .remoteMetadataAccepted(let file, _, _, _) = transition { file.snipID } else { nil }
    })
    guard batch.rawBatchData != nil, !parents.isEmpty else { return false }
    for item in batch.items where item.localPrecondition == .requireMissing {
      if case .upsertSnip = item.localMutation { parents.remove(item.accepted.reference.domainID) }
    }
    let local = try await library.checkedSnapshot(sortedBy: .manual)
    return !parents.isSubset(of: local.snips.map(\.id))
  }

  private func clearRecoveredFailure(in batch: CloudFullBatchCommit) async throws {
    guard let rawData = batch.rawBatchData,
      let raw = try? JSONDecoder().decode(RawStagedBatch.self, from: rawData)
    else { return }
    try await resolveCorruptShadowsAfterFetch(raw.batch)
    guard
      CloudSyncIssueError.issue(in: raw.batch) == nil,
      Self.destructiveResetReason(raw.batch) == nil
    else { return }
    switch raw.batch {
    case .fetched(let fetched):
      guard fetched.deferredFailure == nil else { return }
      _ = try await clearRetryableRecoveryEvents(kind: .retryableFetch)
    case .sent(let sent):
      if sent.hasResults { _ = try await clearRetryableRecoveryEvents(kind: .retryableSend) }
    }
  }

  package func syncStatus() async throws -> CloudFullSyncStatus {
    if try await destructiveResetSignal() != nil { return .purged }
    if let issue = try await unresolvedSyncIssue() { return .issue(issue) }
    return try await isSyncSettled() ? .settled : .pending
  }

  package func stage(_ batch: CloudSyncBatch) async throws {
    try await stage(batch, outbound: nil)
  }

  package func stage(
    _ batch: CloudSyncBatch,
    outbound: CloudOutboundBatch?
  ) async throws {
    try await mutate { try await self.stageWithinMutation(batch, outbound: outbound) }
  }

  private func stageWithinMutation(
    _ batch: CloudSyncBatch,
    outbound: CloudOutboundBatch?
  ) async throws {
    do {
      try validateResetScope(batch)
      if let reason = Self.destructiveResetReason(batch) {
        observedDestructiveReset = reason
      }
      let rawData = try Self.rawBatchData(batch, outbound: outbound)
      let commit = try await makeCommit(batch, outbound: outbound, rawBatchData: rawData)
      try await library.stageCloudFullBatch(commit)
    } catch CloudTransportError.invalidRecord {
      if case .sent(let sent) = batch, let outbound {
        try await library.recordCloudFullRecovery(
          Self.malformedSentRecovery(
            sent: sent,
            outbound: outbound,
            namespaceKey: namespaceKey
          )
        )
      }
      throw CloudTransportError.invalidRecord
    }
  }

  private func validateResetScope(_ batch: CloudSyncBatch) throws {
    if let state = batch.engineState, state.namespace != namespace {
      throw CloudTransportError.stateNamespaceMismatch
    }
    let events = switch batch {
    case .fetched(let fetched): fetched.databaseEvents
    case .sent(let sent): sent.databaseEvents
    }
    for event in events {
      if case .zoneDeleted(let zone, let reason) = event,
        reason != .deleted, !namespace.zones.contains(zone)
      {
        throw CloudTransportError.stateNamespaceMismatch
      }
    }
  }

  package func destructiveResetSignal() async throws -> CloudZoneDeletionReason? {
    if let observedDestructiveReset {
      self.observedDestructiveReset = nil
      return observedDestructiveReset
    }
    for recovery in try await library.cloudFullRecoveryEvents(namespaceKey: namespaceKey)
      where recovery.kind == .destructiveReset
    {
      let raw = try JSONDecoder().decode(RawStagedBatch.self, from: recovery.resultData)
      guard raw.storageVersion == 1 else { throw CloudFullStorageError.invalidBatchReplay }
      if let reason = Self.destructiveResetReason(raw.batch) { return reason }
    }
    return nil
  }

  private static func destructiveResetReason(
    _ batch: CloudSyncBatch
  ) -> CloudZoneDeletionReason? {
    let events: [CloudDatabaseEvent] = switch batch {
    case .fetched(let fetched): fetched.databaseEvents
    case .sent(let sent): sent.databaseEvents
    }
    for event in events {
      guard case .zoneDeleted(_, let reason) = event else { continue }
      switch reason {
      case .purged, .encryptedDataReset:
        return reason
      case .deleted:
        continue
      }
    }
    return nil
  }

  static func rawBatchData(
    _ batch: CloudSyncBatch,
    outbound: CloudOutboundBatch?
  ) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(RawStagedBatch(batch: batch, outbound: outbound))
  }

  /// The sync issue a stored recovery event reports, or nil when it records a finished
  /// resolution, such as a snip moved to Inbox because its list was deleted elsewhere.
  static func storedSyncIssue(
    for recovery: CloudFullRecoveryInput
  ) -> SyncedContentSyncIssue? {
    switch recovery.kind {
    case .retryableFetch, .terminalFetch, .retryableSend, .terminalSend:
      guard let raw = try? JSONDecoder().decode(RawStagedBatch.self, from: recovery.resultData),
        raw.storageVersion == 1
      else { return .appDataIssue }
      return CloudSyncIssueError.issue(in: raw.batch)
        ?? (recovery.kind == .retryableFetch || recovery.kind == .retryableSend
          ? .someChangesPending : .appDataIssue)
    case .destructiveReset:
      return .iCloudDataReset
    case .malformedSentBatch:
      return .appDataIssue
    case .modeRecoveredSnip, .modeRecoveredList, .modeDeletedListPlacement, .deletedListPlacement:
      return nil
    }
  }

  /// Encodes the snips each deleted list moved to Inbox in one fetched batch.
  static func deletedListPlacementInput(
    namespaceKey: CloudSyncNamespaceKey, batchID: UUID, moved: [UUID: [UUID]]
  ) throws -> CloudFullRecoveryInput {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let listIDs = moved.keys.sorted { $0.uuidString < $1.uuidString }
    return CloudFullRecoveryInput(
      namespaceKey: namespaceKey.rawValue,
      batchID: batchID,
      kind: .deletedListPlacement,
      outboundData: try encoder.encode(listIDs),
      resultData: try encoder.encode(listIDs.map { id in
        (moved[id] ?? []).sorted { $0.uuidString < $1.uuidString }
      })
    )
  }

  /// Reads both shapes: one list with its snips, written by 0.6.1 betas, or parallel arrays of
  /// lists and their snips, which lets one batch delete several lists.
  static func deletedListPlacements(in recovery: CloudFullRecoveryInput) throws -> [UUID: [UUID]] {
    let decoder = JSONDecoder()
    if let listID = try? decoder.decode(UUID.self, from: recovery.outboundData) {
      return [listID: try decoder.decode([UUID].self, from: recovery.resultData)]
    }
    let listIDs = try decoder.decode([UUID].self, from: recovery.outboundData)
    let snipIDs = try decoder.decode([[UUID]].self, from: recovery.resultData)
    guard listIDs.count == snipIDs.count else { throw CloudTransportError.invalidRecord }
    return Dictionary(zip(listIDs, snipIDs), uniquingKeysWith: { $0 + $1 })
  }

  static func storedSyncIssues(
    for recovery: CloudFullRecoveryInput
  ) -> [SyncedContentSyncIssue]? {
    guard recovery.kind == .terminalFetch || recovery.kind == .terminalSend,
      let raw = try? JSONDecoder().decode(RawStagedBatch.self, from: recovery.resultData),
      raw.storageVersion == 1
    else { return nil }
    let issues = CloudSyncIssueError.issues(in: raw.batch)
    return issues.isEmpty ? nil : issues
  }
}
