import Foundation
@testable import SnipSnapCloud

/// The heap a second, unshared copy of the kept proofs takes.
func benchProofMemory(_ store: CloudFullSyncPersistence) async -> String {
  let proofs = await store.snipMatches
  let before = mstats().bytes_used
  let copy = Dictionary(uniqueKeysWithValues: proofs.map { ($0.key, $0.value) })
  let after = mstats().bytes_used
  return withExtendedLifetime(copy) {
    "proofs=\(copy.count) proof_bytes=\(MemoryLayout<CloudSnipMatchProof>.stride) heap_kb=\((Int(after) - Int(before)) / 1024)"
  }
}
