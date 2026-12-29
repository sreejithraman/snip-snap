import CoreData
import Foundation
import SnipSnapCore
import SwiftData

/// Damage that makes a store's rows unsafe to match by ID, or to read at all.
enum StoredRowDamage {
  /// SwiftData crashes when it reads a missing UUID.
  case missingID
  /// Reads leave out a row whose required text is missing, so a snip, list or file looks deleted.
  case missingItem
  /// Another required value is missing. Every snip, list and file can still be read.
  case missingValue
  case repeatedID
}

extension StoredLibraryReader {
  /// Checks every table for missing required values and repeated keys. The caller holds the store
  /// lock.
  func rowDamage() throws -> StoredRowDamage? {
    try read { context in
      let entities = Self.model?.entities ?? []
      let incomplete = try entities.filter {
        try Self.hasRow($0, missingAnyOf: Self.requiredValues(of: $0), in: context)
      }
      if !incomplete.isEmpty {
        if try incomplete.contains(where: {
          try Self.hasRow($0, missingAnyOf: Self.requiredValues(of: $0, type: .UUIDAttributeType), in: context)
        }) { return .missingID }
        let items = Set([
          Schema.entityName(for: StoredSnipRecord.self), Schema.entityName(for: StoredListRecord.self),
          Schema.entityName(for: StoredAttachmentRecord.self),
          Schema.entityName(for: StoredSnipAttachmentReference.self),
        ])
        let missesItem = try incomplete.contains {
          try items.contains($0.name ?? "")
            && Self.hasRow($0, missingAnyOf: Self.requiredValues(of: $0, type: .stringAttributeType), in: context)
        }
        return missesItem ? .missingItem : .missingValue
      }
      // Identical failed fetches and reviews are safe to repeat, and sync clears every copy.
      let events = Schema.entityName(for: StoredCloudRecoveryEvent.self)
      for entity in entities where entity.name != events {
        for key in Self.uniqueKeys(of: entity) where try Self.repeats(key, of: entity, in: context) {
          return .repeatedID
        }
      }
      return nil
    }
  }

  static func uniqueKeys(of entity: NSEntityDescription) -> [String] {
    entity.uniquenessConstraints.flatMap { $0 }.compactMap {
      ($0 as? NSAttributeDescription)?.name ?? $0 as? String
    }
  }

  static func requiredValues(
    of entity: NSEntityDescription, type: NSAttributeType? = nil
  ) -> Set<String> {
    Set(entity.attributesByName.values.filter {
      !$0.isOptional && !$0.isTransient && (type == nil || $0.attributeType == type)
    }.map(\.name))
  }

  private static func hasRow(
    _ entity: NSEntityDescription, missingAnyOf keys: Set<String>, in context: NSManagedObjectContext
  ) throws -> Bool {
    guard !keys.isEmpty else { return false }
    let request = try keyRequest(entity)
    request.predicate = NSCompoundPredicate(
      orPredicateWithSubpredicates: keys.sorted().map { NSPredicate(format: "%K == nil", $0) })
    // A fetch of the rows leaves out the ones this looks for, so only count them.
    request.resultType = .countResultType
    let count = try context.count(for: request)
    // Core Data returns this, and throws nothing, when the query fails.
    guard count != NSNotFound else { throw UnreadableRow() }
    return count > 0
  }

  private static func repeats(
    _ key: String, of entity: NSEntityDescription, in context: NSManagedObjectContext
  ) throws -> Bool {
    let count = NSExpressionDescription()
    count.name = "rowCount"
    count.expression = NSExpression(forFunction: "count:", arguments: [NSExpression(forKeyPath: key)])
    count.expressionResultType = .integer64AttributeType
    let request = try keyRequest(entity)
    request.propertiesToFetch = [key, count]
    request.propertiesToGroupBy = [key]
    request.havingPredicate = NSPredicate(format: "%@ > 1", NSExpression(forVariable: "rowCount"))
    return try !context.fetch(request).isEmpty
  }

  private static func keyRequest(_ entity: NSEntityDescription) throws -> NSFetchRequest<NSDictionary> {
    guard let name = entity.name else { throw UnreadableRow() }
    let request = NSFetchRequest<NSDictionary>(entityName: name)
    request.resultType = .dictionaryResultType
    request.includesPendingChanges = false
    request.fetchLimit = 1
    return request
  }
}

extension SwiftDataSnipLibrary {
  /// A context for a sync change. A store with a missing or repeated ID in any table is refused
  /// before the change reads a row or touches a file. The caller holds the store lock.
  func syncContext(container: ModelContainer) throws -> ModelContext {
    guard rowDamage(container: container) == nil else { throw SnipLibraryError.invalidStore }
    return Self.makeContext(container: container)
  }

  /// A context for changing the library. Repeated rows in the sync tables can't harm that, so it
  /// still works. The caller holds the store lock.
  func libraryContext(container: ModelContainer) throws -> ModelContext {
    guard rowDamage(container: container) != .missingID else { throw SnipLibraryError.invalidStore }
    return Self.makeContext(container: container)
  }

  /// A context for copying the library elsewhere, such as when turning sync on or off. An item that
  /// reads leave out would be lost, so such a store is refused. Other damage in the sync tables is
  /// not. The caller holds the store lock.
  func copyContext(container: ModelContainer) throws -> (context: ModelContext, damage: StoredRowDamage?) {
    let damage = rowDamage(container: container)
    switch damage {
    case .missingID, .missingItem: throw SnipLibraryError.invalidStore
    case .missingValue, .repeatedID, nil: return (Self.makeContext(container: container), damage)
    }
  }

  /// Saves, and keeps a checked store counted as checked. The caller holds the store lock.
  func save(_ context: ModelContext) throws {
    let wasChecked = reuse?.cache.hasIntactRows(at: reuse?.revision()) == true
    try context.save()
    if wasChecked { reuse?.cache.keepIntactRows(at: reuse?.revision()) }
  }

  private func rowDamage(container: ModelContainer) -> StoredRowDamage? {
    let revision = reuse?.revision()
    if reuse?.cache.hasIntactRows(at: revision) == true { return nil }
    do {
      let current = try reader ?? StoredLibraryReader(container: container)
      reader = current
      SnipStoreUse.observer?(.rowCheck)
      if let damage = try current.rowDamage() { return damage }
    } catch {
      // The read that follows reports a store that can't be read.
      return nil
    }
    reuse?.cache.keepIntactRows(at: revision)
    return nil
  }
}
