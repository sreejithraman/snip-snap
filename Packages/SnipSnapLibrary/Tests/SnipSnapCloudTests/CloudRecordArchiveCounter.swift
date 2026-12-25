import CloudKit
import ObjectiveC
import Synchronization

/// Counts how often `CKRecord`s in one zone are archived and unarchived, by wrapping the
/// coding methods that every keyed archive of a record calls.
enum CloudRecordArchiveCounter {
  struct Counts: Equatable, Sendable {
    var decodes = 0
    var encodes = 0
    var systemFieldEncodes = 0
  }

  private typealias Decode =
    @convention(c) (UnsafeRawPointer, Selector, UnsafeRawPointer) -> UnsafeRawPointer?
  private typealias Encode = @convention(c) (UnsafeRawPointer, Selector, UnsafeRawPointer) -> Void

  private static let countsByZone = Mutex<[String: Counts]>([:])
  private static let installed: Void = {
    wrapDecode()
    wrapEncode("encodeWithCoder:", \.encodes)
    wrapEncode("encodeSystemFieldsWithCoder:", \.systemFieldEncodes)
  }()

  /// Starts a new count for the zone. Use a zone name that no other test uses.
  static func start(zoneName: String) {
    _ = installed
    countsByZone.withLock { $0[zoneName] = Counts() }
  }

  static func counts(zoneName: String) -> Counts {
    countsByZone.withLock { $0[zoneName] ?? Counts() }
  }

  private static func wrapDecode() {
    let selector = NSSelectorFromString("initWithCoder:")
    guard let method = class_getInstanceMethod(CKRecord.self, selector) else {
      preconditionFailure("CKRecord no longer decodes with initWithCoder:")
    }
    let original = unsafeBitCast(method_getImplementation(method), to: Decode.self)
    // Raw pointers keep Swift from retaining or releasing the object that the initializer owns.
    let block: @convention(block) (UnsafeRawPointer, UnsafeRawPointer) -> UnsafeRawPointer? = {
      object, coder in
      guard let record = original(object, selector, coder) else { return nil }
      note(record) { $0.decodes += 1 }
      return record
    }
    method_setImplementation(
      method, imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self)))
  }

  private static func wrapEncode(_ name: String, _ count: WritableKeyPath<Counts, Int> & Sendable) {
    let selector = NSSelectorFromString(name)
    guard let method = class_getInstanceMethod(CKRecord.self, selector) else {
      preconditionFailure("CKRecord no longer encodes with \(name)")
    }
    let original = unsafeBitCast(method_getImplementation(method), to: Encode.self)
    let block: @convention(block) (UnsafeRawPointer, UnsafeRawPointer) -> Void = { object, coder in
      note(object) { $0[keyPath: count] += 1 }
      original(object, selector, coder)
    }
    method_setImplementation(
      method, imp_implementationWithBlock(unsafeBitCast(block, to: AnyObject.self)))
  }

  private static func note(_ record: UnsafeRawPointer, _ change: (inout Counts) -> Void) {
    let zoneName = Unmanaged<CKRecord>.fromOpaque(record).takeUnretainedValue()
      .recordID.zoneID.zoneName
    countsByZone.withLock { counts in
      guard var value = counts[zoneName] else { return }
      change(&value)
      counts[zoneName] = value
    }
  }
}
