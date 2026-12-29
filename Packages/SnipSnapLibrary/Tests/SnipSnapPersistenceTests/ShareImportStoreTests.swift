import Foundation
import SnipSnapCore
import SwiftData
import Synchronization
@testable import SnipSnapPersistence
import XCTest

final class ShareImportStoreTests: XCTestCase {
  func testFailedPendingImportRecordsUnderlyingWriteErrorAndRetriesOnce() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let events = Mutex<[AppDiagnosticEvent]>([])
    let imports = ShareImportStore(
      sharedRootURL: root,
      diagnostics: AppDiagnosticRecorder { event in events.withLock { $0.append(event) } }
    )
    let request = ShareImportRequest(
      content: "Private shared text", destinationListID: SnipList.inboxID
    )
    _ = try await imports.save(request)
    let storeURL = ShareImportStore.storeURL(in: root)
    let failed = await imports.importPending(into: SwiftDataSnipLibrary.unavailable(storeURL: storeURL))

    XCTAssertEqual(failed, ShareImportSummary(imported: 0, failed: 1))
    let pendingAfterFailure = await imports.pendingImportCount()
    XCTAssertEqual(pendingAfterFailure, 1)
    let recorded = events.withLock { $0 }
    XCTAssertEqual(recorded.count, 1)
    XCTAssertEqual(recorded.first?.operation, "share.import_apply")
    XCTAssertEqual(recorded.first?.errorCode, "library.storeUnavailable")
    XCTAssertEqual(recorded.first?.visibility, .background)
    let lines = recorded.map(\.line).joined()
    for privateValue in [request.content, request.requestID.uuidString, root.path] {
      XCTAssertFalse(lines.contains(privateValue))
    }

    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let retried = await imports.importPending(into: library)
    let repeated = await imports.importPending(into: library)
    XCTAssertEqual(retried, ShareImportSummary(imported: 1, failed: 0))
    XCTAssertEqual(repeated, ShareImportSummary(imported: 0, failed: 0))
    let pendingAfterRetry = await imports.pendingImportCount()
    XCTAssertEqual(pendingAfterRetry, 0)
    let saved = await library.snapshot(sortedBy: .chronological)
    XCTAssertEqual(saved.snips.map(\.requestID), [request.requestID])
    XCTAssertEqual(saved.snips.map(\.content), [request.content])
    XCTAssertEqual(events.withLock { $0 }, recorded)
  }

  func testUnreadablePendingImportRecordsReadFailureAndPreservesRequestForRetry() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let events = Mutex<[AppDiagnosticEvent]>([])
    let imports = ShareImportStore(
      sharedRootURL: root,
      diagnostics: AppDiagnosticRecorder { event in events.withLock { $0.append(event) } }
    )
    let request = ShareImportRequest(
      content: "Private shared text", destinationListID: SnipList.inboxID
    )
    _ = try await imports.save(request)
    let metadata = root.appendingPathComponent(
      "Share/PendingImports/\(request.requestID.uuidString).ready/import.json"
    )
    let original = try Data(contentsOf: metadata)
    let corrupt = Data("{\"content\":\"\(request.content) \(request.requestID) \(root.path)".utf8)
    try corrupt.write(to: metadata)
    let library = try SwiftDataSnipLibrary(storeURL: ShareImportStore.storeURL(in: root))

    let failed = await imports.importPending(into: library)

    XCTAssertEqual(failed, ShareImportSummary(imported: 0, failed: 1))
    XCTAssertEqual(try Data(contentsOf: metadata), corrupt)
    let pendingAfterFailure = await imports.pendingImportCount()
    XCTAssertEqual(pendingAfterFailure, 1)
    let recorded = events.withLock { $0 }
    XCTAssertEqual(recorded.count, 1)
    XCTAssertEqual(recorded.first?.operation, "share.import_read")
    XCTAssertEqual(recorded.first?.errorCode, "other.UnknownError")
    XCTAssertEqual(recorded.first?.visibility, .background)
    let lines = recorded.map(\.line).joined()
    for privateValue in [request.content, request.requestID.uuidString, root.path] {
      XCTAssertFalse(lines.contains(privateValue))
    }

    try original.write(to: metadata)
    let retried = await imports.importPending(into: library)
    let repeated = await imports.importPending(into: library)
    XCTAssertEqual(retried, ShareImportSummary(imported: 1, failed: 0))
    XCTAssertEqual(repeated, ShareImportSummary(imported: 0, failed: 0))
    let saved = await library.snapshot(sortedBy: .chronological)
    XCTAssertEqual(saved.snips.map(\.requestID), [request.requestID])
    XCTAssertEqual(events.withLock { $0 }, recorded)
  }

  func testPendingShareWaitsForStoreMigrationThenImportsOnceAcrossRelaunch() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = ShareImportStore.storeURL(in: root)
    try FileManager.default.createDirectory(
      at: storeURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    do {
      let schema = Schema(versionedSchema: SnipSnapSchemaV4.self)
      let configuration = ModelConfiguration(
        "BeforeShareSync",
        schema: schema,
        url: storeURL,
        cloudKitDatabase: .none
      )
      let container = try ModelContainer(for: schema, configurations: [configuration])
      let context = ModelContext(container)
      context.insert(SnipSnapSchemaV4.StoredListRecord(.inbox))
      try context.save()
    }
    let requestID = UUID()
    let imports = ShareImportStore(sharedRootURL: root)
    _ = try await imports.save(
      ShareImportRequest(
        content: "Wait for migration",
        destinationListID: SnipList.inbox.id,
        requestID: requestID
      )
    )
    let pendingBeforeMigration = await imports.pendingImportCount()
    XCTAssertEqual(pendingBeforeMigration, 1)

    let migrated = try SwiftDataSnipLibrary(storeURL: storeURL)
    let firstImport = await imports.importPending(into: migrated)
    XCTAssertEqual(firstImport, ShareImportSummary(imported: 1, failed: 0))

    let reopened = try SwiftDataSnipLibrary(storeURL: storeURL)
    let repeatedImport = await imports.importPending(into: reopened)
    XCTAssertEqual(repeatedImport, ShareImportSummary(imported: 0, failed: 0))
    let snapshot = await reopened.snapshot(sortedBy: .chronological)
    XCTAssertEqual(snapshot.snips.map(\.requestID), [requestID])
    XCTAssertEqual(snapshot.snips.map(\.content), ["Wait for migration"])
  }

  func testAppGroupContainerUsesOneValidatedIdentifierLookup() {
    let expected = URL(fileURLWithPath: "/tmp/shared-container", isDirectory: true)
    var resolvedIdentifiers: [String] = []
    let resolve: (String) -> URL? = { identifier in
      resolvedIdentifiers.append(identifier)
      return expected
    }

    XCTAssertNil(
      SnipSnapAppGroupContainer.resolve(appGroupIdentifier: nil, resolveURL: resolve)
    )
    XCTAssertNil(
      SnipSnapAppGroupContainer.resolve(appGroupIdentifier: "   ", resolveURL: resolve)
    )
    let container = SnipSnapAppGroupContainer.resolve(
        appGroupIdentifier: "  group.org.example.snipsnap  ",
        resolveURL: resolve
    )
    XCTAssertEqual(container?.identifier, "group.org.example.snipsnap")
    XCTAssertEqual(container?.url, expected)
    XCTAssertEqual(resolvedIdentifiers, ["group.org.example.snipsnap"])
    XCTAssertEqual(
      container?.cloudAttachmentCacheRootURL,
      expected.appendingPathComponent(
        "Library/Caches/SnipSnap/CloudAttachments",
        isDirectory: true
      )
    )
  }

  func testPublishedShareCatalogFeedsTheSharePicker() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let reading = SnipList(id: UUID(), name: "Reading", systemImage: "list.bullet", position: 1)
    let events = Mutex<[AppDiagnosticEvent]>([])
    let imports = ShareImportStore(
      sharedRootURL: root,
      diagnostics: AppDiagnosticRecorder { event in events.withLock { $0.append(event) } }
    )

    try await imports.publishAvailableLists([.inbox, reading])

    let lists = await imports.availableLists()
    XCTAssertEqual(lists, [.inbox, reading])
    XCTAssertTrue(events.withLock { $0.isEmpty })
  }

  func testCorruptShareCatalogRecordsSafeFailureAndFallsBackToInbox() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let privateID = UUID().uuidString
    let privateName = "Private destination"
    let catalog = importsCatalog(in: root)
    try FileManager.default.createDirectory(
      at: catalog.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    let corruptData = Data("[{\"name\":\"\(privateName) \(privateID) \(root.path)".utf8)
    try corruptData.write(to: catalog)
    let events = Mutex<[AppDiagnosticEvent]>([])
    let imports = ShareImportStore(
      sharedRootURL: root,
      diagnostics: AppDiagnosticRecorder { event in events.withLock { $0.append(event) } }
    )

    let lists = await imports.availableLists()

    XCTAssertEqual(lists, [.inbox])
    XCTAssertEqual(try Data(contentsOf: catalog), corruptData)
    XCTAssertEqual(events.withLock { $0 }, [
      .failure(
        operation: "share.catalog_read", errorCode: "other.UnknownError", visibility: .background
      )
    ])
    XCTAssertEqual(events.withLock { $0.first?.operation }, "share.catalog_read")
    let lines = events.withLock { $0.map(\.line).joined() }
    for privateValue in [privateName, privateID, root.path] {
      XCTAssertFalse(lines.contains(privateValue))
    }
  }

  func testMissingShareCatalogQuietlyFallsBackToInbox() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let events = Mutex<[AppDiagnosticEvent]>([])
    let imports = ShareImportStore(
      sharedRootURL: root,
      diagnostics: AppDiagnosticRecorder { event in events.withLock { $0.append(event) } }
    )

    let lists = await imports.availableLists()

    XCTAssertEqual(lists, [.inbox])
    XCTAssertTrue(events.withLock { $0.isEmpty })
    XCTAssertFalse(FileManager.default.fileExists(atPath: importsCatalog(in: root).path))
  }

  func testUnreadableShareCatalogRecordsFailureAndFallsBackToInbox() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    // A directory at the catalog URL fails a real read without relying on user permissions.
    try FileManager.default.createDirectory(
      at: importsCatalog(in: root), withIntermediateDirectories: true
    )
    let events = Mutex<[AppDiagnosticEvent]>([])
    let imports = ShareImportStore(
      sharedRootURL: root,
      diagnostics: AppDiagnosticRecorder { event in events.withLock { $0.append(event) } }
    )

    let lists = await imports.availableLists()

    XCTAssertEqual(lists, [.inbox])
    XCTAssertEqual(events.withLock { $0 }, [
      .failure(operation: "share.catalog_read", errorCode: "cocoa.256", visibility: .background)
    ])
    XCTAssertFalse(events.withLock { $0.map(\.line).joined().contains(root.path) })
  }

  func testShareCatalogWithoutInboxRecordsFailureAndFallsBackToInbox() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let reading = SnipList(id: UUID(), name: "Private Reading", systemImage: "book", position: 1)
    let events = Mutex<[AppDiagnosticEvent]>([])
    let imports = ShareImportStore(
      sharedRootURL: root,
      diagnostics: AppDiagnosticRecorder { event in events.withLock { $0.append(event) } }
    )
    try await imports.publishAvailableLists([reading])
    let originalData = try Data(contentsOf: importsCatalog(in: root))

    let lists = await imports.availableLists()

    XCTAssertEqual(lists, [.inbox])
    XCTAssertEqual(try Data(contentsOf: importsCatalog(in: root)), originalData)
    XCTAssertEqual(events.withLock { $0 }, [
      .failure(operation: "share.catalog_read", errorCode: "cocoa.259", visibility: .background)
    ])
    let lines = events.withLock { $0.map(\.line).joined() }
    for privateValue in [reading.name, reading.id.uuidString, root.path] {
      XCTAssertFalse(lines.contains(privateValue))
    }
  }

  func testShareDestinationStartsInInboxThenUsesAStillPresentRememberedList() {
    let reading = SnipList(id: UUID(), name: "Reading", systemImage: "list.bullet", position: 1)
    let lists: [SnipList] = [.inbox, reading]

    XCTAssertEqual(
      SnipShareDestination.resolve(rememberedListID: nil, in: lists),
      SnipList.inboxID
    )
    XCTAssertEqual(
      SnipShareDestination.resolve(rememberedListID: reading.id, in: lists),
      reading.id
    )
    XCTAssertEqual(
      SnipShareDestination.resolve(rememberedListID: UUID(), in: lists),
      SnipList.inboxID
    )
  }

  func testProviderCallbackCopiesTheFileBeforeTheCallbackReturns() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let sourceURL = root.appendingPathComponent("callback-file.txt")
    try Data("callback bytes".utf8).write(to: sourceURL)
    let staging = try ShareImportStagingArea(sharedRootURL: root)

    let attachment = try await ShareProviderFileLoader.copyFileRepresentation(
      staging: staging,
      suggestedName: "callback-file.txt",
      contentType: "public.plain-text"
    ) { completion in
      completion(sourceURL, nil)
      try? FileManager.default.removeItem(at: sourceURL)
    }
    let imports = ShareImportStore(sharedRootURL: root)
    _ = try await imports.save(
      ShareImportRequest(
        content: "Callback",
        destinationListID: SnipList.inboxID,
        attachments: [attachment],
        requestID: staging.requestID
      )
    )
    let library = try SwiftDataSnipLibrary(storeURL: ShareImportStore.storeURL(in: root))

    let importSummary = await imports.importPending(into: library)
    XCTAssertEqual(importSummary, ShareImportSummary(imported: 1, failed: 0))
    let snapshot = await library.snapshot(sortedBy: .chronological)
    let storedAttachmentID = try XCTUnwrap(snapshot.snips.first?.attachments.first?.id)
    let storedURL = try XCTUnwrap(snapshot.attachmentURLs[storedAttachmentID])
    XCTAssertEqual(try Data(contentsOf: storedURL), Data("callback bytes".utf8))
  }

  func testSaveRejectsAnAttachmentPathOutsideItsRequestDirectory() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let staging = try ShareImportStagingArea(sharedRootURL: root)
    let outsideURL = root.appendingPathComponent("outside.txt")
    try Data("outside".utf8).write(to: outsideURL)
    let request = ShareImportRequest(
      content: "Bad path",
      destinationListID: SnipList.inboxID,
      attachments: [
        ShareImportAttachment(
          fileName: "outside.txt",
          contentType: "public.plain-text",
          byteCount: 7,
          relativePath: "../../../../outside.txt"
        )
      ],
      requestID: staging.requestID
    )

    do {
      _ = try await ShareImportStore(sharedRootURL: root).save(request)
      XCTFail("An attachment path must stay inside its request directory.")
    } catch {
      XCTAssertEqual(error as? ShareImportError, .invalidStaging)
    }
  }

  func testSaveRejectsAnAttachmentPathThroughASymbolicLink() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let staging = try ShareImportStagingArea(sharedRootURL: root)
    let requestDirectory = ShareImportPaths(rootURL: root)
      .intakeDirectory(requestID: staging.requestID)
    let filesDirectory = requestDirectory.appendingPathComponent("Files", isDirectory: true)
    let actualDirectory = filesDirectory.appendingPathComponent("Actual", isDirectory: true)
    try FileManager.default.createDirectory(at: actualDirectory, withIntermediateDirectories: true)
    try Data("linked".utf8).write(
      to: actualDirectory.appendingPathComponent("linked.txt")
    )
    try FileManager.default.createSymbolicLink(
      at: filesDirectory.appendingPathComponent("Alias"),
      withDestinationURL: actualDirectory
    )
    let request = ShareImportRequest(
      content: "Bad link",
      destinationListID: SnipList.inboxID,
      attachments: [
        ShareImportAttachment(
          fileName: "linked.txt",
          contentType: "public.plain-text",
          byteCount: 6,
          relativePath: "Files/Alias/linked.txt"
        )
      ],
      requestID: staging.requestID
    )

    do {
      _ = try await ShareImportStore(sharedRootURL: root).save(request)
      XCTFail("An attachment path cannot contain a symbolic link.")
    } catch {
      XCTAssertEqual(error as? ShareImportError, .invalidStaging)
    }
  }

  func testImportRejectsAReadyDirectoryThatIsASymbolicLink() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let staging = try ShareImportStagingArea(sharedRootURL: root)
    let imports = ShareImportStore(sharedRootURL: root)
    _ = try await imports.save(
      ShareImportRequest(
        content: "Linked request",
        destinationListID: SnipList.inboxID,
        requestID: staging.requestID
      )
    )
    let paths = ShareImportPaths(rootURL: root)
    let readyURL = paths.pendingDirectory(requestID: staging.requestID)
    let outsideURL = root.appendingPathComponent("outside.ready", isDirectory: true)
    try FileManager.default.moveItem(at: readyURL, to: outsideURL)
    try FileManager.default.createSymbolicLink(at: readyURL, withDestinationURL: outsideURL)
    let library = try SwiftDataSnipLibrary(storeURL: ShareImportStore.storeURL(in: root))

    let summary = await imports.importPending(into: library)
    let pendingCount = await imports.pendingImportCount()
    let snapshot = await library.snapshot(sortedBy: .chronological)

    XCTAssertEqual(summary, ShareImportSummary(imported: 0, failed: 0))
    XCTAssertEqual(pendingCount, 0)
    XCTAssertTrue(FileManager.default.fileExists(atPath: outsideURL.path))
    XCTAssertTrue(snapshot.snips.isEmpty)
  }

  func testCanceledShareDiscardsItsIntakeDirectory() throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let staging = try ShareImportStagingArea(sharedRootURL: root)
    let requestDirectory = ShareImportPaths(rootURL: root)
      .intakeDirectory(requestID: staging.requestID)
    XCTAssertTrue(FileManager.default.fileExists(atPath: requestDirectory.path))

    staging.discard()

    XCTAssertFalse(FileManager.default.fileExists(atPath: requestDirectory.path))
  }

  func testAbandonedIntakeSweepKeepsRecentShares() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let abandoned = try ShareImportStagingArea(sharedRootURL: root)
    let recent = try ShareImportStagingArea(sharedRootURL: root)
    let paths = ShareImportPaths(rootURL: root)
    let abandonedURL = paths.intakeDirectory(requestID: abandoned.requestID)
    let recentURL = paths.intakeDirectory(requestID: recent.requestID)
    let now = Date(timeIntervalSince1970: 2_000_000)
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(-7_200)],
      ofItemAtPath: abandonedURL.path
    )
    try FileManager.default.setAttributes(
      [.modificationDate: now],
      ofItemAtPath: recentURL.path
    )

    let removed = await ShareImportStore(sharedRootURL: root)
      .removeAbandonedIntake(olderThan: now.addingTimeInterval(-3_600))

    XCTAssertEqual(removed, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: abandonedURL.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: recentURL.path))
  }

  func testFirstShareCreatesTheWholeDurableInboxLayout() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ShareImportFirstUse-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    let staging = try ShareImportStagingArea(sharedRootURL: root)

    _ = try await ShareImportStore(sharedRootURL: root).save(
      ShareImportRequest(
        content: "First use",
        destinationListID: SnipList.inboxID,
        requestID: staging.requestID
      )
    )

    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: ShareImportPaths(rootURL: root)
          .pendingDirectory(requestID: staging.requestID).path
      )
    )
  }

  func testEverySaveWaitsInTheAtomicInboxUntilTheMainAppImportsIt() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = ShareImportStore.storeURL(in: root)
    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let listUpdate = try await library.perform(
      .createList(name: "Reading", systemImage: "list.bullet"),
      sortedBy: .chronological
    )
    guard case .listCreated(let reading) = listUpdate.outcome else {
      return XCTFail("The test list was not created.")
    }
    let imports = ShareImportStore(sharedRootURL: root)

    let saved = try await imports.save(
      ShareImportRequest(content: "First", destinationListID: reading.id)
    )
    guard case .pending = saved else {
      return XCTFail("The extension must never write to the SwiftData store.")
    }
    let beforeImport = await library.snapshot(sortedBy: .chronological)
    XCTAssertTrue(beforeImport.snips.isEmpty)

    let imported = await imports.importPending(into: library)
    XCTAssertEqual(imported, ShareImportSummary(imported: 1, failed: 0))
    let afterImport = await library.snapshot(sortedBy: .chronological)
    XCTAssertEqual(afterImport.snips.first?.listID, reading.id)
  }

  func testShareKeepsItsChosenListWhenTheLibraryRecoversBeforeSaving() async throws {
    let fixture = try await ChosenListFixture.make(root: makeRoot())
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let failures = CountedFailures(2)
    let reopened = try SwiftDataSyncModePersistence(
      rootURL: fixture.libraryRoot, readHook: { try failures.check() }
    )
    let library = reopened.lazyActiveLibrary()
    let firstLoad = await library.snapshot(sortedBy: .chronological)
    XCTAssertEqual(firstLoad.lists, [.inbox])

    // The import may save now or leave the request waiting for the next attempt.
    let first = await fixture.imports.importPending(into: library)
    let second = await fixture.imports.importPending(into: library)

    XCTAssertEqual(first.imported + second.imported, 1)
    try await fixture.assertSavedOnce(in: fixture.chosenListID)
  }

  func testShareWaitsWhileTheLibraryIsUnavailableThenReachesItsChosenList() async throws {
    let fixture = try await ChosenListFixture.make(root: makeRoot())
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let failures = CountedFailures(1)
    let reopened = try SwiftDataSyncModePersistence(
      rootURL: fixture.libraryRoot, writeHook: { _ in try failures.check() }
    )
    let library = reopened.lazyActiveLibrary()

    let failed = await fixture.imports.importPending(into: library)
    let pending = await fixture.imports.pendingImportCount()
    XCTAssertEqual(failed, ShareImportSummary(imported: 0, failed: 1))
    XCTAssertEqual(pending, 1)

    let retried = await fixture.imports.importPending(into: library)
    XCTAssertEqual(retried, ShareImportSummary(imported: 1, failed: 0))
    try await fixture.assertSavedOnce(in: fixture.chosenListID)
  }

  func testShareFallsBackToInboxWhenItsChosenListWasDeleted() async throws {
    let fixture = try await ChosenListFixture.make(root: makeRoot())
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let library = try SwiftDataSyncModePersistence(rootURL: fixture.libraryRoot).lazyActiveLibrary()
    _ = try await library.perform(.deleteList(id: fixture.chosenListID), sortedBy: .chronological)

    let imported = await fixture.imports.importPending(into: library)

    XCTAssertEqual(imported, ShareImportSummary(imported: 1, failed: 0))
    try await fixture.assertSavedOnce(in: SnipList.inboxID)
  }

  func testPendingShareImportsItsAttachmentExactlyOnce() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = ShareImportStore.storeURL(in: root)
    let sourceURL = root.appendingPathComponent("shared-image.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: sourceURL)
    let staging = try ShareImportStagingArea(sharedRootURL: root)
    let attachment = try staging.copyProviderFile(at: sourceURL, contentType: "public.png")
    let imports = ShareImportStore(sharedRootURL: root)
    let request = ShareImportRequest(
      content: "From Photos",
      destinationListID: SnipList.inboxID,
      attachments: [attachment],
      requestID: staging.requestID
    )

    let saveResult = try await imports.save(request)
    XCTAssertEqual(saveResult, .pending(requestID: request.requestID))
    try FileManager.default.removeItem(at: sourceURL)
    let pendingBeforeImport = await imports.pendingImportCount()
    XCTAssertEqual(pendingBeforeImport, 1)

    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let firstImport = await imports.importPending(into: library)
    XCTAssertEqual(firstImport, ShareImportSummary(imported: 1, failed: 0))
    let pendingAfterImport = await imports.pendingImportCount()
    XCTAssertEqual(pendingAfterImport, 0)
    let firstSnapshot = await library.snapshot(sortedBy: .chronological)
    let snip = try XCTUnwrap(firstSnapshot.snips.first)
    let storedURL = try XCTUnwrap(firstSnapshot.attachmentURLs[snip.attachments[0].id])
    XCTAssertEqual(try Data(contentsOf: storedURL), Data([0x89, 0x50, 0x4E, 0x47]))

    let emptyImport = await imports.importPending(into: library)
    XCTAssertEqual(emptyImport, ShareImportSummary(imported: 0, failed: 0))
    let finalSnapshot = await library.snapshot(sortedBy: .chronological)
    XCTAssertEqual(finalSnapshot.snips.count, 1)
  }

  func testCrashAfterStoreSaveReplaysWithoutCreatingAnotherSnip() async throws {
    let root = try makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let storeURL = ShareImportStore.storeURL(in: root)
    let staging = try ShareImportStagingArea(sharedRootURL: root)
    let request = ShareImportRequest(
      content: "Replay me",
      destinationListID: SnipList.inboxID,
      requestID: staging.requestID
    )
    let publisher = ShareImportStore(sharedRootURL: root)
    let published = try await publisher.save(request)
    XCTAssertEqual(published, .pending(requestID: request.requestID))

    let library = try SwiftDataSnipLibrary(storeURL: storeURL)
    let events = Mutex<[AppDiagnosticEvent]>([])
    let interrupted = ShareImportStore(
      sharedRootURL: root,
      diagnostics: AppDiagnosticRecorder { event in events.withLock { $0.append(event) } },
      afterPendingSaveBeforeCleanup: { throw SimulatedCrash() }
    )
    let interruptedImport = await interrupted.importPending(into: library)
    XCTAssertEqual(
      interruptedImport,
      ShareImportSummary(imported: 1, failed: 0, cleanupFailures: 1)
    )
    let interruptedSnapshot = await library.snapshot(sortedBy: .chronological)
    XCTAssertEqual(interruptedSnapshot.snips.count, 1)
    let pendingAfterCrash = await interrupted.pendingImportCount()
    XCTAssertEqual(pendingAfterCrash, 1)
    let recorded = events.withLock { $0 }
    XCTAssertEqual(recorded.count, 1)
    XCTAssertEqual(recorded.first?.operation, "share.import_cleanup")
    XCTAssertEqual(recorded.first?.errorCode, "other.UnknownError")
    XCTAssertEqual(recorded.first?.visibility, .background)
    let lines = recorded.map(\.line).joined()
    for privateValue in [request.content, request.requestID.uuidString, root.path] {
      XCTAssertFalse(lines.contains(privateValue))
    }

    let resumed = ShareImportStore(sharedRootURL: root)
    let resumedImport = await resumed.importPending(into: library)
    XCTAssertEqual(resumedImport, ShareImportSummary(imported: 0, failed: 0))
    let pendingAfterResume = await resumed.pendingImportCount()
    XCTAssertEqual(pendingAfterResume, 0)
    let resumedSnapshot = await library.snapshot(sortedBy: .chronological)
    XCTAssertEqual(resumedSnapshot.snips.count, 1)
  }

  private func importsCatalog(in root: URL) -> URL {
    root.appendingPathComponent("Share/destinations.json")
  }

  private func makeRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ShareImportStoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
}

private struct SimulatedCrash: Error {}

/// A saved library with one chosen list, and one share waiting for that list.
private struct ChosenListFixture {
  let root: URL
  let libraryRoot: URL
  let imports: ShareImportStore
  let request: ShareImportRequest

  var chosenListID: UUID { request.destinationListID }

  static func make(root: URL) async throws -> ChosenListFixture {
    let libraryRoot = root.appendingPathComponent("SyncModes", isDirectory: true)
    let update = try await SwiftDataSyncModePersistence(rootURL: libraryRoot).lazyActiveLibrary()
      .perform(.createList(name: "Reading", systemImage: "book"), sortedBy: .chronological)
    guard case .listCreated(let reading) = update.outcome else {
      throw SnipLibraryError.invalidList
    }
    let imports = ShareImportStore(sharedRootURL: root)
    let request = ShareImportRequest(content: "Shared text", destinationListID: reading.id)
    _ = try await imports.save(request)
    return ChosenListFixture(
      root: root, libraryRoot: libraryRoot, imports: imports, request: request
    )
  }

  /// Checks a freshly opened library, then that another import adds nothing.
  func assertSavedOnce(
    in listID: UUID, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let library = try SwiftDataSyncModePersistence(rootURL: libraryRoot).lazyActiveLibrary()
    let repeated = await imports.importPending(into: library)
    XCTAssertEqual(repeated, ShareImportSummary(imported: 0, failed: 0), file: file, line: line)
    let pending = await imports.pendingImportCount()
    XCTAssertEqual(pending, 0, file: file, line: line)
    let saved = try await library.checkedSnapshot(sortedBy: .chronological)
    XCTAssertEqual(saved.snips.map(\.requestID), [request.requestID], file: file, line: line)
    XCTAssertEqual(saved.snips.map(\.listID), [listID], file: file, line: line)
  }
}

/// Fails the first `count` checks, then lets the rest through.
private final class CountedFailures: Sendable {
  private let remaining: Mutex<Int>

  init(_ count: Int) { remaining = Mutex(count) }

  func check() throws {
    try remaining.withLock {
      guard $0 > 0 else { return }
      $0 -= 1
      throw SnipLibraryError.storeUnavailable
    }
  }
}
