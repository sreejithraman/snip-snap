import Synchronization

/// Closing a SwiftData container can checkpoint SQLite even after its last read.
enum SnipStoreContainerCleanup {
  private static let pending = Mutex<[any AnyObject & Sendable]>([])

  static func release<Resource: AnyObject & Sendable>(_ container: inout Resource?) {
    guard container != nil else { return }
    do {
      let activity = try SnipStoreBackgroundActivity.begin()
      defer { activity?.finish() }
      try activity?.check()
      container = nil
    } catch {
      // An idle connection can wait; starting a checkpoint without time cannot.
      if let container { pending.withLock { $0.append(container) } }
      container = nil
    }
  }

  /// Closes a store's reader before its container, in one protected step.
  static func release<Reader: AnyObject & Sendable, Container: AnyObject & Sendable>(
    _ reader: inout Reader?, then container: inout Container?
  ) {
    guard reader != nil else { return release(&container) }
    var pair: StorePair? = StorePair(first: reader, second: container)
    reader = nil
    container = nil
    release(&pair)
  }

  private final class StorePair: @unchecked Sendable {
    private var first: (any AnyObject & Sendable)?
    private var second: (any AnyObject & Sendable)?

    init(first: (any AnyObject & Sendable)?, second: (any AnyObject & Sendable)?) {
      self.first = first
      self.second = second
    }

    deinit {
      first = nil
      second = nil
    }
  }

  static func drain(while activity: SnipStoreBackgroundActivity) {
    while true {
      var container = pending.withLock { $0.popLast() }
      guard container != nil else { return }
      do {
        try activity.check()
      } catch {
        if let container { pending.withLock { $0.append(container) } }
        return
      }
      // Release outside the queue mutex and before ending execution protection.
      container = nil
    }
  }
}
