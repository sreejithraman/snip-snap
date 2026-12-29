import Foundation
import SnipSnapCore
import XCTest
@testable import SnipSnapPersistence

final class ManagedLibraryRecoveryTests: XCTestCase {
  func testAppAssemblyShowsStoredRecoveredSnipsAndListsThroughSession() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let modeRoot = root.appendingPathComponent("SyncMode")
    let persistence = try SwiftDataSyncModePersistence(rootURL: modeRoot)
    let namespace = self.namespace()
    try await persistence.seedEmptyActiveStore(namespace: namespace)
    let scope = SnipRecoveryScope(namespace.namespaceKey.rawValue)
    let fixture = try await seedRecoveries(in: persistence, scope: scope)
    let fallback = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("fallback.store"))
    let assembly = SnipLibraryAssembly(library: fallback, syncModeRootURL: modeRoot)
    let session = SavedSnipsSession(library: assembly.library, recoveryScope: assembly.recoveryScope)

    let recovery = try await session.checkedRecovery()
    XCTAssertEqual(recovery.pendingSnips, [fixture.snipRecovery])
    XCTAssertEqual(recovery.pendingLists, [fixture.listRecovery])
    let state = try await session.state(sortedBy: .chronological)
    XCTAssertEqual(state.library.snips.map(\.content), ["Current"])
    XCTAssertEqual(state.recovery, recovery)
  }

  func testManagedSessionResolvesGuardedSnipAndListInLocalAndSyncStores() async throws {
    for useCloud in [false, true] {
      let root = temporaryRoot()
      defer { try? FileManager.default.removeItem(at: root) }
      let persistence = try SwiftDataSyncModePersistence(rootURL: root)
      let namespace = self.namespace()
      if useCloud { try await persistence.seedEmptyActiveStore(namespace: namespace) }
      let scope = SnipRecoveryScope(namespace.namespaceKey.rawValue)
      let fixture = try await seedRecoveries(in: persistence, scope: scope)
      let library = try await persistence.activeLibrary()
      let session = SavedSnipsSession(library: library, recoveryScope: scope)

      let snipState = try await session.resolveRecovery(
        fixture.snipRecovery.id, choice: .useRecovered,
        expectation: .init(record: .snip(fixture.snipRecovery), currentSnip: fixture.current),
        sortedBy: .chronological)
      let resolvedSnip = try XCTUnwrap(snipState?.library.snips.first)
      XCTAssertEqual(resolvedSnip.content, "Recovered")
      XCTAssertEqual(resolvedSnip.isDone, true)
      XCTAssertEqual(resolvedSnip.listID, fixture.list.id)
      XCTAssertEqual(snipState?.recovery.pendingSnips, [])
      XCTAssertEqual(snipState?.recovery.pendingLists, [fixture.listRecovery])

      let listState = try await session.resolveRecovery(
        fixture.listRecovery.id, choice: .useRecovered,
        expectation: .init(record: .list(fixture.listRecovery), currentList: fixture.list),
        sortedBy: .chronological)
      XCTAssertEqual(listState?.library.lists.first { $0.id == fixture.list.id }?.name, "Recovered list")
      XCTAssertEqual(listState?.library.snips.first?.listID, fixture.list.id)
      XCTAssertEqual(listState?.recovery, .empty)

      let reopened = try SwiftDataSyncModePersistence(rootURL: root)
      let persisted = try await reopened.activeLibrary()
      let persistedRecovery = try await persisted.recoverySnapshot(in: scope)
      let persistedLibrary = try await persisted.checkedSnapshot(sortedBy: .chronological)
      XCTAssertEqual(persistedRecovery, .empty)
      XCTAssertEqual(persistedLibrary.snips.first?.content, "Recovered")
      XCTAssertEqual(persistedLibrary.lists.first { $0.id == fixture.list.id }?.name, "Recovered list")
    }
  }

  func testTurningSyncBackOnAfterAResetKeepsAFileOnlyAPendingReviewUses() async throws {
    let change = try await syncOnAfterAReset()

    try await change.swap()
    try await change.persistence.finishTransition()
    try await change.persistence.cleanupRetiredStores()

    let oldStore = await change.persistence.store(id: change.transition.sourceStoreID)
    XCTAssertNil(oldStore)
    let kept = try await change.keepBoth(in: change.persistence)
    XCTAssertEqual(kept, Data("note".utf8))
  }

  func testTurningSyncBackOnAfterAResetFinishesWhenAPendingReviewsFileIsGone() async throws {
    let change = try await syncOnAfterAReset(sourceKeepsFiles: false)

    try await change.swap()
    try await change.persistence.finishTransition()

    let finished = try await change.persistence.snapshot()
    XCTAssertNil(finished.transition)
  }

  func testRelaunchKeepsTheOldStoreWhileAPendingReviewsFileIsCutShort() async throws {
    let change = try await syncOnAfterAReset()
    try await change.swap()
    try Data().write(to: change.newFile)

    let damaged = try SwiftDataSyncModePersistence(rootURL: change.root)
    let pending = try await damaged.snapshot()
    XCTAssertEqual(pending.transition?.phase, .swapped)
    XCTAssertEqual(pending.attentionReason, .storageFailure)
    XCTAssertEqual(try Data(contentsOf: change.oldFile), Data("note".utf8))

    try Data("note".utf8).write(to: change.newFile)
    let repaired = try SwiftDataSyncModePersistence(rootURL: change.root)
    let finished = try await repaired.snapshot()
    XCTAssertNil(finished.transition)
    XCTAssertFalse(FileManager.default.fileExists(atPath: change.oldFile.path))
    let kept = try await change.keepBoth(in: repaired)
    XCTAssertEqual(kept, Data("note".utf8))
  }

  func testTurningSyncBackOnAfterAResetReusesTheSameFileButRefusesAnother() async throws {
    // iCloud can already have the attachment. A restored one keeps its first path in the old store.
    for path in [nil, "restored/note.txt"] {
      let same = try await syncOnAfterAReset(reviewUses: path, newStoreHas: Data("note".utf8))
      try await same.swap()
      try await same.persistence.finishTransition()
      let kept = try await same.keepBoth(in: same.persistence)
      XCTAssertEqual(kept, Data("note".utf8))

      do {
        _ = try await syncOnAfterAReset(reviewUses: path, newStoreHas: Data("else".utf8))
        XCTFail("The review must not end up with another file's contents.")
      } catch let SnipLibraryError.transferConflict(conflict) {
        guard case .attachmentIdentity = conflict else { return XCTFail("\(conflict)") }
      }
    }
  }

  private struct ResetChange {
    let root: URL
    let persistence: SwiftDataSyncModePersistence
    let transition: SyncModeTransition
    let revision: UInt64
    let scope: SnipRecoveryScope
    let recoveredID: UUID
    let attachmentID: UUID
    let oldFile: URL
    let newFile: URL

    func swap() async throws {
      try await persistence.swapPointer(transitionID: transition.id, sourceRevision: revision)
    }

    func keepBoth(in persistence: SwiftDataSyncModePersistence) async throws -> Data {
      let resolved = try await persistence.activeLibrary().resolveRecovery(
        recoveredID, in: scope, choice: .keepBoth)
      return try Data(contentsOf: XCTUnwrap(resolved.attachmentURLs[attachmentID]))
    }
  }

  /// Merges a library kept after a reset, whose pending review holds the only use of a file.
  private func syncOnAfterAReset(
    sourceKeepsFiles: Bool = true, reviewUses reviewPath: String? = nil,
    newStoreHas existing: Data? = nil
  ) async throws -> ResetChange {
    let root = temporaryRoot()
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    let old = namespace()
    try await persistence.seedEmptyActiveStore(namespace: old)
    let file = root.appendingPathComponent("note.txt")
    try Data("note".utf8).write(to: file)
    let sourceID = try await persistence.snapshot().activeStore.id
    let source = try await persistence.libraryForTransition(storeID: sourceID)
    let added = try await source.perform(
      .add(
        content: "Current", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
        attachmentURLs: [file], requestID: UUID(), now: Date()),
      sortedBy: .manual)
    let current = try XCTUnwrap(added.snapshot.snips.first)
    let attachment = try XCTUnwrap(current.attachments.first)
    var reviewed = attachment
    reviewed.relativePath = reviewPath ?? attachment.relativePath
    let oldFile = try await source.attachmentURL(relativePath: reviewed.relativePath)
    if reviewPath != nil {
      try FileManager.default.createDirectory(
        at: oldFile.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("note".utf8).write(to: oldFile)
    }
    let recovered = Snip(content: "Recovered", origin: .quickEntry, attachments: [reviewed])
    try await source.testStoreCloudConflict(
      namespaceKey: old.namespaceKey, key: "attachment",
      reference: .init(kind: .snip, domainID: current.id), payload: Data("wire".utf8),
      recovery: .snip(RecoveredSnip(
        id: recovered.id, currentSnipID: current.id, recovered: recovered, conflictingFields: [.text])))
    _ = try await source.perform(
      .editAttachments(
        snipID: current.id, content: "Current", edits: [], expectedUpdatedAt: nil, now: Date()),
      sortedBy: .manual)
    if !sourceKeepsFiles {
      try FileManager.default.removeItem(
        at: oldFile.deletingLastPathComponent().deletingLastPathComponent())
    }
    try await persistence.keepCloudCacheLocally(
      storeID: sourceID, namespace: old, reason: .namespaceChanged)

    let new = namespace()
    let transition = try await persistence.beginTransition(to: .iCloudSync, namespace: new)
    let candidateStore = await persistence.store(id: transition.candidateStoreID)
    let candidate = try XCTUnwrap(candidateStore)
    let newFiles = SwiftDataSnipLibrary.attachmentRootURL(
      forStoreURL: root.appendingPathComponent(candidate.relativeRoot)
        .appendingPathComponent("snips.store"))
    let newFile = newFiles.appendingPathComponent(reviewed.relativePath)
    if let existing {
      let file = newFiles.appendingPathComponent(attachment.relativePath)
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try existing.write(to: file)
      let snip = Snip(content: "From iCloud", origin: .quickEntry, attachments: [attachment])
      let library = try await persistence.libraryForTransition(storeID: candidate.id)
      _ = try await library.perform(.restore(snips: [snip]), sortedBy: .manual)
    }
    let snapshot = try await persistence.sourceSnapshot(for: transition)
    _ = try await persistence.mergeCandidate(snapshot, for: transition)
    try await persistence.markCandidateMerged(transitionID: transition.id)
    return ResetChange(
      root: root, persistence: persistence, transition: transition, revision: snapshot.revision,
      scope: SnipRecoveryScope(new.namespaceKey.rawValue), recoveredID: recovered.id,
      attachmentID: attachment.id, oldFile: oldFile, newFile: newFile)
  }

  func testASavedChoiceSucceedsWhenTheLibraryCannotBeReadAgain() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let fault = RecoveryReadFault()
    let persistence = try SwiftDataSyncModePersistence(rootURL: root, readHook: { try await fault.check() })
    let namespace = self.namespace()
    try await persistence.seedEmptyActiveStore(namespace: namespace)
    let scope = SnipRecoveryScope(namespace.namespaceKey.rawValue)
    let fixture = try await seedRecoveries(in: persistence, scope: scope)
    let older = Snip(
      createdAt: fixture.current.createdAt.addingTimeInterval(-60), content: "Older",
      origin: .quickEntry, listID: fixture.list.id, isDone: true)
    _ = try await fixture.store.perform(.restore(snips: [older]), sortedBy: .chronological)
    let library = try await persistence.activeLibrary()
    let session = SavedSnipsSession(library: library, recoveryScope: scope)

    await fault.setFailing(true)
    let saved = try await session.resolveRecovery(
      fixture.snipRecovery.id, choice: .keepCurrent, sortedBy: .oldestFirst)
    XCTAssertEqual(saved?.library.snips.map(\.content), ["Older", "Current"])

    await fault.setFailing(false)
    let read = try await session.state(sortedBy: .oldestFirst)
    XCTAssertEqual(read.library, saved?.library)
    XCTAssertEqual(read.recovery.pendingSnips, [])
    XCTAssertEqual(read.recovery.pendingLists, [fixture.listRecovery])
  }

  func testRecoveryReadFailureIsReportedAndLaterRecoveryReadClearsOnlyReadAttention() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let fault = RecoveryReadFault()
    let persistence = try SwiftDataSyncModePersistence(rootURL: root, readHook: { try await fault.check() })
    let scope = SnipRecoveryScope("managed-read-health")
    let fixture = try await seedRecoveries(in: persistence, scope: scope)
    let library = try await persistence.activeLibrary()
    let session = SavedSnipsSession(library: library, recoveryScope: scope)
    await fault.setFailing(true)

    do {
      _ = try await session.checkedRecovery()
      XCTFail("A recovery read failure must reach the caller")
    } catch RecoveryReadFault.Failure.injected {}
    let failed = try await persistence.snapshot()
    XCTAssertEqual(failed.attentionReason, .storeReadFailed)

    await fault.setFailing(false)
    let recovered = try await session.checkedRecovery()
    XCTAssertEqual(recovered.pendingSnips, [fixture.snipRecovery])
    XCTAssertEqual(recovered.pendingLists, [fixture.listRecovery])
    let healthy = try await persistence.snapshot()
    XCTAssertNil(healthy.attentionReason)

    try await persistence.recordAttention(.storageFailure)
    await fault.setFailing(true)
    do {
      _ = try await session.checkedRecovery()
      XCTFail("An existing attention reason must not hide a read failure")
    } catch RecoveryReadFault.Failure.injected {}
    await fault.setFailing(false)
    _ = try await session.checkedRecovery()
    let otherAttention = try await persistence.snapshot()
    XCTAssertEqual(otherAttention.attentionReason, .storageFailure)
  }

  func testGuardedResolutionRejectsEditDuringAdmissionWithoutConsumingRecovery() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let edit = RecoveryAdmissionEdit()
    let persistence = try SwiftDataSyncModePersistence(rootURL: root, writeHook: { point in
      if point == .beforeLibraryWrite { try await edit.apply() }
    })
    let scope = SnipRecoveryScope("managed-stale-guard")
    let fixture = try await seedRecoveries(in: persistence, scope: scope)
    let library = try await persistence.activeLibrary()
    let session = SavedSnipsSession(library: library, recoveryScope: scope)
    await edit.prepare(store: fixture.store, snipID: fixture.current.id)

    do {
      _ = try await session.resolveRecovery(
        fixture.snipRecovery.id, choice: .useRecovered,
        expectation: .init(record: .snip(fixture.snipRecovery), currentSnip: fixture.current),
        sortedBy: .chronological)
      XCTFail("An edit after admission must invalidate the reviewed current snip")
    } catch SnipLibraryError.recoveryChanged {}
    let pending = try await session.checkedRecovery()
    XCTAssertEqual(pending.pendingSnips, [fixture.snipRecovery])
    let unchanged = try await session.checkedSnapshot(sortedBy: .chronological)
    let latest = try XCTUnwrap(unchanged.snips.first)
    XCTAssertEqual(latest.content, "Current")
    XCTAssertEqual(latest.isDone, false)


    var edited = fixture.snipRecovery.recovered
    edited.content = "Chosen edit"
    let resolved = try await session.resolveRecovery(
      fixture.snipRecovery.id, choice: .editSnip(edited),
      expectation: .init(record: .snip(fixture.snipRecovery), currentSnip: latest),
      sortedBy: .chronological)
    XCTAssertEqual(resolved?.library.snips.first?.content, "Chosen edit")
    XCTAssertEqual(resolved?.library.snips.first?.isDone, false)
    XCTAssertEqual(resolved?.recovery.pendingSnips, [])
  }

  func testSessionReplacementFollowsActiveStoreAndRecoveryScope() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    let library = try await persistence.activeLibrary()
    let session = SavedSnipsSession(library: library)
    let local = try await session.state(sortedBy: .chronological)
    XCTAssertEqual(local.recovery, .empty)

    let firstNamespace = namespace()
    try await persistence.seedEmptyActiveStore(namespace: firstNamespace)
    let firstScope = SnipRecoveryScope(firstNamespace.namespaceKey.rawValue)
    let first = try await seedRecoveries(in: persistence, scope: firstScope)
    await session.replaceLibrary(library, recoveryScope: firstScope, sortedBy: .chronological)
    let firstState = try await session.state(sortedBy: .chronological)
    XCTAssertEqual(firstState.recovery.pendingSnips, [first.snipRecovery])

    let secondNamespace = namespace()
    try await persistence.seedEmptyActiveStore(namespace: secondNamespace)
    let secondScope = SnipRecoveryScope(secondNamespace.namespaceKey.rawValue)
    let second = try await seedRecoveries(in: persistence, scope: secondScope)
    let secondLibrary = try await persistence.activeLibrary()
    await session.replaceLibrary(secondLibrary, recoveryScope: secondScope, sortedBy: .chronological)
    let secondState = try await session.state(sortedBy: .chronological)
    XCTAssertEqual(secondState.recovery.pendingSnips, [second.snipRecovery])
    XCTAssertEqual(secondState.recovery.pendingLists, [second.listRecovery])
    let oldScope = try await library.recoverySnapshot(in: firstScope)
    XCTAssertEqual(oldScope, .empty)
    do {
      _ = try await library.resolveRecovery(first.snipRecovery.id, in: firstScope, choice: .useRecovered)
      XCTFail("A retained adapter cannot resolve a recovery in a retired store")
    } catch SnipLibraryError.recoveryNotFound {}
    let stillPending = try await session.checkedRecovery()
    XCTAssertEqual(stillPending.pendingSnips, [second.snipRecovery])

    try await persistence.seedEmptyActiveStore(namespace: nil)
    await session.replaceLibrary(library, recoveryScope: nil, sortedBy: .chronological)
    let backToLocal = try await session.state(sortedBy: .chronological)
    XCTAssertEqual(backToLocal.recovery, .empty)
    XCTAssertEqual(backToLocal.library.snips, [])
  }

  func testAReadAfterTheStoreIsReplacedUsesTheNewStoresRecoveryScope() async throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    let session = SavedSnipsSession(library: persistence.lazyActiveLibrary())
    _ = try await session.state(sortedBy: .chronological)

    let next = namespace()
    try await persistence.seedEmptyActiveStore(namespace: next)
    let scope = SnipRecoveryScope(next.namespaceKey.rawValue)
    let fixture = try await seedRecoveries(in: persistence, scope: scope)
    let state = try await session.state(sortedBy: .chronological)

    XCTAssertEqual(state.library.snips.map(\.id), [fixture.current.id])
    XCTAssertEqual(state.recovery.pendingSnips, [fixture.snipRecovery])
    let current = await session.recoveryScope
    XCTAssertEqual(current, scope)
  }

  func testOlderRecoveryReadCannotOverwriteNewerSnapshotReadHealth() async throws {
    for failOlder in [false, true] {
      let root = temporaryRoot()
      defer { try? FileManager.default.removeItem(at: root) }
      let started = expectation(description: "Older recovery read started")
      let overlap = RecoveryReadOverlap(failOlder: failOlder, started: started)
      let persistence = try SwiftDataSyncModePersistence(rootURL: root, readHook: { try await overlap.check() })
      let scope = SnipRecoveryScope("managed-overlapping-reads")
      let fixture = try await seedRecoveries(in: persistence, scope: scope)
      let older = persistence.lazyActiveLibrary()
      let olderRead = Task { try await older.recoverySnapshot(in: scope) }
      await fulfillment(of: [started], timeout: 5)
      guard await overlap.hasStarted else {
        await overlap.resume()
        _ = await olderRead.result
        return XCTFail("The managed recovery read must reach the store")
      }

      let newer = persistence.lazyActiveLibrary()
      do {
        let snapshot = try await newer.checkedSnapshot(sortedBy: .chronological)
        XCTAssertTrue(failOlder, "The newer read should fail in this scenario")
        XCTAssertEqual(snapshot.snips.first?.content, "Current")
      } catch {
        XCTAssertFalse(failOlder, "The newer read should succeed in this scenario")
        XCTAssertTrue(error is RecoveryReadOverlap.Failure)
      }
      await overlap.resume()
      do {
        let recovered = try await olderRead.value
        XCTAssertFalse(failOlder, "The older read should fail in this scenario")
        XCTAssertEqual(recovered.pendingSnips, [fixture.snipRecovery])
      } catch {
        XCTAssertTrue(failOlder, "The older read should succeed in this scenario")
        XCTAssertTrue(error is RecoveryReadOverlap.Failure)
      }
      let health = try await persistence.snapshot()
      XCTAssertEqual(health.attentionReason, failOlder ? nil : .storeReadFailed)
      let recovered = try await newer.recoverySnapshot(in: scope)
      XCTAssertEqual(recovered.pendingLists, [fixture.listRecovery])
      let healthy = try await persistence.snapshot()
      XCTAssertNil(healthy.attentionReason)
    }
  }

  private struct Fixture {
    let store: SwiftDataSnipLibrary
    let current: Snip
    let list: SnipList
    let snipRecovery: RecoveredSnip
    let listRecovery: RecoveredListEdit
  }

  private func seedRecoveries(
    in persistence: SwiftDataSyncModePersistence,
    scope: SnipRecoveryScope
  ) async throws -> Fixture {
    let activeID = try await persistence.snapshot().activeStore.id
    let store = try await persistence.libraryForTransition(storeID: activeID)
    let created = try await store.perform(
      .createList(name: "Current list", systemImage: "folder"), sortedBy: .chronological)
    let list = try XCTUnwrap(created.snapshot.lists.first { $0.name == "Current list" })
    let current = Snip(content: "Current", origin: .quickEntry, listID: list.id, isDone: true)
    _ = try await store.perform(.restore(snips: [current]), sortedBy: .chronological)
    let alternate = Snip(content: "Recovered", origin: .quickEntry)
    let snipRecovery = RecoveredSnip(
      id: alternate.id, currentSnipID: current.id, recovered: alternate, conflictingFields: [.text])
    var recoveredList = list
    recoveredList.name = "Recovered list"
    let listRecovery = RecoveredListEdit(
      id: UUID(), currentListID: list.id, recovered: recoveredList, conflictingFields: [.name])
    try await store.testStoreCloudConflict(
      namespaceKey: .init(rawValue: scope.rawValue), key: "snip-recovery",
      reference: .init(kind: .snip, domainID: current.id), payload: Data("snip wire".utf8),
      recovery: .snip(snipRecovery))
    try await store.testStoreCloudConflict(
      namespaceKey: .init(rawValue: scope.rawValue), key: "list-recovery",
      reference: .init(kind: .list, domainID: list.id), payload: Data("list wire".utf8),
      recovery: .list(listRecovery))
    return Fixture(
      store: store, current: current, list: list, snipRecovery: snipRecovery, listRecovery: listRecovery)
  }

  private func namespace() -> ICloudSyncNamespaceBinding {
    ICloudSyncNamespaceBinding(
      scope: "private", accountLineage: "managed-recovery-tests", generation: UUID(),
      zones: [ICloudSyncZoneBinding(name: "SnipSnap", ownerName: "test-owner")])
  }

  private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("ManagedLibraryRecoveryTests-\(UUID().uuidString)")
  }
}

private actor RecoveryReadFault {
  enum Failure: Error { case injected }
  private var failing = false

  func setFailing(_ value: Bool) { failing = value }
  func check() throws {
    if failing { throw Failure.injected }
  }
}

private actor RecoveryAdmissionEdit {
  private var store: SwiftDataSnipLibrary?
  private var snipID: UUID?

  func prepare(store: SwiftDataSnipLibrary, snipID: UUID) {
    self.store = store
    self.snipID = snipID
  }

  func apply() async throws {
    guard let store, let snipID else { return }
    self.store = nil
    self.snipID = nil
    _ = try await store.perform(.setDone(ids: [snipID], done: false), sortedBy: .chronological)
  }
}

private actor RecoveryPauseGate {
  private var released = false
  private var continuation: CheckedContinuation<Void, Never>?

  func pause() async {
    guard !released else { return }
    await withCheckedContinuation { continuation = $0 }
  }

  func resume() {
    released = true
    continuation?.resume()
    continuation = nil
  }
}

private actor RecoveryReadOverlap {
  enum Failure: Error { case injected }
  private let failOlder: Bool
  private let started: XCTestExpectation
  private let gate = RecoveryPauseGate()
  private var attempts = 0
  var hasStarted: Bool { attempts > 0 }

  init(failOlder: Bool, started: XCTestExpectation) {
    self.failOlder = failOlder
    self.started = started
  }

  func check() async throws {
    attempts += 1
    let attempt = attempts
    if attempt == 1 {
      started.fulfill()
      await gate.pause()
    }
    if (attempt == 1 && failOlder) || (attempt == 2 && !failOlder) {
      throw Failure.injected
    }
  }

  func resume() async { await gate.resume() }
}
