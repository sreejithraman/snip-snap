#if os(macOS)
import Darwin
import Foundation

/// Lets only one copy of the Mac app open a library. The system drops the lock however the app ends.
public final class OpenLibraryLock: Sendable {
  public enum Attempt: Sendable {
    case locked(OpenLibraryLock)
    case heldByAnotherCopy
    /// The lock can't be used, which must not keep anyone out of their library.
    case unavailable
  }

  let descriptor: Int32

  private init(descriptor: Int32) { self.descriptor = descriptor }

  deinit { Darwin.close(descriptor) }

  public static func attempt(rootURL: URL) -> Attempt {
    try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    let descriptor = Darwin.open(
      rootURL.appendingPathComponent("open-library.lock").path,
      O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { return .unavailable }
    let lock = OpenLibraryLock(descriptor: descriptor)
    var result: Int32
    repeat { result = flock(descriptor, LOCK_EX | LOCK_NB) } while result != 0 && errno == EINTR
    if result == 0 { return .locked(lock) }
    return errno == EWOULDBLOCK ? .heldByAnotherCopy : .unavailable
  }
}
#endif
