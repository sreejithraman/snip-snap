import CoreData
import Foundation
import SnipSnapCore
import SwiftData

/// Damage that makes a store's rows unsafe to match by ID, or to read at all.
enum StoredRowDamage: Equatable {
  /// SwiftData crashes when it reads a missing UUID from one of these entities.
  case missingID(entities: Set<String>)
  /// Reads leave out a row whose required text is missing, so a snip, list, file or pending review
  /// looks deleted.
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
        let withoutID = try incomplete.filter {
          try Self.hasRow($0, missingAnyOf: Self.requiredValues(of: $0, type: .UUIDAttributeType), in: context)
        }
        if !withoutID.isEmpty { return .missingID(entities: Set(withoutID.compactMap(\.name))) }
        let items = Set([
          Schema.entityName(for: StoredSnipRecord.self), Schema.entityName(for: StoredListRecord.self),
          Schema.entityName(for: StoredAttachmentRecord.self),
          Schema.entityName(for: StoredSnipAttachmentReference.self),
          Schema.entityName(for: StoredCloudRecoveryEvent.self),
        ])
        let missesItem = try incomplete.contains {
          try items.contains($0.name ?? "")
            && Self.hasRow($0, missingAnyOf: Self.requiredValues(of: $0, type: .stringAttributeType), in: context)
        }
        return missesItem ? .missingItem : .missingValue
      }
      let events = Schema.entityName(for: StoredCloudRecoveryEvent.self)
      let links = Schema.entityName(for: StoredSnipAttachmentReference.self)
      for entity in entities {
        for key in Self.uniqueKeys(of: entity) where try Self.repeats([key], of: entity, in: context) {
          // Identical failed fetches and reviews are safe to repeat, and every copy is cleared.
          if entity.name == events, try !Self.copiesDiffer(key, of: entity, in: context) { continue }
          return .repeatedID
        }
        if entity.name == links, try Self.repeats(["snipID", "attachmentID"], of: entity, in: context) {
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
    _ keys: [String], of entity: NSEntityDescription, in context: NSManagedObjectContext
  ) throws -> Bool {
    try !context.fetch(repeatedKeys(keys, of: entity)).isEmpty
  }

  private static func copiesDiffer(
    _ key: String, of entity: NSEntityDescription, in context: NSManagedObjectContext
  ) throws -> Bool {
    let repeated = try repeatedKeys([key], of: entity)
    repeated.fetchLimit = 0
    let request = try keyRequest(entity)
    request.fetchLimit = 0
    request.predicate = NSPredicate(
      format: "%K IN %@", key, try context.fetch(repeated).compactMap { $0[key] } as NSArray)
    request.propertiesToFetch = entity.attributesByName.keys.sorted()
    let rows = try context.fetch(request)
    return Set(rows).count != Set(rows.compactMap { $0[key] as? String }).count
  }

  private static func repeatedKeys(
    _ keys: [String], of entity: NSEntityDescription
  ) throws -> NSFetchRequest<NSDictionary> {
    let count = NSExpressionDescription()
    count.name = "rowCount"
    count.expression = NSExpression(forFunction: "count:", arguments: [NSExpression(forKeyPath: keys[0])])
    count.expressionResultType = .integer64AttributeType
    let request = try keyRequest(entity)
    request.propertiesToFetch = keys as [Any] + [count]
    request.propertiesToGroupBy = keys
    request.havingPredicate = NSPredicate(format: "%@ > 1", NSExpression(forVariable: "rowCount"))
    return request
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
  /// A context for a sync change. A store with a missing or repeated ID in any table, or one that
  /// can't be checked, is refused before the change reads a row or touches a file. The caller holds
  /// the store lock.
  func syncContext(container: ModelContainer) throws -> ModelContext {
    guard try rowDamage(container: container) == nil else { throw SnipLibraryError.invalidStore }
    return Self.makeContext(container: container)
  }

  /// Throws unless the store as it is now may sync. Changes queued earlier must not be sent from a
  /// store that has been damaged since.
  package func requireSyncableRows() throws {
    guard let container else { throw SnipLibraryError.storeUnavailable }
    let lock = try SnipStoreFileLock(url: lockURL)
    defer { withExtendedLifetime(lock) {} }
    _ = try syncContext(container: container)
  }

  /// A context for changing the library. Repeated rows in the sync tables can't harm that, so it
  /// still works. The caller holds the store lock.
  ///
  /// `records` names everything the caller reads, so that opening a file still works when only
  /// another table is damaged. Without it, a missing UUID in any table is refused.
  func libraryContext(
    container: ModelContainer, reading records: [any PersistentModel.Type]? = nil
  ) throws -> ModelContext {
    // The read that follows reports a store that can't be read.
    if case .missingID(let entities)? = try? rowDamage(container: container),
      records.map({ !entities.isDisjoint(with: $0.map { Schema.entityName(for: $0) }) }) ?? true
    { throw SnipLibraryError.invalidStore }
    return Self.makeContext(container: container)
  }

  /// A context for copying the library elsewhere, such as when turning sync on or off. An item that
  /// reads leave out would be lost, so such a store is refused. Other damage in the sync tables is
  /// not. The caller holds the store lock.
  func copyContext(container: ModelContainer) throws -> (context: ModelContext, damage: StoredRowDamage?) {
    let damage = try rowDamage(container: container)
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

  /// Throws if the store can't be checked.
  private func rowDamage(container: ModelContainer) throws -> StoredRowDamage? {
    let revision = reuse?.revision()
    if reuse?.cache.hasIntactRows(at: revision) == true { return nil }
    SnipStoreUse.observer?(.rowCheck)
    let damage: StoredRowDamage?
    do {
      let current = try reader ?? StoredLibraryReader(container: container)
      reader = current
      damage = try current.rowDamage()
    } catch {
      // The kept reader can be the problem, so ask a new one before giving up.
      do {
        damage = try StoredLibraryReader(container: container).rowDamage()
      } catch {
        diagnostics.record(.failure(operation: "library.row_check", error: error, visibility: .background))
        throw SnipLibraryError.storeUnavailable
      }
    }
    if damage == nil { reuse?.cache.keepIntactRows(at: revision) }
    return damage
  }
}
