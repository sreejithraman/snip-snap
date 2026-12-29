import Foundation
import SnipSnapTestSupport
import SwiftData
import XCTest

@testable import SnipSnapCore
@testable import SnipSnapPersistence

final class SnipRecoveryPersistenceTests: XCTestCase {
  private enum Crash: Error { case expected }

  func testAppAssemblyDiscardsUnfinishedEnableOnReopen() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let syncModeRoot = location.root.appendingPathComponent("SyncMode", isDirectory: true)
    let namespace = ICloudSyncNamespaceBinding(
      scope: "private",
      accountLineage: "account-a",
      generation: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
      zones: [ICloudSyncZoneBinding(name: "SnipSnap", ownerName: "owner-a")]
    )
    let persistence = try SwiftDataSyncModePersistence(rootURL: syncModeRoot)
    _ = try await persistence.beginTransition(to: .iCloudSync, namespace: namespace)
    let store = try SwiftDataSnipLibrary(storeURL: location.store)
    XCTAssertEqual(
      SyncModeActivationManifestReader.iCloudStartupState(atSyncModeRootURL: syncModeRoot),
      .settingUp(namespace)
    )

    let assembly = SnipLibraryAssembly(
      library: store,
      syncModeRootURL: syncModeRoot
    )

    XCTAssertNil(assembly.recoveryScope)
    XCTAssertEqual(
      SyncModeActivationManifestReader.iCloudStartupState(atSyncModeRootURL: syncModeRoot),
      .localOnly
    )
  }

  func testAppAssemblyDiscoveryIsReadOnlyAndFailsClosed() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let store = try SwiftDataSnipLibrary(storeURL: location.store)
    _ = try await store.perform(
      .add(
        content: "older root copy", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
        attachmentURLs: [], requestID: UUID(), now: Date(timeIntervalSince1970: 1)
      ),
      sortedBy: .manual
    )
    let missingRoot = location.root.appendingPathComponent("MissingSyncMode", isDirectory: true)

    let localOnly = SnipLibraryAssembly(library: store, syncModeRootURL: missingRoot)

    XCTAssertNil(localOnly.recoveryScope)
    XCTAssertFalse(localOnly.libraryUnavailable)
    XCTAssertFalse(FileManager.default.fileExists(atPath: missingRoot.path))

    let malformedRoot = location.root.appendingPathComponent("MalformedSyncMode", isDirectory: true)
    try FileManager.default.createDirectory(at: malformedRoot, withIntermediateDirectories: true)
    let manifestURL = malformedRoot.appendingPathComponent("activation.json")
    let manifestBytes = Data("{\"version\":2}".utf8)
    try manifestBytes.write(to: manifestURL)

    let malformed = SnipLibraryAssembly(library: store, syncModeRootURL: malformedRoot)

    // The library lives in sync mode now, so the root store is an older copy: show none of it.
    XCTAssertTrue(malformed.libraryUnavailable)
    XCTAssertNil(malformed.recoveryScope)
    XCTAssertNil(malformed.syncModeStore)
    let shown = await malformed.library.snapshot(sortedBy: .manual)
    XCTAssertEqual(shown.snips, [])
    do {
      _ = try await malformed.library.perform(
        .add(
          content: "lost write", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
          attachmentURLs: [], requestID: UUID(), now: Date(timeIntervalSince1970: 2)
        ),
        sortedBy: .manual
      )
      XCTFail("An unavailable library must refuse writes")
    } catch {}
    XCTAssertEqual(try Data(contentsOf: manifestURL), manifestBytes)
    let root = await store.snapshot(sortedBy: .manual)
    XCTAssertEqual(root.snips.map(\.content), ["older root copy"])
  }

  func testAppAssemblyRoutesLibraryCallsToTheActiveSyncModeStore() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let syncModeRoot = location.root.appendingPathComponent("SyncMode", isDirectory: true)
    let persistence = try SwiftDataSyncModePersistence(rootURL: syncModeRoot)
    let active = try await persistence.activeLibrary()
    _ = try await active.perform(
      .add(
        content: "active sync-mode value",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [],
        requestID: UUID(),
        now: Date(timeIntervalSince1970: 1)
      ),
      sortedBy: .manual
    )
    let original = try SwiftDataSnipLibrary(storeURL: location.store)
    _ = try await original.perform(
      .add(
        content: "wrong original value",
        origin: .quickEntry,
        source: nil,
        listID: SnipList.inbox.id,
        attachmentURLs: [],
        requestID: UUID(),
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )

    let assembly = SnipLibraryAssembly(
      library: original,
      syncModeRootURL: syncModeRoot
    )
    let snapshot = await assembly.library.snapshot(sortedBy: .manual)

    XCTAssertEqual(snapshot.snips.map(\.content), ["active sync-mode value"])
  }

  func testUseRecoveredRereadsCurrentAndChangesOnlyConflictingSnipFieldsAcrossReopen() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let scope = SnipRecoveryScope("private|account-a|generation-a")
    let otherList = SnipList(id: UUID(), name: "Other", systemImage: "folder", position: 1)
    let current = Snip(
      id: UUID(),
      requestID: UUID(),
      createdAt: Date(timeIntervalSince1970: 10),
      updatedAt: Date(timeIntervalSince1970: 20),
      content: "Server text",
      origin: .quickEntry,
      source: SnipSource(applicationName: "Server app"),
      listID: SnipList.inboxID,
      isDone: false
    )
    let recovered = Snip(
      id: UUID(),
      requestID: current.requestID,
      createdAt: current.createdAt,
      updatedAt: current.updatedAt,
      content: "Local text",
      origin: current.origin,
      source: SnipSource(applicationName: "Stale app"),
      listID: SnipList.inboxID,
      isDone: false
    )
    let item = RecoveredSnip(
      id: recovered.id,
      currentSnipID: current.id,
      recovered: recovered,
      conflictingFields: [.text]
    )

    do {
      let store = try SwiftDataSnipLibrary(storeURL: location.store)
      _ = try await store.perform(
        .createList(name: otherList.name, systemImage: otherList.systemImage),
        sortedBy: .manual
      )
      let listSnapshot = await store.snapshot(sortedBy: .manual)
      let storedList = try XCTUnwrap(
        listSnapshot.lists.first { $0.name == otherList.name }
      )
      _ = try await store.perform(.restore(snips: [current]), sortedBy: .manual)
      try await store.testStoreCloudConflict(
        namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue),
        key: "snip-text",
        reference: CloudEntityReference(kind: .snip, domainID: current.id),
        payload: Data("wire".utf8),
        recovery: .snip(item)
      )
      _ = try await store.perform(.setDone(ids: [current.id], done: true), sortedBy: .manual)
      _ = try await store.perform(
        .moveChronologically(ids: [current.id], to: storedList.id),
        sortedBy: .manual
      )
    }

    let reopened = try SwiftDataSnipLibrary(storeURL: location.store)
    let pending = try await reopened.recoverySnapshot(in: scope)
    XCTAssertEqual(pending.pendingSnips, [item])
    _ = try await reopened.resolveRecovery(item.id, in: scope, choice: .useRecovered)

    let resolved = await reopened.snapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(resolved.snips.first { $0.id == current.id })
    XCTAssertEqual(snip.content, "Local text")
    XCTAssertTrue(snip.isDone)
    XCTAssertNotEqual(snip.listID, SnipList.inboxID)
    XCTAssertEqual(snip.source?.applicationName, "Server app")
    let recoveryAfterResolution = try await reopened.recoverySnapshot(in: scope)
    let cloudAfterResolution = try await reopened.cloudFullStorageSnapshot(
      namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue)
    )
    XCTAssertTrue(recoveryAfterResolution.pendingSnips.isEmpty)
    XCTAssertTrue(cloudAfterResolution.conflicts.isEmpty)
  }

  /// A pinned snip can't be Done, so keeping the waiting Done version has to unpin it.
  func testKeepCurrentKeepsAWaitingDoneVersionOfAPinnedSnip() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let scope = SnipRecoveryScope("private|account-a|generation-a")
    let recovered = Snip(content: "Shared", origin: .quickEntry)
    do {
      let store = try SwiftDataSnipLibrary(storeURL: location.store)
      let seed = Snip(content: "Shared", origin: .quickEntry)
      _ = try await store.perform(.restore(snips: [seed]), sortedBy: .manual)
      let pinned = try await store.perform(.setPinned(ids: [seed.id], pinned: true), sortedBy: .manual)
      let current = try XCTUnwrap(pinned.snapshot.snips.first)
      XCTAssertTrue(current.isPinned)
      let reference = CloudEntityReference(kind: .snip, domainID: current.id)
      let review = RecoveredSnip(
        id: recovered.id, currentSnipID: current.id, recovered: recovered, conflictingFields: [.done])
      try await store.testStoreCloudConflict(
        namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue), key: "waiting-done",
        reference: reference, payload: Data("wire".utf8), recovery: .snip(review))

      var incoming = current
      incoming.pinnedAt = nil
      incoming.isDone = true
      incoming.doneAt = Date(timeIntervalSince1970: 30)
      incoming.listID = UUID()
      let context = try makeContext(location.store)
      context.insert(StoredCloudEntityRecord(
        namespaceKey: scope.rawValue,
        value: CloudAcceptedEntityInput(
          reference: reference,
          identity: CloudTextStorageIdentity(
            zoneName: "SnipSnap", ownerName: "owner", recordName: "waiting"),
          schemaVersion: 1, acceptedData: Data(), presenceData: Data(), shadowData: Data(),
          systemFields: Data(), dependencyListID: incoming.listID),
        isDeferred: true,
        deferredMutationData: try JSONEncoder().encode(CloudDeferredLocalMutation(
          precondition: .exactSnip(CloudLocalSnipMutation(current)),
          mutation: .upsertSnip(CloudLocalSnipMutation(incoming))))))
      try context.save()
    }

    let reopened = try SwiftDataSnipLibrary(storeURL: location.store)
    _ = try await reopened.resolveRecovery(recovered.id, in: scope, choice: .keepCurrent)
    let resolved = try await reopened.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(resolved.snips.first)
    XCTAssertTrue(snip.isDone)
    XCTAssertFalse(snip.isPinned)
    XCTAssertEqual(snip.doneAt, Date(timeIntervalSince1970: 30))
    let row = try XCTUnwrap(makeContext(location.store).fetch(FetchDescriptor<StoredCloudEntityRecord>()).first)
    let waiting = try JSONDecoder().decode(
      CloudDeferredLocalMutation.self, from: XCTUnwrap(row.deferredMutationData))
    guard case .upsertSnip(let change) = waiting.mutation else { return XCTFail("Expected the waiting change") }
    XCTAssertTrue(change.isDone)
  }

  private func makeContext(_ storeURL: URL) throws -> ModelContext {
    let schema = Schema(versionedSchema: SnipSnapSchemaV10.self)
    return ModelContext(try ModelContainer(
      for: schema, migrationPlan: SnipSnapSchemaMigrationPlan.self,
      configurations: [ModelConfiguration(
        "SnipSnapLocal", schema: schema, url: storeURL, cloudKitDatabase: .none)]))
  }

  func testKeepBothPromotesOnceAndKeepsRecoveredBadgeLinkAndFieldProvenance() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let scope = SnipRecoveryScope("private|account-a|generation-a")
    let current = Snip(content: "Current", origin: .quickEntry)
    let recovered = Snip(
      id: UUID(),
      requestID: UUID(),
      createdAt: current.createdAt,
      content: "Recovered",
      origin: .quickEntry,
      listID: UUID()
    )
    let item = RecoveredSnip(
      id: recovered.id,
      currentSnipID: current.id,
      recovered: recovered,
      conflictingFields: [.text, .done]
    )
    let store = try SwiftDataSnipLibrary(storeURL: location.store)
    _ = try await store.perform(.restore(snips: [current]), sortedBy: .manual)
    try await store.testStoreCloudConflict(
      namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue),
      key: "keep-both",
      reference: CloudEntityReference(kind: .snip, domainID: current.id),
      payload: Data("wire".utf8),
      recovery: .snip(item)
    )

    _ = try await store.resolveRecovery(item.id, in: scope, choice: .keepBoth)
    let library = await store.snapshot(sortedBy: .manual)
    XCTAssertEqual(Set(library.snips.map(\.id)), [current.id, recovered.id])
    let after = try await store.recoverySnapshot(in: scope)
    XCTAssertTrue(after.pendingSnips.isEmpty)
    let promotedReview = try XCTUnwrap(after.promotedSnips.first)
    XCTAssertEqual(after.promotedSnips.count, 1)
    XCTAssertEqual(promotedReview.state, .promoted)
    XCTAssertEqual(promotedReview.recovered, library.snips.first { $0.id == recovered.id })
    XCTAssertEqual(promotedReview.recovered.listID, SnipList.inboxID)
    XCTAssertEqual(after.promotedSnips.first?.currentSnipID, current.id)
    XCTAssertEqual(after.promotedSnips.first?.conflictingFields, [.text, .done])

    await assertRecoveryError(.recoveryChanged) {
      _ = try await store.resolveRecovery(item.id, in: scope, choice: .keepBoth)
    }
    let afterDuplicate = await store.snapshot(sortedBy: .manual)
    XCTAssertEqual(afterDuplicate.snips.count, 2)
  }

  func testPruneKeepsFilesOfAPendingRecoveryUntilItIsSettled() async throws {
    for choice in [SnipRecoveryChoice.keepBoth, .keepCurrent] {
      let location = temporaryStore()
      defer { try? FileManager.default.removeItem(at: location.root) }
      let source = location.root.appendingPathComponent("note.txt")
      try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
      try Data("note".utf8).write(to: source)
      let scope = SnipRecoveryScope("private|account-a|generation-a")
      let store = try SwiftDataSnipLibrary(storeURL: location.store)
      let added = try await store.perform(
        .add(
          content: "Current", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
          attachmentURLs: [source], requestID: UUID(), now: Date(timeIntervalSince1970: 1)
        ),
        sortedBy: .manual
      )
      let current = try XCTUnwrap(added.snapshot.snips.first)
      let attachment = try XCTUnwrap(current.attachments.first)
      let recoveredID = UUID()
      try await store.testStoreCloudConflict(
        namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue),
        key: "attachment",
        reference: CloudEntityReference(kind: .snip, domainID: current.id),
        payload: Data("wire".utf8),
        recovery: .snip(RecoveredSnip(
          id: recoveredID,
          currentSnipID: current.id,
          recovered: Snip(
            id: recoveredID, content: "Recovered", origin: .quickEntry,
            attachments: current.attachments
          ),
          conflictingFields: [.text]
        ))
      )
      let file = try await store.attachmentURL(relativePath: attachment.relativePath)

      let edited = try await store.performWithResult(
        sortedBy: .manual, onlyIn: nil, retainingAttachments: { _ in [] }
      ) { _ in
        .editAttachments(
          snipID: current.id, content: "Current", edits: [], expectedUpdatedAt: nil,
          now: Date(timeIntervalSince1970: 2)
        )
      }
      XCTAssertTrue(edited.didChange)
      XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

      // Reads leave out a review without its text, so its file looks unused.
      let events = "ZSTOREDCLOUDRECOVERYEVENT"
      for column in ["ZID", "ZNAMESPACEKEY", "ZEVENTKEY"] {
        let value = try XCTUnwrap(
          StoreDump.strings(location.store, "SELECT quote(\(column)) FROM \(events)").first)
        try StoreSQL.run(["UPDATE \(events) SET \(column) = NULL"], on: location.store)
        let damaged = try SwiftDataSnipLibrary(storeURL: location.store)
        _ = try await damaged.perform(.pruneAttachments(retaining: []), sortedBy: .manual)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), column)
        try StoreSQL.run(["UPDATE \(events) SET \(column) = \(value)"], on: location.store)
        print("Prune checked: \(column)")
      }

      _ = try await store.resolveRecovery(recoveredID, in: scope, choice: choice)
      _ = try await store.perform(.pruneAttachments(retaining: []), sortedBy: .manual)
      XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), choice == .keepBoth)

      _ = try await store.perform(.delete(ids: [recoveredID]), sortedBy: .manual)
      _ = try await store.perform(.pruneAttachments(retaining: []), sortedBy: .manual)
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
  }

  func testResolutionReusesOrRemovesTheProvisionalRecoveredSnipFromReenable() async throws {
    let scope = SnipRecoveryScope("private|account-a|generation-a")
    let current = Snip(content: "Server", origin: .quickEntry)
    let recovered = Snip(
      id: UUID(),
      requestID: UUID(),
      createdAt: current.createdAt,
      content: "Local",
      origin: .quickEntry
    )
    let item = RecoveredSnip(
      id: recovered.id,
      currentSnipID: current.id,
      recovered: recovered,
      conflictingFields: [.text]
    )

    for choice in [SnipRecoveryChoice.keepBoth, .useRecovered, .keepCurrent] {
      let location = temporaryStore()
      defer { try? FileManager.default.removeItem(at: location.root) }
      let store = try SwiftDataSnipLibrary(storeURL: location.store)
      _ = try await store.perform(
        .restore(snips: [current, recovered]),
        sortedBy: .manual
      )
      try await store.testStoreCloudConflict(
        namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue),
        key: "reenable-\(String(describing: choice))",
        reference: CloudEntityReference(kind: .snip, domainID: current.id),
        payload: Data("wire".utf8),
        recovery: .snip(item)
      )

      _ = try await store.resolveRecovery(item.id, in: scope, choice: choice)
      let library = await store.snapshot(sortedBy: .manual)
      let review = try await store.recoverySnapshot(in: scope)
      let conflicts = try await store.cloudFullStorageSnapshot(namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue))
      XCTAssertTrue(review.pendingSnips.isEmpty)
      XCTAssertTrue(conflicts.conflicts.isEmpty)

      if choice == .keepBoth {
        XCTAssertEqual(Set(library.snips.map(\.id)), [current.id, recovered.id])
        XCTAssertEqual(review.promotedSnips, [item.promoted()])
      } else {
        XCTAssertEqual(library.snips.map(\.id), [current.id])
        XCTAssertTrue(review.promotedSnips.isEmpty)
        let resolvedCurrent = try XCTUnwrap(library.snips.first)
        XCTAssertEqual(
          resolvedCurrent.content,
          choice == .useRecovered ? recovered.content : current.content
        )
      }
    }
  }

  func testListEditChangesOnlyConflictingFieldsAndNeverChangesMembership() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let scope = SnipRecoveryScope("private|account-a|generation-a")
    let store = try SwiftDataSnipLibrary(storeURL: location.store)
    let created = try await store.perform(
      .createList(name: "Server name", systemImage: "server.rack"),
      sortedBy: .manual
    )
    guard case .listCreated(let current) = created.outcome else {
      return XCTFail("Expected a List")
    }
    let member = Snip(content: "Member", origin: .quickEntry, listID: current.id)
    _ = try await store.perform(.restore(snips: [member]), sortedBy: .manual)
    var recoveredList = current
    recoveredList.name = "Local name"
    recoveredList.systemImage = "folder"
    let item = RecoveredListEdit(
      id: UUID(),
      currentListID: current.id,
      recovered: recoveredList,
      conflictingFields: [.name]
    )
    try await store.testStoreCloudConflict(
      namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue),
      key: "list-name",
      reference: CloudEntityReference(kind: .list, domainID: current.id),
      payload: Data("wire".utf8),
      recovery: .list(item)
    )
    var custom = recoveredList
    custom.name = "Chosen name"
    custom.systemImage = "star"

    _ = try await store.resolveRecovery(item.id, in: scope, choice: .editList(custom))
    let snapshot = await store.snapshot(sortedBy: .manual)
    XCTAssertEqual(snapshot.lists.first { $0.id == current.id }?.name, "Chosen name")
    XCTAssertEqual(snapshot.lists.first { $0.id == current.id }?.systemImage, "server.rack")
    XCTAssertEqual(snapshot.snips.first { $0.id == member.id }?.listID, current.id)
    let recoveryAfterEdit = try await store.recoverySnapshot(in: scope)
    XCTAssertTrue(recoveryAfterEdit.pendingLists.isEmpty)
  }

  func testListColorRecoveryChangesOnlyColor() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let scope = SnipRecoveryScope("private|account-a|generation-a")
    let store = try SwiftDataSnipLibrary(storeURL: location.store)
    let created = try await store.perform(
      .createList(name: "Server name", systemImage: "server.rack"),
      sortedBy: .manual
    )
    guard case .listCreated(let current) = created.outcome else {
      return XCTFail("Expected a List")
    }
    let member = Snip(content: "Member", origin: .quickEntry, listID: current.id)
    _ = try await store.perform(.restore(snips: [member]), sortedBy: .manual)
    var recoveredList = current
    recoveredList.name = "Local name"
    recoveredList.systemImage = "folder"
    recoveredList.color = .blue
    let item = RecoveredListEdit(
      id: UUID(),
      currentListID: current.id,
      recovered: recoveredList,
      conflictingFields: [.color]
    )
    try await store.testStoreCloudConflict(
      namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue),
      key: "list-name",
      reference: CloudEntityReference(kind: .list, domainID: current.id),
      payload: Data("wire".utf8),
      recovery: .list(item)
    )
    var custom = recoveredList
    custom.name = "Chosen name"
    custom.systemImage = "star"
    custom.color = .violet

    _ = try await store.resolveRecovery(item.id, in: scope, choice: .editList(custom))
    let snapshot = await store.snapshot(sortedBy: .manual)
    XCTAssertEqual(snapshot.lists.first { $0.id == current.id }?.name, "Server name")
    XCTAssertEqual(snapshot.lists.first { $0.id == current.id }?.systemImage, "server.rack")
    XCTAssertEqual(snapshot.lists.first { $0.id == current.id }?.color, .violet)
    XCTAssertEqual(snapshot.snips.first { $0.id == member.id }?.listID, current.id)
    let recoveryAfterEdit = try await store.recoverySnapshot(in: scope)
    XCTAssertTrue(recoveryAfterEdit.pendingLists.isEmpty)
  }

  func testResolutionRollsBackFieldChangeAndExactConflictDeletionOnWriteFailure() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let scope = SnipRecoveryScope("private|account-a|generation-a")
    let current = Snip(content: "Current", origin: .quickEntry)
    let recovered = Snip(id: UUID(), content: "Recovered", origin: .quickEntry)
    let item = RecoveredSnip(
      id: recovered.id,
      currentSnipID: current.id,
      recovered: recovered,
      conflictingFields: [.text]
    )
    do {
      let store = try SwiftDataSnipLibrary(storeURL: location.store)
      _ = try await store.perform(.restore(snips: [current]), sortedBy: .manual)
      try await store.testStoreCloudConflict(
        namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue),
        key: "atomic",
        reference: CloudEntityReference(kind: .snip, domainID: current.id),
        payload: Data("wire".utf8),
        recovery: .snip(item)
      )
    }

    let failing = try SwiftDataSnipLibrary(
      storeURL: location.store,
      afterMutationBeforeSave: { throw Crash.expected }
    )
    do {
      _ = try await failing.resolveRecovery(item.id, in: scope, choice: .useRecovered)
      XCTFail("Expected injected write failure")
    } catch {
      XCTAssertTrue(error is Crash)
    }

    let reopened = try SwiftDataSnipLibrary(storeURL: location.store)
    let localAfterFailure = await reopened.snapshot(sortedBy: .manual)
    let recoveryAfterFailure = try await reopened.recoverySnapshot(in: scope)
    let cloudAfterFailure = try await reopened.cloudFullStorageSnapshot(namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue))
    XCTAssertEqual(localAfterFailure.snips.first?.content, "Current")
    XCTAssertEqual(recoveryAfterFailure.pendingSnips, [item])
    XCTAssertEqual(cloudAfterFailure.conflicts.map(\.key), ["atomic"])
  }

  func testASavedChoiceSucceedsWhenTheStoreCannotBeReadAfterwards() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let scope = SnipRecoveryScope("private|account-a|generation-a")
    let current = Snip(content: "Current", origin: .quickEntry)
    let recovered = Snip(id: UUID(), content: "Recovered", origin: .quickEntry)
    let item = RecoveredSnip(
      id: recovered.id, currentSnipID: current.id, recovered: recovered, conflictingFields: [.text])
    let url = location.store
    do {
      let store = try SwiftDataSnipLibrary(storeURL: url)
      _ = try await store.perform(.restore(snips: [current]), sortedBy: .manual)
      try await store.testStoreCloudConflict(
        namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue), key: "saved",
        reference: CloudEntityReference(kind: .snip, domainID: current.id), payload: Data("wire".utf8),
        recovery: .snip(item))
    }

    let store = try SwiftDataSnipLibrary(
      storeURL: url,
      afterMutationBeforeSave: { try StoreSQL.duplicateFirstRow(of: "ZSTOREDLISTRECORD", on: url) }
    )
    let saved = try await store.resolveRecovery(item.id, in: scope, choice: .useRecovered)
    XCTAssertEqual(saved.snips.map(\.content), ["Recovered"])
    do {
      _ = try await store.checkedSnapshot(sortedBy: .manual)
      XCTFail("The store must be unreadable for this test")
    } catch SnipLibraryError.invalidStore {}

    try StoreSQL.removeLastRow(of: "ZSTOREDLISTRECORD", on: url)
    let read = try await store.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(read.snips.map(\.content), ["Recovered"])
    let recovery = try await store.recoverySnapshot(in: scope)
    XCTAssertEqual(recovery, .empty)
  }

  func testARowThatLosesItsIDIsRefusedByAChoiceAndAnImport() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let scope = SnipRecoveryScope("private|account-a|generation-a")
    let current = Snip(content: "Current", origin: .quickEntry)
    let recovered = Snip(id: UUID(), content: "Recovered", origin: .quickEntry)
    let item = RecoveredSnip(
      id: recovered.id, currentSnipID: current.id, recovered: recovered, conflictingFields: [.text])
    let store = try SwiftDataSnipLibrary(storeURL: location.store)
    _ = try await store.perform(.restore(snips: [current]), sortedBy: .manual)
    try await store.testStoreCloudConflict(
      namespaceKey: CloudSyncNamespaceKey(rawValue: scope.rawValue), key: "damaged",
      reference: CloudEntityReference(kind: .snip, domainID: current.id), payload: Data("wire".utf8),
      recovery: .snip(item))
    let target = try await store.transferSnapshot(revision: 0)
    let plan = try SnipLibraryTransferPlanner.plan(source: target, target: target, transitionID: UUID())
    try StoreSQL.run(["UPDATE ZSTOREDSNIPRECORD SET ZLISTID = NULL"], on: location.store)
    let rows = try StoreSQL.rows(on: location.store)

    let steps: [(String, () async throws -> Void)] = [
      ("choice", { _ = try await store.resolveRecovery(item.id, in: scope, choice: .useRecovered) }),
      ("import", { _ = try await store.applyTransferPlan(plan) }),
    ]
    for (name, run) in steps {
      do {
        try await run()
        XCTFail("\(name) must be refused")
      } catch { XCTAssertEqual(error as? SnipLibraryError, .invalidStore, name) }
      XCTAssertEqual(try StoreSQL.rows(on: location.store), rows, name)
    }
  }

  func testRecoverySnapshotsStayNamespaceScopedAndMissingCurrentDoesNotConsumeRecovery() async throws {
    let location = temporaryStore()
    defer { try? FileManager.default.removeItem(at: location.root) }
    let firstScope = SnipRecoveryScope("private|account-a|generation-a")
    let secondScope = SnipRecoveryScope("private|account-b|generation-a")
    let current = Snip(content: "Current", origin: .quickEntry)
    let firstRecovered = Snip(id: UUID(), content: "First", origin: .quickEntry)
    let first = RecoveredSnip(
      id: firstRecovered.id,
      currentSnipID: current.id,
      recovered: firstRecovered,
      conflictingFields: [.text]
    )
    let secondRecovered = Snip(id: UUID(), content: "Second", origin: .quickEntry)
    let second = RecoveredSnip(
      id: secondRecovered.id,
      currentSnipID: current.id,
      recovered: secondRecovered,
      conflictingFields: [.text]
    )
    let store = try SwiftDataSnipLibrary(storeURL: location.store)
    _ = try await store.perform(.restore(snips: [current]), sortedBy: .manual)
    try await store.testStoreCloudConflict(
      namespaceKey: CloudSyncNamespaceKey(rawValue: firstScope.rawValue),
      key: "first",
      reference: CloudEntityReference(kind: .snip, domainID: current.id),
      payload: Data("first".utf8),
      recovery: .snip(first)
    )
    try await store.testStoreCloudConflict(
      namespaceKey: CloudSyncNamespaceKey(rawValue: secondScope.rawValue),
      key: "second",
      reference: CloudEntityReference(kind: .snip, domainID: current.id),
      payload: Data("second".utf8),
      recovery: .snip(second)
    )
    let firstSnapshot = try await store.recoverySnapshot(in: firstScope)
    let secondSnapshot = try await store.recoverySnapshot(in: secondScope)
    XCTAssertEqual(firstSnapshot.pendingSnips, [first])
    XCTAssertEqual(secondSnapshot.pendingSnips, [second])

    _ = try await store.perform(.delete(ids: [current.id]), sortedBy: .manual)
    await assertRecoveryError(.snipNotFound) {
      _ = try await store.resolveRecovery(first.id, in: firstScope, choice: .useRecovered)
    }
    let firstAfterMissing = try await store.recoverySnapshot(in: firstScope)
    let cloudAfterMissing = try await store.cloudFullStorageSnapshot(
      namespaceKey: CloudSyncNamespaceKey(rawValue: firstScope.rawValue)
    )
    XCTAssertEqual(firstAfterMissing.pendingSnips, [first])
    XCTAssertEqual(cloudAfterMissing.conflicts.map(\.key), ["first"])
  }

  private func assertRecoveryError(
    _ expected: SnipLibraryError,
    operation: () async throws -> Void
  ) async {
    do {
      try await operation()
      XCTFail("Expected \(expected)")
    } catch {
      XCTAssertEqual(error as? SnipLibraryError, expected)
    }
  }

  private func temporaryStore() -> (root: URL, store: URL) {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("SnipRecoveryPersistenceTests-\(UUID().uuidString)", isDirectory: true)
    return (root, root.appendingPathComponent("snips.store"))
  }
}
