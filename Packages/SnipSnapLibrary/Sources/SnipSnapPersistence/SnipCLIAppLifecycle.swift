import Foundation
import SnipSnapCore

/// Publishes CLI admission only after the app has checked and adopted its active library.
@MainActor
public final class SnipCLIAppLifecycle {
  public typealias Prepare = @MainActor @Sendable () async -> Void
  public typealias Reconcile = @MainActor @Sendable () async throws -> String
  public typealias ScheduleSync = @MainActor @Sendable () async -> Void

  private struct Handlers {
    let reconcile: Reconcile
    let scheduleSync: ScheduleSync
  }

  private enum Phase {
    case awaitingStart
    /// The app session marker is not written yet, or writing it failed.
    case started(Handlers)
    case inAppSession(Handlers)
    case terminated

    var handlers: Handlers? {
      switch self {
      case .started(let handlers), .inAppSession(let handlers): handlers
      case .awaitingStart, .terminated: nil
      }
    }
  }

  private enum ReadinessCheck {
    case idle
    case running(id: UUID, task: Task<Void, any Error>, rerunRequested: Bool)

    var task: Task<Void, any Error>? {
      guard case .running(_, let task, _) = self else { return nil }
      return task
    }

    /// Asks the running check for another pass and returns the task to join.
    mutating func requestRerun() -> Task<Void, any Error>? {
      guard case .running(let id, let task, _) = self else { return nil }
      self = .running(id: id, task: task, rerunRequested: true)
      return task
    }

    mutating func beginPass(_ id: UUID) {
      guard case .running(id, let task, _) = self else { return }
      self = .running(id: id, task: task, rerunRequested: false)
    }

    func isRerunRequested(_ id: UUID) -> Bool {
      guard case .running(id, _, let rerunRequested) = self else { return false }
      return rerunRequested
    }

    mutating func end(_ id: UUID) {
      guard case .running(id, _, _) = self else { return }
      self = .idle
    }
  }

  private enum SyncScheduling {
    case idle
    case scheduling(id: UUID, task: Task<Void, Never>)

    var task: Task<Void, Never>? {
      guard case .scheduling(_, let task) = self else { return nil }
      return task
    }

    mutating func end(_ id: UUID) {
      guard case .scheduling(id, _) = self else { return }
      self = .idle
    }
  }

  private let store: SnipCLIRequestStore
  private let instance: SnipCLIAppInstance
  private var phase = Phase.awaitingStart
  private var readinessCheck = ReadinessCheck.idle
  private var syncScheduling = SyncScheduling.idle

  private var isTerminated: Bool {
    if case .terminated = phase { true } else { false }
  }

  public init(store: SnipCLIRequestStore, instance: SnipCLIAppInstance) {
    self.store = store
    self.instance = instance
  }

  /// Starts the startup readiness check before returning, so a refresh never precedes it.
  ///
  /// That check begins the app session, then runs `prepare` once unless termination has begun,
  /// then reconciles. A refresh that arrives meanwhile joins it instead of finding the lifecycle
  /// unstarted.
  @discardableResult
  public func start(
    prepare: Prepare? = nil, reconcile: @escaping Reconcile, scheduleSync: @escaping ScheduleSync
  ) -> Task<Void, any Error> {
    guard case .awaitingStart = phase else {
      return Task { throw SnipCLIAppReadinessError.unavailable }
    }
    let handlers = Handlers(reconcile: reconcile, scheduleSync: scheduleSync)
    phase = .started(handlers)
    return beginReadinessCheck(handlers, prepare: prepare)
  }

  public func refresh() async throws {
    guard let handlers = phase.handlers else { throw SnipCLIAppReadinessError.unavailable }
    if let joined = readinessCheck.requestRerun() {
      try await store.suspendActiveScope()
      try await joined.value
      return
    }
    try await beginReadinessCheck(handlers).value
  }

  private func beginReadinessCheck(
    _ handlers: Handlers, prepare: Prepare? = nil
  ) -> Task<Void, any Error> {
    // Read before the task runs: termination may replace the phase first.
    let needsAppSession = if case .started = phase { true } else { false }
    let id = UUID()
    let task = Task { @MainActor [self] in
      defer { readinessCheck.end(id) }
      try Task.checkCancellation()
      guard !isTerminated else { throw SnipCLIAppReadinessError.unavailable }
      // The session clears the previous launch's scope before preparation can wait,
      // and preparation still runs when the session marker write fails.
      let session = needsAppSession ? await beginAppSession() : .success(())
      if let prepare, !isTerminated { await prepare() }
      try session.get()
      while true {
        try Task.checkCancellation()
        guard !isTerminated else { throw SnipCLIAppReadinessError.unavailable }
        readinessCheck.beginPass(id)
        let revision = try await store.beginReadinessCheck()
        let token = try await handlers.reconcile()
        try Task.checkCancellation()
        guard !isTerminated else { throw SnipCLIAppReadinessError.unavailable }
        if readinessCheck.isRerunRequested(id) { continue }
        let published = try await store.publishActiveScopeToken(token, ifUnchangedSince: revision)
        if readinessCheck.isRerunRequested(id) || !published { continue }
        break
      }
      guard !isTerminated, case .idle = syncScheduling else { return }
      let syncID = UUID()
      let syncWork = Task { @MainActor [self] in
        defer { syncScheduling.end(syncID) }
        guard !isTerminated, !Task.isCancelled else { return }
        await handlers.scheduleSync()
      }
      syncScheduling = .scheduling(id: syncID, task: syncWork)
    }
    readinessCheck = .running(id: id, task: task, rerunRequested: false)
    return task
  }

  private func beginAppSession() async -> Result<Void, any Error> {
    do {
      try await store.beginAppSession(instance)
      if case .started(let handlers) = phase { phase = .inAppSession(handlers) }
      return .success(())
    } catch {
      return .failure(error)
    }
  }

  public func beginTermination() {
    phase = .terminated
    readinessCheck.task?.cancel()
    syncScheduling.task?.cancel()
  }

  /// Gives up after `limit`, so a process holding the store lock can't keep the app from quitting. The
  /// markers left behind name an app that is no longer running, and the next launch replaces them.
  public func stop(waitingAtMost limit: Duration = .seconds(2)) async throws {
    beginTermination()
    let store = store
    // The lock wait can't be cancelled, so a task group would wait for it too. The first outcome wins.
    let (outcomes, outcome) = AsyncStream<Result<Void, any Error>>.makeStream()
    Task {
      do { outcome.yield(.success(try await store.endAppSession())) } catch { outcome.yield(.failure(error)) }
    }
    let deadline = Task {
      try await Task.sleep(for: limit)
      outcome.yield(.failure(SnipLibraryError.storeUnavailable))
    }
    defer { deadline.cancel() }
    for await result in outcomes { return try result.get() }
  }
}
