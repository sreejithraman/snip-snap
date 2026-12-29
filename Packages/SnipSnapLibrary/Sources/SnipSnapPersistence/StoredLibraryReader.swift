import CoreData
import Foundation
import SnipSnapCore
import SwiftData

/// Reads the library's rows and iCloud's accepted records through Core Data, without building a
/// SwiftData object for each.
///
/// It opens the store that `container` has already created and migrated. It is read-only and never
/// migrates, so it can't change the store.
final class StoredLibraryReader: Sendable {
  /// A value this reader doesn't understand. SwiftData may still read it.
  struct UnreadableRow: Error {}

  private let coordinator: NSPersistentStoreCoordinator

  // Core Data makes a model immutable once a coordinator uses it. That happens here, so readers on
  // different threads never share a model that can still change.
  nonisolated(unsafe) static let model = makeFixedModel()

  static func makeFixedModel() -> NSManagedObjectModel? {
    let model = NSManagedObjectModel.makeManagedObjectModel(
      for: Schema(versionedSchema: SnipSnapSchemaV10.self)
    )
    if let model { _ = NSPersistentStoreCoordinator(managedObjectModel: model) }
    return model
  }

  init(container: ModelContainer) throws {
    guard let model = Self.model, let url = container.configurations.first?.url else {
      throw SnipLibraryError.storeUnavailable
    }
    coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
    try autoreleasepool {
      _ = try coordinator.addPersistentStore(
        ofType: NSSQLiteStoreType,
        configurationName: nil,
        at: url,
        options: [
          NSReadOnlyPersistentStoreOption: true,
          NSMigratePersistentStoresAutomaticallyOption: false,
          NSInferMappingModelAutomaticallyOption: false,
          // SwiftData tracks history in this store. Core Data warns when a reader does not.
          NSPersistentHistoryTrackingKey: true,
        ]
      )
    }
  }

  /// Reads what is saved in the store. The caller holds the store lock, so every table is read from
  /// the same version of the library.
  func rows() throws -> StoredLibraryRows { try read(Self.rows(in:)) }

  /// Reads one account's accepted records, in the order the store returns them. The caller holds
  /// the store lock. Core Data can crash while reading a row without a required value, so a store
  /// that has one needs `skippingIncomplete`.
  func acceptedEntities(
    namespaceKey: String, skippingIncomplete: Bool = false
  ) throws -> [CloudAcceptedEntity] {
    try read {
      try Self.acceptedEntities(
        namespaceKey: namespaceKey, skippingIncomplete: skippingIncomplete, in: $0)
    }
  }

  func read<Value>(_ body: (NSManagedObjectContext) throws -> Value) throws -> Value {
    // A context left in an outer pool would keep the store open after this reader is released.
    try autoreleasepool {
      let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
      context.persistentStoreCoordinator = coordinator
      return try context.performAndWait { try body(context) }
    }
  }

  private static func rows(in context: NSManagedObjectContext) throws -> StoredLibraryRows {
    let id = "id" as NSString
    return try StoredLibraryRows(
      snips: try snips(in: context),
      lists: try fetch(
        StoredListRecord.self, ["id", "name", "systemImage", "colorPresetID", "position"], in: context
      ).map { row in
        StoredLibraryRows.ListRow(
          id: try row.uuid(id),
          name: try row.text("name"),
          systemImage: try row.text("systemImage"),
          colorPresetID: row.optionalText("colorPresetID"),
          position: Int(try row.integer("position"))
        )
      },
      attachments: try fetch(
        StoredAttachmentRecord.self,
        ["id", "fileName", "relativePath", "contentType", "byteCount"], in: context
      ).map { row in
        SnipAttachment(
          id: try row.uuid(id),
          fileName: try row.text("fileName"),
          relativePath: try row.text("relativePath"),
          contentType: row.optionalText("contentType"),
          byteCount: try row.integer("byteCount")
        )
      },
      references: try fetch(
        StoredSnipAttachmentReference.self, ["id", "snipID", "attachmentID", "position"], in: context
      ).map { row in
        StoredLibraryRows.ReferenceRow(
          id: try row.text(id),
          snipID: try row.uuid("snipID"),
          attachmentID: try row.uuid("attachmentID"),
          position: Int(try row.integer("position"))
        )
      },
      requestIDs: try fetch(StoredRequestRecord.self, ["id"], in: context).map { try $0.uuid(id) },
      metadata: try metadata(in: context),
      pinnedAt: try fetch(StoredSnipPinRecord.self, ["id", "pinnedAt"], in: context)
        .map { (try $0.uuid(id), try $0.date("pinnedAt")) },
      doneAt: try fetch(StoredSnipDoneRecord.self, ["id", "doneAt"], in: context)
        .map { (try $0.uuid(id), try $0.date("doneAt")) }
    )
  }

  // The keys of the two largest tables are made once per read, not once per row.
  private static func snips(
    in context: NSManagedObjectContext
  ) throws -> [StoredLibraryRows.SnipRow] {
    let id = "id" as NSString, requestID = "requestID" as NSString
    let createdAt = "createdAt" as NSString, updatedAt = "updatedAt" as NSString
    let content = "content" as NSString, origin = "origin" as NSString
    let application = "sourceApplicationName" as NSString
    let window = "sourceWindowTitle" as NSString, url = "sourceURL" as NSString
    let listID = "listID" as NSString, isDone = "isDone" as NSString
    let position = "manualPosition" as NSString
    return try fetch(
      StoredSnipRecord.self,
      [
        id, requestID, createdAt, updatedAt, content, origin, application, window, url, listID,
        isDone, position,
      ], in: context
    ).map { row in
      StoredLibraryRows.SnipRow(
        id: try row.uuid(id),
        requestID: try row.uuid(requestID),
        createdAt: try row.date(createdAt),
        updatedAt: try row.date(updatedAt),
        content: try row.text(content),
        origin: try row.text(origin),
        source: StoredSnipRecord.PersistedSource(
          applicationName: row.optionalText(application),
          windowTitle: row.optionalText(window),
          url: row.optionalText(url)
        ),
        listID: try row.uuid(listID),
        isDone: try row.integer(isDone) != 0,
        manualPosition: try row.integer(position)
      )
    }
  }

  private static func metadata(
    in context: NSManagedObjectContext
  ) throws -> [(String, StoredLibraryRows.MetadataRow)] {
    let id = "id" as NSString, orderKey = "orderKeyData" as NSString
    let desiredName = "desiredName" as NSString
    return try fetch(
      StoredLibraryMetadataRecord.self, [id, orderKey, desiredName], in: context
    ).map { row in
      (
        try row.text(id),
        StoredLibraryRows.MetadataRow(
          orderKeyData: try row.data(orderKey), desiredName: row.optionalText(desiredName)
        )
      )
    }
  }

  private static func acceptedEntities(
    namespaceKey: String,
    skippingIncomplete: Bool,
    in context: NSManagedObjectContext
  ) throws -> [CloudAcceptedEntity] {
    var conditions = [NSPredicate(format: "namespaceKey == %@", namespaceKey)]
    if skippingIncomplete {
      let name = Schema.entityName(for: StoredCloudEntityRecord.self)
      guard let entity = model?.entitiesByName[name] else { throw UnreadableRow() }
      // An incomplete row can be the newer copy of a complete one, so neither says what was synced.
      for key in uniqueKeys(of: entity) {
        let repeated = try repeatedRows([key], of: entity, in: context).compactMap { $0[key] }
        guard !repeated.isEmpty else { continue }
        conditions.append(NSPredicate(format: "NOT (%K IN %@)", key, repeated as NSArray))
      }
      conditions += requiredValues(of: entity).sorted().map { NSPredicate(format: "%K != nil", $0) }
    }
    let kind = "kind" as NSString, domainID = "domainID" as NSString
    let zoneName = "zoneName" as NSString, ownerName = "ownerName" as NSString
    let recordName = "recordName" as NSString, schemaVersion = "schemaVersion" as NSString
    let acceptedData = "acceptedData" as NSString, presenceData = "presenceData" as NSString
    let shadowData = "shadowData" as NSString, systemFields = "systemFields" as NSString
    let dependencyListID = "dependencyListID" as NSString, isDeferred = "isDeferred" as NSString
    let localRevision = "localRevision" as NSString
    let deferredMutationData = "deferredMutationData" as NSString
    return try fetch(
      StoredCloudEntityRecord.self,
      [
        kind, domainID, zoneName, ownerName, recordName, schemaVersion, acceptedData, presenceData,
        shadowData, systemFields, dependencyListID, isDeferred, localRevision, deferredMutationData,
      ],
      matching: NSCompoundPredicate(andPredicateWithSubpredicates: conditions), in: context
    ).map { row in
      // Read first: any other damage falls back to SwiftData, which crashes on a missing ID.
      let id = try row.uuid(domainID)
      guard let entityKind = CloudEntityKind(rawValue: try row.text(kind)),
        let revision = UInt64(exactly: try row.integer(localRevision))
      else { throw UnreadableRow() }
      let deferred = try row.optionalData(deferredMutationData).map {
        try JSONDecoder().decode(CloudDeferredLocalMutation.self, from: $0)
      }
      let waits = try row.integer(isDeferred) != 0
      return CloudAcceptedEntity(
        reference: CloudEntityReference(kind: entityKind, domainID: id),
        identity: CloudTextStorageIdentity(
          zoneName: try row.text(zoneName),
          ownerName: try row.text(ownerName),
          recordName: try row.text(recordName)
        ),
        schemaVersion: Int(try row.integer(schemaVersion)),
        acceptedData: try row.data(acceptedData),
        presenceData: try row.data(presenceData),
        shadowData: try row.data(shadowData),
        systemFields: try row.data(systemFields),
        dependencyListID: row.optionalUUID(dependencyListID),
        isDeferred: waits,
        wasMaterializedBeforeDeferral: deferred?.wasMaterializedBeforeDeferral ?? false,
        hasUnresolvedLegacyAbsence: deferred?.hasUnresolvedLegacyAbsence ?? false,
        graphRepair: deferred?.graphRepair,
        deferredLocalMutation: waits ? deferred : nil,
        localRevision: revision
      )
    }
  }

  private static func fetch<Record: PersistentModel>(
    _ record: Record.Type,
    _ properties: [NSString],
    matching predicate: NSPredicate? = nil,
    in context: NSManagedObjectContext
  ) throws -> [Row] {
    let request = NSFetchRequest<NSDictionary>(entityName: Schema.entityName(for: record))
    request.resultType = .dictionaryResultType
    request.propertiesToFetch = properties
    request.predicate = predicate
    request.includesPendingChanges = false
    return try context.fetch(request).map(Row.init)
  }

  private struct Row {
    let values: NSDictionary

    func uuid(_ key: NSString) throws -> UUID {
      let value = values.object(forKey: key)
      if let value = value as? NSUUID { return value as UUID }
      // Every ID is required, so a row without one is damaged. SwiftData crashes on it.
      guard value != nil, !(value is NSNull) else { throw SnipLibraryError.invalidStore }
      throw UnreadableRow()
    }

    func optionalUUID(_ key: NSString) -> UUID? {
      (values.object(forKey: key) as? NSUUID).map { $0 as UUID }
    }

    func date(_ key: NSString) throws -> Date {
      guard let value = values.object(forKey: key) as? NSDate else { throw UnreadableRow() }
      return Date(timeIntervalSinceReferenceDate: value.timeIntervalSinceReferenceDate)
    }

    func integer(_ key: NSString) throws -> Int64 {
      guard let value = values.object(forKey: key) as? NSNumber else { throw UnreadableRow() }
      return value.int64Value
    }

    func data(_ key: NSString) throws -> Data {
      guard let value = optionalData(key) else { throw UnreadableRow() }
      return value
    }

    func optionalData(_ key: NSString) -> Data? {
      (values.object(forKey: key) as? NSData).map { $0 as Data }
    }

    func text(_ key: NSString) throws -> String {
      guard let value = optionalText(key) else { throw UnreadableRow() }
      return value
    }

    func optionalText(_ key: NSString) -> String? {
      guard let value = values.object(forKey: key) as? NSString else { return nil }
      // Native storage keeps later searches and comparisons fast.
      var text = value as String
      text.makeContiguousUTF8()
      return text
    }
  }
}
