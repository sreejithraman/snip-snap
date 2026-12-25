import Foundation
import SnipSnapCore
import SwiftData

extension SwiftDataSnipLibrary {
  /// One account's accepted records, ordered by kind and ID. The caller holds the store lock.
  func acceptedEntities(
    namespaceKey: String,
    container: ModelContainer
  ) throws -> [CloudAcceptedEntity] {
    let entities: [CloudAcceptedEntity]
    do {
      let current = try reader ?? StoredLibraryReader(container: container)
      reader = current
      entities = try current.acceptedEntities(namespaceKey: namespaceKey)
    } catch SnipLibraryError.invalidStore {
      throw SnipLibraryError.invalidStore
    } catch {
      // SwiftData decides whether the rows are readable. The next read tries a new reader.
      reader = nil
      diagnostics.record(
        .failure(operation: "library.fast_read", error: error, visibility: .background))
      entities = try Self.acceptedEntityObjects(
        namespaceKey: namespaceKey, context: Self.makeContext(container: container))
    }
    return entities.sorted { Self.isOrdered($0.reference, before: $1.reference) }
  }

  static func acceptedEntityObjects(
    namespaceKey: String,
    context: ModelContext
  ) throws -> [CloudAcceptedEntity] {
    SnipStoreUse.observer?(.objectRead)
    return try context.fetch(FetchDescriptor<StoredCloudEntityRecord>())
      .filter { $0.namespaceKey == namespaceKey }
      .map(entity(from:))
  }

  /// Comparing the ID's bytes gives the order of its text, without making the text.
  private static func isOrdered(
    _ lhs: CloudEntityReference,
    before rhs: CloudEntityReference
  ) -> Bool {
    guard lhs.kind == rhs.kind else { return lhs.kind.rawValue < rhs.kind.rawValue }
    return withUnsafeBytes(of: lhs.domainID.uuid) { left in
      withUnsafeBytes(of: rhs.domainID.uuid) { left.lexicographicallyPrecedes($0) }
    }
  }
}
