import Foundation
import SnipSnapCore
@testable import SnipSnapPersistence
import SwiftData
import Synchronization
import XCTest

@testable import SnipSnapCloud

/// What sync status reports after merges that keep both sides or move snips (ADR 0014).
final class CloudSyncStatusTests: XCTestCase {
  private let namespace = CloudSyncNamespace(
    cloudScope: "private", accountLineage: "account",
    generation: UUID(uuidString: "abababab-abab-abab-abab-abababababab")!,
    zones: [CloudZoneID(name: "SnipSnap", ownerName: "owner")]
  )
  private var zone: CloudZoneID { namespace.zones.first! }
  private var scope: SnipRecoveryScope { SnipRecoveryScope(namespace.namespaceKey.rawValue) }

  private struct Device {
    let url: URL
    let library: SwiftDataSnipLibrary
    let store: CloudFullSyncPersistence
    let transport: FakeCloudRecordTransport
    let coordinator: CloudFullSyncCoordinator
  }

  private func makeDevice(_ url: URL, server: FakeCloudServer) throws -> Device {
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let store = CloudFullSyncPersistence(library: library, namespace: namespace, dataZone: zone)
    let transport = FakeCloudRecordTransport(server: server, namespace: namespace)
    let coordinator = CloudFullSyncCoordinator(store: store, transport: transport)
    return Device(
      url: url, library: library, store: store, transport: transport, coordinator: coordinator)
  }

  private func temporaryRoot() -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudSyncStatus-\(UUID().uuidString)")
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    return root
  }

  private func seed(_ server: FakeCloudServer, lists: [SnipList] = [], snips: [Snip] = []) async throws {
    let writer = FakeCloudRecordTransport(server: server, namespace: namespace)
    try await writer.start(state: nil)
    let sent = try await writer.send(CloudOutboundBatch(operations:
      try ([SnipList.inbox] + lists).map {
        .save(try CloudFullRecordCodec.listDraft($0, updatedAt: .distantPast, in: zone))
      } + snips.map { .save(try CloudFullRecordCodec.snipDraft($0, in: zone)) }
    ))
    try await writer.confirmApplied(sent.id)
  }

  /// Syncs the way Try Again does and returns the final outcome.
  @discardableResult
  private func retry(_ device: Device) async throws -> CloudFullSyncOutcome {
    try await device.coordinator.prepareManualRetry()
    try await device.coordinator.fetchRemote()
    return try await device.coordinator.sendPendingUntilSettled()
  }

  private func assertSettled(
    _ device: Device, _ message: String, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let outcome = try await retry(device)
    XCTAssertNil(outcome.issue, message, file: file, line: line)
    XCTAssertTrue(outcome.settled, message, file: file, line: line)
    let issue = try await device.store.unresolvedSyncIssue()
    XCTAssertNil(issue, message, file: file, line: line)
  }

  /// Device A sends "A text"; device B edits the same snip to "B text" while offline.
  private func makeFieldConflict(_ root: URL) async throws -> (server: FakeCloudServer, b: Device) {
    let server = FakeCloudServer()
    try await seed(server, snips: [Snip(content: "base", origin: .quickEntry)])
    let a = try makeDevice(root.appendingPathComponent("a.store"), server: server)
    let b = try makeDevice(root.appendingPathComponent("b.store"), server: server)
    try await a.coordinator.fetchRemote()
    try await b.coordinator.fetchRemote()
    for (device, text) in [(a, "A text"), (b, "B text")] {
      let snapshot = await device.library.snapshot(sortedBy: .manual)
      let base = try XCTUnwrap(snapshot.snips.first)
      _ = try await device.library.perform(
        .update(id: base.id, content: text, attachmentURLs: nil,
          expectedUpdatedAt: base.updatedAt, now: Date()),
        sortedBy: .manual
      )
      if device.url == a.url { try await a.coordinator.sendPendingUntilSettled() }
    }
    try await b.coordinator.fetchRemote()
    return (server, b)
  }

  func testPendingSnipReviewIsNotASyncIssue() async throws {
    let (_, b) = try await makeFieldConflict(temporaryRoot())
    let review = try await b.library.recoverySnapshot(in: scope)
    XCTAssertEqual(review.pendingSnips.map(\.recovered.content), ["B text"])

    try await assertSettled(b, "a review waits in Needs Attention, not as a sync failure")
    let relaunched = try makeDevice(b.url, server: FakeCloudServer())
    let issueAfterRelaunch = try await relaunched.store.unresolvedSyncIssue()
    XCTAssertNil(issueAfterRelaunch)
  }

  func testEveryReviewChoiceLeavesSyncSettled() async throws {
    let choices: [(RecoveredSnip) -> SnipRecoveryChoice] = [
      { _ in .keepCurrent }, { _ in .useRecovered }, { _ in .keepBoth },
      { var snip = $0.recovered; snip.content = "merged"; return .editSnip(snip) },
    ]
    for choose in choices {
      let (_, b) = try await makeFieldConflict(temporaryRoot())
      let pending = try await b.library.recoverySnapshot(in: scope).pendingSnips
      let review = try XCTUnwrap(pending.first)
      _ = try await b.library.resolveRecovery(review.id, in: scope, choice: choose(review))
      let remaining = try await b.library.recoverySnapshot(in: scope).needsAttentionCount
      XCTAssertEqual(remaining, 0)
      try await assertSettled(b, "resolved with \(choose(review))")
    }
  }

  func testAReviewSettledDuringTheSettledCheckLeavesSyncSettled() async throws {
    let (_, b) = try await makeFieldConflict(temporaryRoot())
    try await assertSettled(b, "the review is still pending")
    let pending = try await b.library.recoverySnapshot(in: scope).pendingSnips
    let review = try XCTUnwrap(pending.first)
    let library = b.library, reviews = scope
    let settled = Mutex(false)
    // A plan reports itself last. The user settles the review before the check goes on.
    let store = CloudFullSyncPersistence(
      library: library, namespace: namespace, dataZone: zone,
      diagnostics: AppDiagnosticRecorder { _ in
        guard settled.withLock({ first in defer { first = true }; return !first }) else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
          do { _ = try await library.resolveRecovery(review.id, in: reviews, choice: .keepCurrent) }
          catch { XCTFail("\(error)") }
          done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 30), .success)
      })

    let isSettled = try await store.isSyncSettled()

    XCTAssertTrue(settled.withLock { $0 })
    let remaining = try await library.recoverySnapshot(in: scope).pendingSnips
    XCTAssertEqual(remaining, [])
    XCTAssertTrue(isSettled)
  }

  func testAConflictWithoutAReviewIsASyncIssue() async throws {
    let (_, b) = try await makeFieldConflict(temporaryRoot())
    let loaded = await b.library.container
    let context = ModelContext(try XCTUnwrap(loaded))
    try context.delete(model: StoredCloudRecoveryEvent.self)
    try context.save()
    let issue = try await b.store.unresolvedSyncIssue()
    XCTAssertEqual(issue, .appDataIssue)
    let isSettled = try await b.store.isSyncSettled()
    XCTAssertFalse(isSettled)
  }

  func testPendingListReviewIsNotASyncIssue() async throws {
    let root = temporaryRoot()
    let server = FakeCloudServer()
    let work = SnipList(id: UUID(), name: "Work", systemImage: "briefcase", position: 1)
    try await seed(server, lists: [work])
    let a = try makeDevice(root.appendingPathComponent("a.store"), server: server)
    let b = try makeDevice(root.appendingPathComponent("b.store"), server: server)
    try await a.coordinator.fetchRemote()
    try await b.coordinator.fetchRemote()
    _ = try await a.library.perform(
      .updateList(id: work.id, name: "Work A", systemImage: "briefcase"), sortedBy: .manual)
    try await a.coordinator.sendPendingUntilSettled()
    _ = try await b.library.perform(
      .updateList(id: work.id, name: "Work B", systemImage: "briefcase"), sortedBy: .manual)
    try await b.coordinator.fetchRemote()
    try await b.coordinator.sendPendingUntilSettled()

    let review = try await b.library.recoverySnapshot(in: scope)
    XCTAssertEqual(review.pendingLists.count, 1)
    try await assertSettled(b, "a list review waits in Needs Attention")
  }

  /// Device A deletes a list with snips. `bMovesSnipIn` adds the race where B, offline, moves a
  /// snip into that list first. `fetchFirst` decides whether B fetches before it sends.
  private func runListDeletion(bMovesSnipIn: Bool, fetchFirst: Bool) async throws {
    let root = temporaryRoot()
    let server = FakeCloudServer()
    let doomed = SnipList(id: UUID(), name: "Soon Deleted", systemImage: "trash", position: 1)
    let inDoomed = Snip(content: "in list", origin: .quickEntry, listID: doomed.id)
    let inInbox = Snip(content: "in inbox", origin: .quickEntry)
    try await seed(server, lists: [doomed], snips: [inDoomed, inInbox])
    let a = try makeDevice(root.appendingPathComponent("a.store"), server: server)
    let b = try makeDevice(root.appendingPathComponent("b.store"), server: server)
    try await a.coordinator.fetchRemote()
    try await b.coordinator.fetchRemote()

    if bMovesSnipIn {
      _ = try await b.library.perform(
        .place(ids: [inInbox.id], in: doomed.id, before: nil, basedOn: .manual), sortedBy: .manual)
    }
    _ = try await a.library.perform(.deleteList(id: doomed.id), sortedBy: .manual)
    try await a.coordinator.sendPendingUntilSettled()
    if !fetchFirst { try await b.coordinator.sendPendingUntilSettled() }
    try await b.coordinator.fetchRemote()

    let local = await b.library.snapshot(sortedBy: .manual)
    XCTAssertFalse(local.lists.contains { $0.id == doomed.id })
    XCTAssertEqual(
      Set(local.snips.filter { $0.listID == SnipList.inbox.id }.map(\.id)),
      [inDoomed.id, inInbox.id]
    )
    let attention = try await b.library.recoverySnapshot(in: scope).needsAttentionCount
    XCTAssertEqual(attention, 0)
    try await assertSettled(b, "moving snips to Inbox after a list deletion is not a sync failure")
  }

  func testRemoteListDeletionMovesSnipsToInboxWithoutASyncIssue() async throws {
    try await runListDeletion(bMovesSnipIn: false, fetchFirst: true)
  }

  func testMoveIntoARemotelyDeletedListEndsInInboxWithoutASyncIssue() async throws {
    try await runListDeletion(bMovesSnipIn: true, fetchFirst: true)
    try await runListDeletion(bMovesSnipIn: true, fetchFirst: false)
  }

  func testOneFetchCanDeleteSeveralListsThatHoldSnips() async throws {
    let root = temporaryRoot()
    let server = FakeCloudServer()
    let one = SnipList(id: UUID(), name: "One", systemImage: "cart", position: 1)
    let two = SnipList(id: UUID(), name: "Two", systemImage: "cart", position: 2)
    let first = Snip(content: "one", origin: .quickEntry, listID: one.id)
    let second = Snip(content: "two", origin: .quickEntry, listID: two.id)
    try await seed(server, lists: [one, two], snips: [first, second])
    let a = try makeDevice(root.appendingPathComponent("a.store"), server: server)
    let b = try makeDevice(root.appendingPathComponent("b.store"), server: server)
    try await a.coordinator.fetchRemote()
    try await b.coordinator.fetchRemote()
    _ = try await a.library.perform(.deleteList(id: one.id), sortedBy: .manual)
    _ = try await a.library.perform(.deleteList(id: two.id), sortedBy: .manual)
    try await a.coordinator.sendPendingUntilSettled()

    try await b.coordinator.fetchRemote()

    let local = await b.library.snapshot(sortedBy: .manual)
    XCTAssertEqual(local.lists.map(\.id), [SnipList.inbox.id])
    XCTAssertEqual(Set(local.snips.map(\.listID)), [SnipList.inbox.id])
    let events = try await b.library.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
      .filter { $0.kind == .deletedListPlacement }
    XCTAssertEqual(events.count, 1)
    let placements = try CloudFullSyncPersistence.deletedListPlacements(in: try XCTUnwrap(events.first))
    XCTAssertEqual(placements, [one.id: [first.id], two.id: [second.id]])
    try await assertSettled(b, "a batch that deletes two lists applies once")
  }

  /// Device A deletes a list that holds a snip and edits another snip. B hasn't fetched either. If
  /// `unreadable`, B can't read the edited snip the next time it fetches.
  private func makeMixedFetch(unreadable: Bool = true) async throws -> (
    server: FakeCloudServer, b: Device, doomed: SnipList, moved: Snip, unread: Snip
  ) {
    let root = temporaryRoot()
    let server = FakeCloudServer()
    let doomed = SnipList(id: UUID(), name: "Soon Deleted", systemImage: "trash", position: 1)
    let moved = Snip(content: "in list", origin: .quickEntry, listID: doomed.id)
    let unread = Snip(content: "old text", origin: .quickEntry)
    try await seed(server, lists: [doomed], snips: [moved, unread])
    let a = try makeDevice(root.appendingPathComponent("a.store"), server: server)
    let b = try makeDevice(root.appendingPathComponent("b.store"), server: server)
    try await a.coordinator.fetchRemote()
    try await b.coordinator.fetchRemote()
    _ = try await a.library.perform(.deleteList(id: doomed.id), sortedBy: .manual)
    let fetched = await a.library.snapshot(sortedBy: .manual)
    let base = try XCTUnwrap(fetched.snips.first { $0.id == unread.id })
    _ = try await a.library.perform(
      .update(id: base.id, content: "new text", attachmentURLs: nil,
        expectedUpdatedAt: base.updatedAt, now: Date()),
      sortedBy: .manual)
    try await a.coordinator.sendPendingUntilSettled()
    if unreadable {
      await b.transport.failNextFetchedItem(.snip(unread.id, in: zone), failure: .invalidRecord)
    }
    return (server, b, doomed, moved, unread)
  }

  private func addSnip(_ content: String, on device: Device) async throws -> UUID {
    _ = try await device.library.perform(
      .add(content: content, origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
        attachmentURLs: [], requestID: UUID(), now: Date()),
      sortedBy: .manual)
    let snapshot = await device.library.snapshot(sortedBy: .manual)
    return try XCTUnwrap(snapshot.snips.first { $0.content == content }).id
  }

  private func assertMixedFetchApplied(
    _ device: Device, doomed: SnipList, moved: Snip, unread: Snip, added: Set<UUID> = []
  ) async throws {
    let local = await device.library.snapshot(sortedBy: .manual)
    XCTAssertEqual(local.lists.map(\.id), [SnipList.inbox.id])
    XCTAssertEqual(Set(local.snips.map(\.id)), added.union([moved.id, unread.id]))
    XCTAssertEqual(Set(local.snips.map(\.listID)), [SnipList.inbox.id])
    XCTAssertEqual(local.snips.first { $0.id == unread.id }?.content, "old text")
    let events = try await device.library.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    XCTAssertEqual(Set(events.map(\.kind)), [.terminalFetch, .deletedListPlacement])
    XCTAssertEqual(events.count, 2)
    let placement = try XCTUnwrap(events.first { $0.kind == .deletedListPlacement })
    XCTAssertEqual(
      try CloudFullSyncPersistence.deletedListPlacements(in: placement), [doomed.id: [moved.id]])
    let admission = try await device.store.outboundAdmission()
    XCTAssertEqual(admission.blockedRecordIDs, [.snip(unread.id, in: zone)])
  }

  private func assertGoodFetchReleases(_ unread: Snip, on device: Device) async throws {
    try await assertSettled(device, "a later good fetch releases the held record")
    let local = await device.library.snapshot(sortedBy: .manual)
    XCTAssertEqual(local.snips.first { $0.id == unread.id }?.content, "new text")
    let admission = try await device.store.outboundAdmission()
    XCTAssertEqual(admission.blockedRecordIDs, [])
  }

  func testOneFetchCanDeleteAListWithSnipsAndHoldAnUnreadableRecord() async throws {
    let (_, b, doomed, moved, unread) = try await makeMixedFetch()

    try await b.coordinator.fetchRemote()

    try await assertMixedFetchApplied(b, doomed: doomed, moved: moved, unread: unread)
    try await assertGoodFetchReleases(unread, on: b)
  }

  func testAStagedMixedFetchFromAnEarlierVersionAppliesAfterRelaunch() async throws {
    let (server, b, doomed, moved, unread) = try await makeMixedFetch()
    let batch = try await b.transport.fetch(scope: .all)
    try await b.store.stage(.fetched(batch))
    // Earlier versions staged both events under the batch's own ID, then couldn't apply them.
    let staged = try await b.store.stagedBatches()
    XCTAssertEqual(staged.map { $0.recoveryInputs.map(\.batchID) }, [[batch.id, batch.id]])
    let whileStaged = try await addSnip("while staged", on: b)

    let relaunched = try makeDevice(b.url, server: server)
    try await relaunched.store.applyStaged(batch.id)
    let afterApply = try await addSnip("after apply", on: relaunched)

    let remaining = try await relaunched.store.stagedBatches()
    XCTAssertEqual(remaining, [])
    try await assertMixedFetchApplied(
      relaunched, doomed: doomed, moved: moved, unread: unread, added: [whileStaged, afterApply])
    try await assertGoodFetchReleases(unread, on: relaunched)
  }

  func testReplayingAnAppliedMixedFetchChangesNothing() async throws {
    let (_, b, doomed, moved, unread) = try await makeMixedFetch()
    let batch = try await b.transport.fetch(scope: .all)
    try await b.store.stage(.fetched(batch))
    let staged = try await b.store.stagedBatches()
    let commit = try XCTUnwrap(staged.first)
    try await b.store.applyStaged(batch.id)
    let before = try await b.library.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)

    try await b.library.stageCloudFullBatch(commit)
    let result = try await b.library.commitCloudFullBatch(commit)

    XCTAssertEqual(result, .replayed)
    let after = try await b.library.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    XCTAssertEqual(after, before)
    try await assertMixedFetchApplied(b, doomed: doomed, moved: moved, unread: unread)
  }

  func testReplayingABatchAnEarlierVersionAppliedKeepsItsOneEvent() async throws {
    let (server, b, doomed, moved, _) = try await makeMixedFetch(unreadable: false)
    let batch = try await b.transport.fetch(scope: .all)
    try await b.store.stage(.fetched(batch))
    let staged = try await b.store.stagedBatches()
    let commit = try XCTUnwrap(staged.first)
    try await b.store.applyStaged(batch.id)
    // Earlier versions stored the moved snips under the batch's own ID.
    let container = await b.library.container
    let context = ModelContext(try XCTUnwrap(container))
    try context.delete(model: StoredCloudRecoveryEvent.self)
    try context.save()
    let earlier = try CloudFullSyncPersistence.deletedListPlacementInput(
      namespaceKey: namespace.namespaceKey, batchID: batch.id, moved: [doomed.id: [moved.id]])
    try await b.library.recordCloudFullRecovery(earlier)
    let before = await b.library.snapshot(sortedBy: .manual)

    let updated = try makeDevice(b.url, server: server)
    try await updated.store.stage(.fetched(batch))
    try await updated.store.applyStaged(batch.id)
    let result = try await updated.library.commitCloudFullBatch(commit)

    XCTAssertEqual(result, .replayed)
    let events = try await updated.library.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    XCTAssertEqual(events, [earlier])
    let after = await updated.library.snapshot(sortedBy: .manual)
    XCTAssertEqual(after.snips, before.snips)
    XCTAssertEqual(after.lists, before.lists)
    try await assertSettled(updated, "an event an earlier version stored still reads as finished")
    try await updated.library.clearCloudSyncState(namespaceKey: namespace.namespaceKey)
    let cleared = try await updated.library.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    XCTAssertEqual(cleared, [])
  }

  func testOneSendCanFindAListDeletedAndHaveAnotherRecordFail() async throws {
    let (_, b, doomed, moved, unread) = try await makeMixedFetch(unreadable: false)
    _ = try await b.library.perform(
      .updateList(id: doomed.id, name: "Renamed", systemImage: "trash"), sortedBy: .manual)
    let added = try await addSnip("new snip", on: b)
    let outbound = try await b.store.pendingChanges()
    XCTAssertEqual(
      Set(outbound.operations.map(\.id)), [.list(doomed.id, in: zone), .snip(added, in: zone)])
    await b.transport.failNextSentItem(.snip(added, in: zone), failure: .networkUnavailable)
    let sent = try await b.transport.send(outbound)
    try await b.store.stage(.sent(sent), outbound: outbound)

    try await b.store.applyStaged(sent.id)

    let local = await b.library.snapshot(sortedBy: .manual)
    XCTAssertEqual(local.lists.map(\.id), [SnipList.inbox.id])
    XCTAssertEqual(Set(local.snips.map(\.id)), [moved.id, unread.id, added])
    let events = try await b.library.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    XCTAssertEqual(Set(events.map(\.kind)), [.retryableSend, .deletedListPlacement])

    let cleared = try await b.store.clearRetryableRecoveryEvents(kind: .retryableSend)
    XCTAssertTrue(cleared)
    let remaining = try await b.library.cloudFullRecoveryEvents(namespaceKey: namespace.namespaceKey)
    XCTAssertEqual(remaining.map(\.kind), [.deletedListPlacement])
    let placement = try XCTUnwrap(remaining.first)
    XCTAssertEqual(
      try CloudFullSyncPersistence.deletedListPlacements(in: placement), [doomed.id: [moved.id]])
  }

  func testDeletedListPlacementReadsTheSingleListShapeFromEarlierBetas() throws {
    let encoder = JSONEncoder()
    let list = UUID()
    let snips = [UUID(), UUID()]
    let input = CloudFullRecoveryInput(
      namespaceKey: namespace.namespaceKey.rawValue, batchID: UUID(), kind: .deletedListPlacement,
      outboundData: try encoder.encode(list), resultData: try encoder.encode(snips)
    )
    XCTAssertEqual(try CloudFullSyncPersistence.deletedListPlacements(in: input), [list: snips])
  }
}
