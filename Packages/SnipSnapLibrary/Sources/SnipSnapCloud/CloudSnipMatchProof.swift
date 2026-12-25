import CryptoKit
import Foundation
import SnipSnapCore
import SnipSnapPersistence

/// Proof that an accepted record decoded and equaled its local snip.
///
/// It covers all that the decode and `sameSnipFields` read, so an equal proof means the same answer.
struct CloudSnipMatchProof: Equatable, Sendable {
  private let digest: SHA256Digest

  init(accepted: CloudAcceptedEntity, local: CloudSnipMergeFields) {
    var bytes = ProofBytes()
    bytes.add(accepted.shadowData)
    bytes.add(accepted.systemFields)
    bytes.add(local.id)
    bytes.add(local.requestID)
    bytes.add(local.createdAt)
    bytes.add(local.originRaw)
    bytes.add(local.text)
    bytes.add(local.source) { bytes, source in
      bytes.add(source.applicationName)
      bytes.add(source.windowTitle) { $0.add($1) }
      bytes.add(source.url) { $0.add($1) }
      bytes.add(source.agentContext) { bytes, context in
        bytes.add(context.sessionTitle) { $0.add($1) }
        bytes.add(context.branchName) { $0.add($1) }
      }
    }
    bytes.add(local.isDone)
    bytes.add(local.doneAt) { $0.add($1) }
    bytes.add(local.pinnedAt) { $0.add($1) }
    bytes.add(local.placement.listID)
    bytes.add(local.placement.orderKey.data)
    digest = bytes.digest()
  }
}

/// Hashes values so that no two different lists of values give the same bytes.
private struct ProofBytes {
  private var hasher = SHA256()

  func digest() -> SHA256Digest { hasher.finalize() }

  mutating func add(_ value: Data) {
    add(UInt64(value.count))
    hasher.update(data: value)
  }

  mutating func add(_ value: String) {
    add(UInt64(value.utf8.count))
    var value = value
    value.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
  }

  mutating func add(_ value: UUID) {
    withUnsafeBytes(of: value.uuid) { hasher.update(bufferPointer: $0) }
  }

  mutating func add(_ value: Date) { add(value.timeIntervalSinceReferenceDate.bitPattern) }

  mutating func add(_ value: Bool) { add(UInt64(value ? 1 : 0)) }

  mutating func add<Value>(_ value: Value?, _ body: (inout ProofBytes, Value) -> Void) {
    add(value != nil)
    if let value { body(&self, value) }
  }

  private mutating func add(_ value: UInt64) {
    withUnsafeBytes(of: value.littleEndian) { hasher.update(bufferPointer: $0) }
  }
}
