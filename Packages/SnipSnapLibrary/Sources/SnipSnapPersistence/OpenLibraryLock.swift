#if os(macOS)
import Darwin
import Foundation

/// Lets only one copy of the Mac app open a library. The system drops the lock however the app ends.
public final class OpenLibraryLock: Sendable {
  public enum Attempt: Sendable {
    case opened(OpenLibraryLock)
    /// Nil when the other copy is still starting, or hasn't finished quitting.
    case openElsewhere(SnipCLIAppInstance?)
    /// Open in a version that doesn't take the lock.
    case openInOlderVersion(SnipCLIAppInstance)
    /// The lock can't be used, which must not keep anyone out of their library.
    case unavailable
  }

  let descriptor: Int32

  private init(descriptor: Int32) { self.descriptor = descriptor }

  deinit { Darwin.close(descriptor) }

  /// Waits only for a copy that is starting or quitting. `isRunning` tells a copy that is open from
  /// what a crashed one left behind, and finds open copies too old to take the lock.
  public static func take(
    rootURL: URL, waitingAtMost limit: Duration = .seconds(30),
    isRunning: (SnipCLIAppInstance) -> Bool
  ) -> Attempt {
    try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    let descriptor = Darwin.open(
      rootURL.appendingPathComponent("open-library.lock").path,
      O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { return .unavailable }
    let lock = OpenLibraryLock(descriptor: descriptor)
    let deadline = ContinuousClock.now + limit
    while true {
      let isLocked = flock(descriptor, LOCK_EX | LOCK_NB) == 0
      guard isLocked || errno == EWOULDBLOCK || errno == EINTR else { return .unavailable }
      if let instance = SnipCLIRequestStore.lastAppInstance(rootURL: rootURL), isRunning(instance) {
        return isLocked ? .openInOlderVersion(instance) : .openElsewhere(instance)
      }
      if isLocked { return .opened(lock) }
      guard ContinuousClock.now < deadline else { return .openElsewhere(nil) }
      Thread.sleep(forTimeInterval: 0.05)
    }
  }
}
#endif
