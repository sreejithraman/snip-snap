import Foundation
import SnipSnapCore
import SwiftData
import XCTest

@testable import SnipSnapPersistence

extension SnipLibraryBehaviorTests {
  func testVersion4StoreMigratesListsToNeutralAndCanSaveColor() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("snips.store")
    let list = SnipList(id: UUID(), name: "Existing", systemImage: "star", position: 1)
    do {
      let schema = Schema(versionedSchema: SnipSnapSchemaV4.self)
      let container = try ModelContainer(for: schema, configurations: [
        ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
      ])
      let context = ModelContext(container)
      context.insert(SnipSnapSchemaV4.StoredListRecord(.inbox))
      context.insert(SnipSnapSchemaV4.StoredListRecord(list))
      try context.save()
    }
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let migrated = await library.snapshot(sortedBy: .manual)
    XCTAssertEqual(migrated.lists.first { $0.id == list.id }?.color, nil)
    _ = try await library.perform(
      .updateList(id: list.id, name: list.name, systemImage: list.systemImage, color: .set(.violet)),
      sortedBy: .manual)
    let reopened = try SwiftDataSnipLibrary(storeURL: url)
    let saved = await reopened.snapshot(sortedBy: .manual)
    XCTAssertEqual(saved.lists.first { $0.id == list.id }?.color, .violet)
  }

  func testVersion5StoreDropsColorIDToNeutral() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("snips.store")
    let list = SnipList(id: UUID(), name: "Existing", systemImage: "star", position: 1)
    do {
      let schema = Schema(versionedSchema: SnipSnapSchemaV5.self)
      let container = try ModelContainer(for: schema, configurations: [
        ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
      ])
      let context = ModelContext(container)
      context.insert(SnipSnapSchemaV5.StoredListRecord(.inbox, colorID: "neutral"))
      context.insert(SnipSnapSchemaV5.StoredListRecord(list, colorID: "purple"))
      try context.save()
    }
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let snapshot = await library.snapshot(sortedBy: .manual)
    XCTAssertNil(snapshot.lists.first { $0.id == list.id }?.color)
    let schema = Schema(versionedSchema: SnipSnapSchemaV10.self)
    let container = try ModelContainer(for: schema, configurations: [
      ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
    ])
    let records = try ModelContext(container).fetch(FetchDescriptor<StoredListRecord>())
    XCTAssertNil(records.first { $0.id == list.id }?.colorPresetID)
  }

  func testVersion7StoreDropsHexAndLegacyIDsToNeutralThenSavesPresetID() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("snips.store")
    let colored = SnipList(id: UUID(), name: "Colored", systemImage: "star", position: 1)
    let idOnly = SnipList(id: UUID(), name: "ID only", systemImage: "tag", position: 2)
    do {
      let schema = Schema(versionedSchema: SnipSnapSchemaV7.self)
      let container = try ModelContainer(for: schema, configurations: [
        ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
      ])
      let context = ModelContext(container)
      context.insert(SnipSnapSchemaV6.StoredListRecord(.inbox))
      context.insert(SnipSnapSchemaV6.StoredListRecord(
        colored,
        lightHex: SnipListColorPreset.pink.color.light,
        darkHex: SnipListColorPreset.pink.color.dark
      ))
      context.insert(SnipSnapSchemaV6.StoredListRecord(idOnly, colorID: "purple"))
      try context.save()
    }

    let library = try SwiftDataSnipLibrary(storeURL: url)
    let snapshot = await library.snapshot(sortedBy: .manual)
    XCTAssertNil(snapshot.lists.first { $0.id == colored.id }?.color)
    XCTAssertNil(snapshot.lists.first { $0.id == idOnly.id }?.color)

    _ = try await library.perform(
      .updateList(
        id: colored.id, name: colored.name, systemImage: colored.systemImage,
        color: .set(.pink)),
      sortedBy: .manual)

    let schema = Schema(versionedSchema: SnipSnapSchemaV10.self)
    let container = try ModelContainer(for: schema, configurations: [
      ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
    ])
    let records = try ModelContext(container).fetch(FetchDescriptor<StoredListRecord>())
    XCTAssertEqual(records.first { $0.id == colored.id }?.colorPresetID, "pink")
    XCTAssertNil(records.first { $0.id == idOnly.id }?.colorPresetID)
  }

  func testVersion8StoreDropsHexToNeutralAndPreservesList() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("snips.store")
    let list = SnipList(id: UUID(), name: "Existing", systemImage: "star", position: 1)
    do {
      let schema = Schema(versionedSchema: SnipSnapSchemaV8.self)
      let container = try ModelContainer(for: schema, configurations: [
        ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
      ])
      let context = ModelContext(container)
      context.insert(SnipSnapSchemaV8.StoredListRecord(.inbox))
      context.insert(SnipSnapSchemaV8.StoredListRecord(
        list,
        lightHex: SnipListColorPreset.red.color.light,
        darkHex: SnipListColorPreset.red.color.dark
      ))
      try context.save()
    }

    let library = try SwiftDataSnipLibrary(storeURL: url)
    let snapshot = await library.snapshot(sortedBy: .manual)
    let migrated = try XCTUnwrap(snapshot.lists.first { $0.id == list.id })
    XCTAssertEqual(migrated.name, "Existing")
    XCTAssertEqual(migrated.systemImage, "star")
    XCTAssertNil(migrated.color)
  }

  /// No tagged build wrote a schema older than V4. A store in such a shape must be refused, not
  /// rebuilt: opening it fails and its rows stay readable in their original schema.
  func testStoreOlderThanVersion4IsRefusedAndLeftUnchanged() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("snips.store")
    let snip = Snip(content: "Untagged schema", origin: .quickEntry)
    do {
      let schema = Schema(versionedSchema: UntaggedVersion1Schema.self)
      let container = try ModelContainer(for: schema, configurations: [
        ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
      ])
      let context = ModelContext(container)
      context.insert(SnipSnapSchemaV4.StoredListRecord(.inbox))
      context.insert(StoredSnipRecord(snip))
      try context.save()
    }

    XCTAssertThrowsError(try SwiftDataSnipLibrary(storeURL: url)) { error in
      XCTAssertEqual(error as? SnipLibraryError, .invalidStore)
    }

    let schema = Schema(versionedSchema: UntaggedVersion1Schema.self)
    let container = try ModelContainer(for: schema, configurations: [
      ModelConfiguration("SnipSnapLocal", schema: schema, url: url, cloudKitDatabase: .none)
    ])
    let stored = try ModelContext(container).fetch(FetchDescriptor<StoredSnipRecord>())
    XCTAssertEqual(stored.map(\.id), [snip.id])
  }

  private enum UntaggedVersion1Schema: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static var models: [any PersistentModel.Type] {
      [
        StoredSnipRecord.self,
        SnipSnapSchemaV4.StoredListRecord.self,
        StoredAttachmentRecord.self,
        StoredSnipAttachmentReference.self,
        StoredRequestRecord.self,
      ]
    }
  }

  func testVersion9ModelsAreVersion8WithTheCurrentListRecord() {
    let names = { (models: [any PersistentModel.Type]) in
      models.map { String(reflecting: $0) }
    }
    let derived = SnipSnapSchemaV8.models.filter { $0 != SnipSnapSchemaV8.StoredListRecord.self }
      + [StoredListRecord.self]
    XCTAssertEqual(names(SnipSnapSchemaV9.models), names(derived))
  }

  func testVersion10ModelsAreVersion9WithTheDoneRecord() {
    let names = { (models: [any PersistentModel.Type]) in
      models.map { String(reflecting: $0) }
    }
    XCTAssertEqual(names(SnipSnapSchemaV10.models), names(SnipSnapSchemaV9.models + [StoredSnipDoneRecord.self]))
  }

  func testSwiftDataAdaptersDoNotOverwriteEachOthersUnrelatedWrites() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent("snips.store")
    let firstEnteredSaveHook = expectation(description: "First client entered save hook")
    let releaseFirstSave = DispatchSemaphore(value: 0)
    let first = try SwiftDataSnipLibrary(
      storeURL: storeURL,
      afterMutationBeforeSave: {
        firstEnteredSaveHook.fulfill()
        releaseFirstSave.wait()
      }
    )
    let second = try SwiftDataSnipLibrary(storeURL: storeURL)

    let firstWrite = Task.detached {
      try await first.perform(
        .add(
          content: "First client",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [],
          requestID: UUID(),
          now: Date(timeIntervalSince1970: 100)
        ),
        sortedBy: .chronological
      )
    }
    await fulfillment(of: [firstEnteredSaveHook], timeout: 1)

    let secondStarted = expectation(description: "Second client started")
    let secondFinished = expectation(description: "Second client finished")
    secondFinished.isInverted = true
    let secondWrite = Task.detached {
      secondStarted.fulfill()
      defer { secondFinished.fulfill() }
      return try await second.perform(
        .add(
          content: "Second client",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [],
          requestID: UUID(),
          now: Date(timeIntervalSince1970: 200)
        ),
        sortedBy: .chronological
      )
    }
    await fulfillment(of: [secondStarted], timeout: 1)
    await fulfillment(of: [secondFinished], timeout: 0.2)
    releaseFirstSave.signal()
    _ = try await firstWrite.value
    _ = try await secondWrite.value

    let snapshot = await first.snapshot(sortedBy: .chronological)
    XCTAssertEqual(snapshot.snips.map(\.content), ["Second client", "First client"])
  }

  func testSwiftDataSaveFailureRollsBackRecordsAndNewAttachmentFiles() async throws {
    enum InjectedFailure: Error { case save }
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent("snips.store")
    let sourceURL = directory.appendingPathComponent("source.txt")
    let requestID = UUID()
    try Data("Must roll back".utf8).write(to: sourceURL)
    let library = try SwiftDataSnipLibrary(
      storeURL: storeURL,
      afterMutationBeforeSave: { throw InjectedFailure.save }
    )

    do {
      _ = try await library.perform(
        .add(
          content: "Failed write",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [sourceURL],
          requestID: requestID,
          now: Date(timeIntervalSince1970: 100)
        ),
        sortedBy: .chronological
      )
      XCTFail("Expected the injected save failure.")
    } catch is InjectedFailure {
    }

    let failedSnapshot = await library.snapshot(sortedBy: .chronological)
    XCTAssertTrue(failedSnapshot.snips.isEmpty)
    let attachmentRoot = directory.appendingPathComponent("Attachments", isDirectory: true)
    let remaining = try? FileManager.default.contentsOfDirectory(atPath: attachmentRoot.path)
    XCTAssertTrue(remaining?.isEmpty ?? true)
    let reopened = try SwiftDataSnipLibrary(storeURL: storeURL)
    let reopenedSnapshot = await reopened.snapshot(sortedBy: .chronological)
    XCTAssertTrue(reopenedSnapshot.snips.isEmpty)
    let retry = try await reopened.perform(
      .add(
        content: "Retry after rollback",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inboxID,
        attachmentURLs: [],
        requestID: requestID,
        now: Date(timeIntervalSince1970: 200)
      ),
      sortedBy: .chronological
    )
    guard case .add(.added) = retry.outcome else {
      return XCTFail("Expected the rolled-back request ID to remain available.")
    }
  }

  func testSwiftDataStorePathKeepsJSONBackupSeparateAndFollowsDevSlotOverride() {
    let url = SwiftDataSnipLibrary.defaultStoreURL(
      fileManager: .default,
      environment: ["SNIP_SNAP_STORE_PATH": "/tmp/snip-snap-dev-slot/snips.json"]
    )
    XCTAssertEqual(url.path, "/tmp/snip-snap-dev-slot/Local/snips.store")
    XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "Local")
    XCTAssertEqual(
      SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: url).path,
      "/tmp/snip-snap-dev-slot/Local/Attachments"
    )
  }

  func testCloudDevStorePathSurvivesRelaunchWithoutEnvironment() {
    let url = SwiftDataSnipLibrary.defaultStoreURL(
      fileManager: .default,
      environment: [:],
      infoDictionary: ["SnipSnapDevelopmentStorePath": "/tmp/cloud-dev-slot-6/items.json"]
    )
    XCTAssertEqual(url.path, "/tmp/cloud-dev-slot-6/Local/snips.store")
    XCTAssertEqual(LocalSnipStorePaths(storeURL: url).rootDirectory.path, "/tmp/cloud-dev-slot-6")
  }

  func testCloudDevStorePathTakesPriorityOverLaunchEnvironment() {
    XCTAssertEqual(
      LocalSnipStorePaths.storePathOverride(
        environment: ["SNIP_SNAP_STORE_PATH": "/tmp/other-library/items.json"],
        infoDictionary: ["SnipSnapDevelopmentStorePath": "/tmp/cloud-dev/items.json"]
      ),
      "/tmp/cloud-dev/items.json"
    )
  }

  func testInvalidEmbeddedDevStorePathFallsBackToEnvironment() {
    for embedded in ["$(SNIP_SNAP_DEV_STORE_PATH)", "relative/items.json", ""] {
      XCTAssertEqual(
        LocalSnipStorePaths.storePathOverride(
          environment: ["SNIP_SNAP_STORE_PATH": "/tmp/local-dev/items.json"],
          infoDictionary: ["SnipSnapDevelopmentStorePath": embedded]
        ),
        "/tmp/local-dev/items.json"
      )
    }
  }

  func testSwiftDataRejectsAStoreWithRecordsButNoLists() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent("snips.store")
    try makeRequestOnlySwiftDataStore(at: storeURL)

    XCTAssertThrowsError(try SwiftDataSnipLibrary(storeURL: storeURL)) { error in
      XCTAssertEqual(error as? SnipLibraryError, .invalidStore)
    }
  }

  func testSwiftDataV4StoreMigrationPreservesLibraryAndRequestHistory() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appendingPathComponent("snips.store")
    let work = SnipList(
      id: UUID(uuidString: "31313131-3131-3131-3131-313131313131")!,
      name: "Work",
      systemImage: "briefcase",
      position: 1
    )
    let attachment = SnipAttachment(
      id: UUID(uuidString: "32323232-3232-3232-3232-323232323232")!,
      fileName: "note.txt",
      relativePath: "32323232-3232-3232-3232-323232323232/note.txt",
      contentType: "public.plain-text",
      byteCount: 14
    )
    let requestID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    let deletedRequestID = UUID(uuidString: "34343434-3434-3434-3434-343434343434")!
    let snip = Snip(
      id: UUID(uuidString: "35353535-3535-3535-3535-353535353535")!,
      requestID: requestID,
      createdAt: Date(timeIntervalSince1970: 100),
      content: "V4 text",
      origin: .quickEntry,
      listID: work.id,
      manualPosition: 7,
      attachments: [attachment]
    )
    let storedAttachmentURL = SwiftDataSnipLibrary.attachmentRootURL(forStoreURL: storeURL)
      .appendingPathComponent(attachment.relativePath)
    try FileManager.default.createDirectory(
      at: storedAttachmentURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try Data("V4 attachment".utf8).write(to: storedAttachmentURL)

    do {
      let schema = Schema(versionedSchema: SnipSnapSchemaV4.self)
      let configuration = ModelConfiguration(
        "SnipSnapLocal",
        schema: schema,
        url: storeURL,
        cloudKitDatabase: .none
      )
      let container = try ModelContainer(for: schema, configurations: [configuration])
      let context = ModelContext(container)
      context.autosaveEnabled = false
      context.insert(SnipSnapSchemaV4.StoredListRecord(.inbox))
      context.insert(SnipSnapSchemaV4.StoredListRecord(work))
      context.insert(StoredSnipRecord(snip))
      context.insert(StoredAttachmentRecord(attachment))
      context.insert(
        StoredSnipAttachmentReference(
          snipID: snip.id,
          attachmentID: attachment.id,
          position: 0
        )
      )
      context.insert(StoredRequestRecord(id: requestID))
      context.insert(StoredRequestRecord(id: deletedRequestID))
      try context.save()
    }

    let migrated = try SwiftDataSnipLibrary(storeURL: storeURL)
    let snapshot = await migrated.snapshot(sortedBy: .manual)
    let expected = SnipLibraryTransferSnapshot(
      revision: 0,
      snips: [snip],
      lists: [.inbox, work],
      attachmentData: [:]
    )
    XCTAssertEqual(snapshot.lists, expected.lists)
    XCTAssertEqual(snapshot.snips, expected.snips)
    let reopenedAttachmentURL = try XCTUnwrap(snapshot.attachmentURLs[attachment.id])
    XCTAssertEqual(try Data(contentsOf: reopenedAttachmentURL), Data("V4 attachment".utf8))
    let duplicate = try await migrated.perform(
      .add(
        content: "must stay blocked",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inboxID,
        attachmentURLs: [],
        requestID: deletedRequestID,
        now: Date(timeIntervalSince1970: 200)
      ),
      sortedBy: .manual
    )
    XCTAssertEqual(duplicate.outcome, .add(.duplicate))
  }

  func testV4OrderBackfillRetriesBeforeAndAfterItsDurableSave() async throws {
    for crashPoint in LibraryMetadataBackfillPoint.allCases {
      let directory = temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: directory) }
      let storeURL = directory.appendingPathComponent("snips.store")
      let list = SnipList(id: UUID(), name: "Work", systemImage: "briefcase", position: 9)
      let first = Snip(content: "First", origin: .quickEntry, listID: list.id, manualPosition: 7)
      let second = Snip(content: "Second", origin: .quickEntry, listID: list.id, manualPosition: 7)
      try makeV4LibraryStore(at: storeURL, lists: [.inbox, list], snips: [second, first])

      XCTAssertThrowsError(
        try SwiftDataSnipLibrary(
          storeURL: storeURL,
          metadataBackfillHook: { point in
            if point == crashPoint { throw BackfillCrash.injected }
          }
        )
      )

      let reopened = try SwiftDataSnipLibrary(storeURL: storeURL)
      let snapshot = await reopened.snapshot(sortedBy: .manual)
      XCTAssertEqual(Set(snapshot.snips.map(\.manualSortKey)).count, 2)
      XCTAssertEqual(
        snapshot.snips.map(\.id),
        [first.id, second.id].sorted { $0.uuidString < $1.uuidString }
      )
      XCTAssertEqual(snapshot.lists.first { $0.id == list.id }?.desiredName, "Work")
    }
  }

  private func makeRequestOnlySwiftDataStore(at storeURL: URL) throws {
    let schema = Schema(versionedSchema: SnipSnapSchemaV4.self)
    let configuration = ModelConfiguration(
      "SnipSnapLocal",
      schema: schema,
      url: storeURL,
      cloudKitDatabase: .none
    )
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    context.autosaveEnabled = false
    context.insert(StoredRequestRecord(id: UUID()))
    try context.save()
  }

  private func makeV4LibraryStore(
    at storeURL: URL,
    lists: [SnipList],
    snips: [Snip]
  ) throws {
    let schema = Schema(versionedSchema: SnipSnapSchemaV4.self)
    let configuration = ModelConfiguration(
      "SnipSnapLocal",
      schema: schema,
      url: storeURL,
      cloudKitDatabase: .none
    )
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    context.autosaveEnabled = false
    for list in lists { context.insert(SnipSnapSchemaV4.StoredListRecord(list)) }
    for snip in snips { context.insert(StoredSnipRecord(snip)) }
    try context.save()
  }

  private enum BackfillCrash: Error {
    case injected
  }
}
