import CoreData
import ObjectiveC
import Synchronization

/// Counts the fetches SwiftData sends to one store, by wrapping the Core Data call that every
/// `ModelContext.fetch` makes.
enum StoreFetchCounter {
  private typealias Fetch = @convention(c) (
    UnsafeRawPointer, Selector, UnsafeRawPointer, UnsafeMutableRawPointer?
  ) -> UnsafeRawPointer?

  private static let countsByStore = Mutex<[URL: Int]>([:])
  private static let installed: Void = {
    let selector = NSSelectorFromString("executeFetchRequest:error:")
    guard let method = class_getInstanceMethod(NSManagedObjectContext.self, selector) else {
      preconditionFailure("NSManagedObjectContext no longer fetches with executeFetchRequest:error:")
    }
    let original = unsafeBitCast(method_getImplementation(method), to: Fetch.self)
    let block: @convention(block) (
      UnsafeRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer?
    ) -> UnsafeRawPointer? = { object, request, error in
      note(object)
      return original(object, selector, request, error)
    }
    method_setImplementation(
      method, imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self)))
  }()

  static func count(_ store: URL, during work: () async throws -> Void) async throws -> Int {
    _ = installed
    let store = store.standardizedFileURL
    countsByStore.withLock { $0[store] = 0 }
    try await work()
    return countsByStore.withLock { $0.removeValue(forKey: store) ?? 0 }
  }

  private static func note(_ object: UnsafeRawPointer) {
    let context = Unmanaged<NSManagedObjectContext>.fromOpaque(object).takeUnretainedValue()
    let stores = context.persistentStoreCoordinator?.persistentStores ?? []
    countsByStore.withLock { counts in
      for url in stores.compactMap(\.url?.standardizedFileURL) where counts[url] != nil {
        counts[url, default: 0] += 1
      }
    }
  }
}
