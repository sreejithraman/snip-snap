import Synchronization

/// Marks when a task's work ends, so a test can wait a bounded time for it.
final class TaskEndMark: Sendable {
  private let ended = Mutex(false)

  func set() {
    ended.withLock { $0 = true }
  }

  /// Returns whether the mark was set within `timeout`.
  func wait(within timeout: Duration) async -> Bool {
    await poll(within: timeout) { ended.withLock { $0 } }
  }
}

/// Checks `condition` until it holds or `timeout` passes, and returns whether it holds.
func poll(within timeout: Duration, until condition: () async -> Bool) async -> Bool {
  let deadline = ContinuousClock.now + timeout
  while !(await condition()), ContinuousClock.now < deadline {
    try? await Task.sleep(for: .milliseconds(5))
  }
  return await condition()
}
