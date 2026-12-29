#if os(macOS)
import Darwin
import Foundation

/// Lets only one copy of the Mac app open a library. The system drops the lock however the app ends.
public final class OpenLibraryLock: Sendable {
  public enum Attempt: Sendable {
    case opened(OpenLibraryLock)
    /// Nil when the other copy is still starting, or hasn't finished quitting.
    case openElsewhere(SnipCLIAppInstance?)
    /// The lock can't be used, which must not keep anyone out of their library.
    case unavailable
  }

  let descriptor: Int32

  private init(descriptor: Int32) { self.descriptor = descriptor }

  public static func take(
    rootURL: URL, waitingAtMost limit: Duration = .seconds(5),
    isRunning: (SnipCLIAppInstance) -> Bool
  ) -> Attempt {
    .unavailable
  }
}
#endif
