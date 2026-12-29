import CoreData
import Foundation
import SnipSnapCore
import SwiftData

/// Damage that makes a store's rows unsafe to match by ID.
enum StoredRowDamage {
  /// SwiftData crashes when it reads a row whose ID is missing.
  case missingID
  case repeatedID
}

extension StoredLibraryReader {
  /// Checks the keys of every table without reading its other values. The caller holds the store
  /// lock.
  func rowDamage() throws -> StoredRowDamage? {
    try read { context in
      let entities = Self.model?.entities ?? []
      for entity in entities {
        for key in Self.requiredKeys(of: entity) where try Self.hasRow(entity, missing: key, in: context) {
          return .missingID
        }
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

  static func requiredKeys(of entity: NSEntityDescription) -> Set<String> {
    let ids = entity.attributesByName.values.filter {
      $0.attributeType == .UUIDAttributeType && !$0.isOptional
    }.map(\.name)
    return Set(ids).union(uniqueKeys(of: entity))
  }

  private static func hasRow(
    _ entity: NSEntityDescription, missing key: String, in context: NSManagedObjectContext
  ) throws -> Bool {
    let request = try keyRequest(entity)
    request.predicate = NSPredicate(format: "%K == nil", key)
    request.propertiesToFetch = [key]
    return try !context.fetch(request).isEmpty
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

  /// A context for library changes and for leaving sync. Repeated rows in the sync tables can't
  /// harm those, so they still work. The caller holds the store lock.
  func libraryContext(container: ModelContainer) throws -> ModelContext {
    guard rowDamage(container: container) != .missingID else { throw SnipLibraryError.invalidStore }
    return Self.makeContext(container: container)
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
