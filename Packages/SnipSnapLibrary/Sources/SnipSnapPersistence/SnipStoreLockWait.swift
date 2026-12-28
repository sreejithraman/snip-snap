import Darwin
import Foundation
import SnipSnapCore
import Synchronization

package struct SnipStoreLockTimeout: Error {}

/// Limits how long to wait for a lock that another process holds.
package struct SnipStoreLockWait: Sendable {
  package let limit: Duration
  private let waitUntilFinished: @Sendable (DispatchSemaphore, Duration) -> Bool

  /// `waitUntilFinished` returns false when the limit passes before the semaphore is signalled.
  package init(
    limit: Duration,
    waitUntilFinished: @escaping @Sendable (DispatchSemaphore, Duration) -> Bool = { finished, limit in
      finished.wait(timeout: .now() + .nanoseconds(Int(limit / .nanoseconds(1)))) == .success
    }
  ) {
    self.limit = limit
    self.waitUntilFinished = waitUntilFinished
  }

  /// `flock` can't be cancelled, so another thread waits in the kernel's queue on a duplicate
  /// descriptor. Closing `descriptor` after a timeout leaves that duplicate as the only owner,
  /// and the thread closes it as soon as the lock arrives, so a late lock is dropped unused.
  func lock(_ descriptor: Int32) throws {
    if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return }
    guard errno == EWOULDBLOCK || errno == EINTR else { throw SnipLibraryError.storeUnavailable }
    let queued = dup(descriptor)
    guard queued >= 0 else { throw SnipLibraryError.storeUnavailable }
    let attempt = Attempt()
    Thread.detachNewThread {
      var result: Int32
      repeat { result = flock(queued, LOCK_EX) } while result != 0 && errno == EINTR
      attempt.isLocked.withLock { $0 = result == 0 }
      close(queued)
      attempt.finished.signal()
    }
    guard waitUntilFinished(attempt.finished, limit) else { throw SnipStoreLockTimeout() }
    guard attempt.isLocked.withLock({ $0 }) else { throw SnipLibraryError.storeUnavailable }
  }

  private final class Attempt: Sendable {
    let isLocked = Mutex(false)
    let finished = DispatchSemaphore(value: 0)
  }
}
