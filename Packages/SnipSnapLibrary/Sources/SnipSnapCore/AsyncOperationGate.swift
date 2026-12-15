import Foundation

/// Holds one operation at a time across suspension points, in arrival order.
/// Cancellation removes a waiting caller; an active operation releases on return.
package actor AsyncOperationGate {
  private var occupied = false
  private var waiters: [(UUID, CheckedContinuation<Void, any Error>)] = []
  private var closed = false
  private var draining: [CheckedContinuation<Void, Never>] = []

  package init() {}

  package var waitingCount: Int { waiters.count }

  /// Retire this owner before another session reopens the same store.
  /// An admitted operation may finish its commit. Queued operations cannot start.
  package func close() async {
    closed = true
    for (_, waiter) in waiters { waiter.resume(throwing: CancellationError()) }
    waiters.removeAll()
    if occupied {
      await withCheckedContinuation { draining.append($0) }
    }
  }

  package func withLease<Value: Sendable>(
    _ operation: @Sendable () async throws -> Value
  ) async throws -> Value {
    guard !closed else { throw CancellationError() }
    let id = UUID()
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      if occupied {
        try await withCheckedThrowingContinuation { continuation in
          waiters.append((id, continuation))
        }
      } else {
        occupied = true
      }
    } onCancel: {
      Task { await self.cancelWaiter(id) }
    }
    defer {
      if waiters.isEmpty {
        occupied = false
        for waiter in draining { waiter.resume() }
        draining.removeAll()
      } else {
        waiters.removeFirst().1.resume()
      }
    }
    try Task.checkCancellation()
    guard !closed else { throw CancellationError() }
    return try await operation()
  }

  private func cancelWaiter(_ id: UUID) {
    guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
    waiters.remove(at: index).1.resume(throwing: CancellationError())
  }
}
