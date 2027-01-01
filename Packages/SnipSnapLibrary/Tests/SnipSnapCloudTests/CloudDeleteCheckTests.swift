import CloudKit
import Foundation
import SnipSnapCore
import SnipSnapPersistence
import Synchronization
import XCTest

@testable import SnipSnapCloud
@testable import SnipSnapPersistence

/// iCloud accepts a delete even if another device has changed the record (ADR 0014). So before a delete
/// that could be out of date goes out, the app fetches. These run the app's real transport on an engine
/// that talks to the fake server.
extension CloudAttachmentTransferTests {
  // MARK: The delete would otherwise go first

  func testAnEditThatReachesICloudDuringTheUndoWaitBeatsTheDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let deletion = try await startDelete(on: peer)
    try await device.planAndSend()
    try await editText(ofSnip: creator.snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)

    let wasWaiting = await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)
    XCTAssertTrue(wasWaiting)
    try await device.planAndSend()
    await assertNoDeleteReachedICloud(creator)
    try await waitUntil("The edit comes back") { try await self.contents(of: peer) == ["typed elsewhere"] }
    try await device.planAndSend()

    let deletions = await creator.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)
    try await assertOneFileEverywhere([peer, creator], "edited during the wait")
  }

  func testAnEditThatReachesICloudWhileThisDeviceIsOfflineBeatsTheDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    device.setOnline(false)
    try await delete(snipID, on: device)
    try await editText(ofSnip: snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)

    await letEngineGiveBackDelete(on: device)

    // The engine can send as soon as the network is back, before the monitor says so.
    device.engine.isOnline.withLock { $0 = true }
    await device.engine.sendQueued()
    await assertNoDeleteReachedICloud(creator)
    device.setOnline(true)
    try await waitUntil("The reconnect settles") { device.clock.shortWaits == 1 }
    device.clock.release()
    try await waitUntil("The edit comes back") { try await self.contents(of: peer).contains("typed elsewhere") }
    try await device.planAndSend()

    let deletions = await creator.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)
  }

  func testAMergeThatReachesICloudWhileThisDeviceIsOfflineKeepsTheFile() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let other = try await addSyncedText("other", to: creator, and: device)
    device.setOnline(false)
    try await delete(peer.snipID, on: device)
    _ = try await creator.library.perform(
      .merge(ids: [creator.snipID, other], now: Date()), sortedBy: .manual)
    try await settle(creator)
    // The merge deletes the snips it replaced.
    let merged = await creator.server.acceptedDeletionCount()
    await letEngineGiveBackDelete(on: device)

    device.engine.isOnline.withLock { $0 = true }
    await device.engine.sendQueued()
    let deletions = await creator.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, merged, "The delete reached iCloud before the merge arrived")
    let files = await creator.server.storedRecordTypes(in: Self.dataZone)
      + creator.server.storedRecordTypes(in: Self.payloadZone)
    XCTAssertTrue(files.contains(CloudAttachmentRecordCodec.metadataRecordType))
    XCTAssertTrue(files.contains(CloudAttachmentRecordCodec.payloadRecordType))
    device.setOnline(true)
    try await waitUntil("The reconnect settles") { device.clock.shortWaits == 1 }
    device.clock.release()
    try await waitUntil("The merge arrives") {
      try await self.contents(of: peer).contains { $0.contains("other") && $0 != "other" }
    }
    try await device.planAndSend()
    try await settle(creator)

    for client in [creator, peer] {
      let files = try await openedFiles(on: client)
      XCTAssertEqual(files, [Data("original payload".utf8)], client.storeURL.path)
    }
  }

  func testAnEditThatReachedICloudBeforeLaunchBeatsTheDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let first = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: first)
    await first.transport.reset()
    _ = try await peer.library.perform(.delete(ids: [snipID]), sortedBy: .manual)
    try await editText(ofSnip: snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)

    let device = try await relaunch(first)
    try await device.planAndSend()
    await assertNoDeleteReachedICloud(creator)
    try await waitUntil("The edit comes back") {
      try await self.contents(of: device.client).contains("typed elsewhere")
    }
    try await device.planAndSend()

    let deletions = await creator.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)
  }

  func testAnEditBeatsADeleteWhoseSendFailed() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    device.engine.sendError.withLock { $0 = .networkFailure }
    device.engine.fetchError.withLock { $0 = .networkFailure }
    try await delete(snipID, on: device)
    try await waitUntilCheckFails(on: device)
    device.engine.sendError.withLock { $0 = nil }
    try await editText(ofSnip: snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)

    await device.engine.sendQueued()
    await assertNoDeleteReachedICloud(creator)
    device.engine.fetchError.withLock { $0 = nil }
    device.clock.release()
    try await waitUntil("The edit comes back") { try await self.contents(of: peer).contains("typed elsewhere") }
    try await device.planAndSend()

    let deletions = await creator.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)
  }

  /// Try Again fetches, then sends. Here the wait ends in between.
  func testAnEditBeatsADeleteWhoseUndoWaitEndsDuringTryAgain() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let deletion = try await startDelete(on: peer)
    try await device.planAndSend()
    try await device.sync.fetchRemote()
    try await editText(ofSnip: creator.snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)
    _ = await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)

    let sent = try await device.sync.sendPendingUntilSettled()
    XCTAssertTrue(sent.settled)
    let restored = try await contents(of: peer)
    XCTAssertEqual(restored, ["typed elsewhere"])
    try await device.planAndSend()
    await assertNoDeleteReachedICloud(creator)
  }

  /// Only the snip with the missing file waits for Undo, so the engine already has the other delete.
  func testAnEditBeatsADeleteTheEngineAlreadyHadWhenTheUndoWaitEnded() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    let deletion = try await startDelete(on: peer, ids: [peer.snipID, snipID])
    try await device.sync.prepareAutomaticSync()
    XCTAssertEqual(device.engine.pendingRecordZoneChanges.count, 1)
    try await editText(ofSnip: snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)
    _ = await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)

    let check = device.engine.pauseNextFetch(beforeReturning: false)
    let fetch = Task { try await device.engine.fetchFromServer() }
    try await waitUntil("The check has read iCloud") { check.isPaused.withLock { $0 } }
    await device.engine.sendQueued()
    await assertNoDeleteReachedICloud(creator)
    check.resume()
    try await fetch.value
    try await waitUntil("The edit comes back") {
      try await self.contents(of: peer).contains("typed elsewhere")
    }
  }

  /// The edit arrives after Try Again planned the delete, so the engine must not keep that plan.
  func testTryAgainLeavesNoDeleteBehindForASnipThatCameBack() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    _ = try await peer.library.perform(.delete(ids: [snipID]), sortedBy: .manual)
    try await editText(ofSnip: snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)

    _ = try await device.sync.sendPendingUntilSettled(
      beforeSend: { [engine = device.engine] _ in try await engine.fetchFromServer() })
    let restored = try await contents(of: peer)
    XCTAssertTrue(restored.contains("typed elsewhere"))
    await device.engine.sendQueued()
    await assertNoDeleteReachedICloud(creator)
    let record = await creator.server.fullSnapshot(for: .snip(snipID, in: Self.dataZone))
    XCTAssertNotNil(record)
  }

  /// A damaged record makes the plan fail, and a second plan leaves that record out.
  func testAnEditBeatsADeleteInThePlanThatFollowsADamagedRecord() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let damaged = try await addSyncedText("Damaged", to: creator, and: device)
    let deletion = try await startDelete(on: peer)
    try await device.planAndSend()
    try await editText(ofSnip: creator.snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)
    try damageAcceptedRecord(of: damaged, in: peer)
    _ = await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)

    do {
      try await device.sync.prepareAutomaticSync()
      XCTFail("Expected the damaged record to be reported")
    } catch let error as CloudSyncIssueError { XCTAssertEqual(error.issue, .appDataIssue) }
    await device.engine.sendQueued()
    await assertNoDeleteReachedICloud(creator)
    try await waitUntil("The edit comes back") {
      try await self.contents(of: peer).contains("typed elsewhere")
    }
  }

  /// The older fetch's last event arrives before the wait ends, and its return after a newer fetch starts.
  func testALateReturnFromAnOlderFetchDoesNotCount() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let deletion = try await startDelete(on: peer)
    try await device.planAndSend()
    let older = device.engine.pauseNextFetch(beforeReturning: true)
    device.clock.advance(.seconds(10))
    await device.transport.requestFetch()
    try await waitUntil("The older fetch has only to return") { older.isPaused.withLock { $0 } }
    try await editText(ofSnip: creator.snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)
    _ = await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)
    try await device.planAndSend()
    let newer = device.engine.pauseNextFetch(beforeReturning: false)
    let fetch = Task { try await device.engine.fetchFromServer(overlapping: true) }
    try await waitUntil("The newer fetch is reading") { newer.isPaused.withLock { $0 } }

    older.resume()
    try await waitUntil("The older fetch returns") { older.isDone.withLock { $0 } }
    try await Task.sleep(for: .milliseconds(50))
    try await device.planAndSend()
    await assertNoDeleteReachedICloud(creator)
    newer.resume()
    try await fetch.value
    try await waitUntil("The edit comes back") {
      await device.engine.sendQueued()
      return try await self.contents(of: peer) == ["typed elsewhere"]
    }
    await assertNoDeleteReachedICloud(creator)
  }

  /// The newer fetch ends without saying whether it worked. The older one's return says nothing about it.
  func testALateReturnDoesNotVouchForANewerFetch() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let deletion = try await startDelete(on: peer)
    try await device.planAndSend()
    device.engine.namesFetchedZones.withLock { $0 = false }
    let older = device.engine.pauseNextFetch(beforeReturning: true)
    device.clock.advance(.seconds(10))
    await device.transport.requestFetch()
    try await waitUntil("The older fetch has only to return") { older.isPaused.withLock { $0 } }
    _ = await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)
    try await device.planAndSend()
    try await device.engine.fetchFromServer(overlapping: true)
    try await waitUntil("The newer fetch is saved") { await device.transport.isApplied() }
    try await editText(ofSnip: creator.snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)

    let check = device.engine.pauseNextFetch(beforeReturning: false)
    older.resume()
    try await waitUntil("The next check has read iCloud") { check.isPaused.withLock { $0 } }
    try await device.planAndSend()
    await assertNoDeleteReachedICloud(creator)
    check.resume()
    try await waitUntil("The edit comes back") { try await self.contents(of: peer) == ["typed elsewhere"] }
    await assertNoDeleteReachedICloud(creator)
  }

  // MARK: The engine still has a delete that a saved fetch cancelled

  /// Try Again fetches, and the engine asks for records before the plan that follows.
  func testAFetchedEditBeatsADeleteTheEngineHadWhenTheUndoWaitEnded() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    let deletion = try await startDelete(on: peer, ids: [peer.snipID, snipID])
    try await device.sync.prepareAutomaticSync()
    XCTAssertEqual(device.engine.pendingRecordZoneChanges.count, 1)
    try await editText(ofSnip: snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)
    _ = await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)

    try await device.sync.fetchRemote()
    try await assertTheEditSurvivesASend(of: snipID, on: device)
  }

  func testAFetchedEditBeatsAnOrdinaryDeleteTheEngineHas() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await queueDeleteOfASnipEditedElsewhere(creator, device)

    try await device.sync.fetchRemote()
    try await assertTheEditSurvivesASend(of: snipID, on: device)
  }

  /// The engine's own fetch is saved, and the engine asks for records before the new plan reaches it.
  func testAFetchedEditBeatsADeleteBeforeTheNextAutomaticPlan() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await queueDeleteOfASnipEditedElsewhere(creator, device)
    await device.configure(workAvailable: {})
    try await device.engine.fetchFromServer()

    try await device.sync.processAutomaticChanges(
      beforeStateSave: { [engine = device.engine] in await engine.sendQueued() })
    try await assertTheEditSurvivesASend(of: snipID, on: device)
  }

  private func queueDeleteOfASnipEditedElsewhere(
    _ creator: AttachmentClient, _ device: CheckedDevice
  ) async throws -> UUID {
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    _ = try await device.client.library.perform(.delete(ids: [snipID]), sortedBy: .manual)
    try await device.sync.prepareAutomaticSync()
    XCTAssertEqual(device.engine.pendingRecordZoneChanges.count, 1)
    try await editText(ofSnip: snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)
    return snipID
  }

  private func assertTheEditSurvivesASend(
    of snipID: UUID, on device: CheckedDevice, line: UInt = #line
  ) async throws {
    let restored = try await contents(of: device.client)
    XCTAssertTrue(restored.contains("typed elsewhere"), "The fetch brought the edit back", line: line)
    await device.engine.sendQueued()
    let record = await device.client.server.fullSnapshot(for: .snip(snipID, in: Self.dataZone))
    XCTAssertNotNil(record, "The old delete removed the edit from iCloud", line: line)
  }

  /// The saved position expires on the extra fetch that Try Again makes for waiting deletes.
  func testTryAgainSurvivesAnExpiredPositionDuringItsExtraFetch() async throws {
    try await tryAgain(expiredFetches: 1)
  }

  func testTryAgainStartsOverOnlyOnce() async throws {
    try await tryAgain(expiredFetches: 10)
  }

  private func tryAgain(expiredFetches: Int) async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let deletion = try await startDelete(on: peer)
    try await device.planAndSend()
    try await device.sync.fetchRemote()
    _ = await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)
    let fetches = device.engine.fetchCount
    device.engine.expiredFetches.withLock { $0 = expiredFetches }

    let sent = try await device.sync.sendPendingUntilSettled()
    XCTAssertEqual(device.engine.fetchCount, fetches + 2, "The extra fetch and one that starts over")
    if expiredFetches > 1 {
      XCTAssertEqual(sent.issue, .someChangesPending)
      device.engine.expiredFetches.withLock { $0 = 0 }
      try await device.sync.fetchRemote()
      try await device.sync.sendPendingUntilSettled()
    } else { XCTAssertNil(sent.issue) }
    let record = await creator.server.fullSnapshot(for: .snip(peer.snipID, in: Self.dataZone))
    XCTAssertNil(record, "The delete goes out")
  }

  /// A saved change takes the delete back, then planning fails or the app is suspended.
  func testADeleteTakenBackWithoutANewPlanStillGoesOut() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    _ = try await peer.library.perform(.delete(ids: [snipID]), sortedBy: .manual)
    try await device.sync.prepareAutomaticSync()
    _ = try await addText("Another snip", to: creator)
    try await settle(creator)
    await device.configure(workAvailable: {})
    try await device.sync.fetchRemote()
    XCTAssertEqual(device.engine.pendingRecordZoneChanges, [], "Only a new plan offers the delete again")
    await device.engine.sendQueued()

    await device.configure()
    try await waitUntil("The repeat waits") { !device.clock.longWaits.isEmpty }
    device.clock.release()
    try await waitUntilDeleted(deletion: snipID, by: device)
    let kept = try await contents(of: peer)
    XCTAssertTrue(kept.contains("Another snip"))
  }

  func testAFetchThatBringsNothingLeavesTheDeleteQueued() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    _ = try await peer.library.perform(.delete(ids: [snipID]), sortedBy: .manual)
    try await device.sync.prepareAutomaticSync()
    await device.configure(workAvailable: {})
    try await device.sync.fetchRemote()

    await device.engine.sendQueued()
    let record = await creator.server.fullSnapshot(for: .snip(snipID, in: Self.dataZone))
    XCTAssertNil(record)
  }

  /// The whole send fails before the engine asks for records, and the network still looks up.
  func testAnEditBeatsADeleteAfterAWholeSendFails() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    _ = try await peer.library.perform(.delete(ids: [snipID]), sortedBy: .manual)
    device.engine.wholeSendError.withLock { $0 = .networkFailure }
    device.engine.fetchError.withLock { $0 = .networkFailure }
    let sent = try await device.sync.sendPendingUntilSettled()
    XCTAssertNotNil(sent.issue)
    try await editText(ofSnip: snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)

    await device.engine.sendQueued()
    await assertNoDeleteReachedICloud(creator)
  }

  // MARK: The delete still goes out

  func testTheDeleteGoesOutWhenTheUndoWaitEndsAndNothingChanged() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let deletion = try await startDelete(on: peer)
    try await device.planAndSend()
    _ = await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)
    try await device.planAndSend()

    try await waitUntilDeleted(deletion: peer.snipID, by: device)
    try await waitUntil("The file goes too") {
      await device.engine.sendQueued()
      return await creator.server.storedRecordTypes(in: Self.payloadZone).isEmpty
    }
  }

  func testAnOrdinaryDeleteDoesNotWaitForACheck() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    let fetches = device.engine.fetchCount
    try await delete(snipID, on: device)

    let record = await creator.server.fullSnapshot(for: .snip(snipID, in: Self.dataZone))
    XCTAssertNil(record)
    XCTAssertEqual(device.engine.fetchCount, fetches)
  }

  func testADeleteWaitsThroughFailedChecksAndThenGoesOut() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    device.engine.fetchError.withLock { $0 = .serviceUnavailable }
    await device.transport.checkBeforeDeletes()
    try await delete(snipID, on: device)
    for failures in 1...6 {
      try await waitUntil("Check \(failures) fails") {
        device.engine.failedFetchCount == failures * 3 && device.clock.longWaits.count == failures
      }
      await device.engine.sendQueued()
      if failures < 6 { device.clock.release() }
    }
    XCTAssertEqual(device.clock.longWaits, [60, 120, 240, 480, 900, 900].map { .seconds($0) })
    let deletions = await creator.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)

    device.engine.fetchError.withLock { $0 = nil }
    device.clock.release()
    try await waitUntilDeleted(deletion: snipID, by: device)

    let fetches = device.engine.fetchCount
    for _ in 0..<3 {
      device.clock.release()
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(device.engine.fetchCount, fetches, "The repeat stops once nothing waits")
  }

  func testTheEnginesOwnFetchReleasesADeleteAfterAFailedCheck() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    device.engine.fetchError.withLock { $0 = .serviceUnavailable }
    await device.transport.checkBeforeDeletes()
    try await delete(snipID, on: device)
    try await waitUntilCheckFails(on: device)

    device.engine.fetchError.withLock { $0 = nil }
    try await device.engine.fetchFromServer()
    try await waitUntilDeleted(deletion: snipID, by: device)
    XCTAssertEqual(device.clock.longWaits.count, 1, "Nothing waited for the repeat")
  }

  func testAZoneThatFailsToFetchKeepsTheDeleteBack() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    let fetches = device.engine.fetchCount
    device.engine.zoneError.withLock { $0 = .serverRejectedRequest }
    await device.transport.checkBeforeDeletes()
    try await delete(snipID, on: device)
    try await waitUntil("The check ends") {
      let isApplied = await device.transport.isApplied()
      return device.engine.fetchCount == fetches + 1 && device.clock.longWaits.count == 1 && isApplied
    }
    try await device.planAndSend()
    let deletions = await creator.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)

    device.engine.zoneError.withLock { $0 = nil }
    device.clock.release()
    try await waitUntilDeleted(deletion: snipID, by: device)
  }

  /// Admission already holds back the unreadable record's own delete.
  func testARecordThatCannotBeReadDoesNotFailTheCheck() {
    let batch = CloudFetchedBatch(
      id: UUID(), items: [.failed(.random(in: Self.dataZone), .invalidRecord)],
      zoneEvents: [.fetched(Self.dataZone)], engineState: nil)
    XCTAssertFalse(CloudSyncIssueError.blocksOutbound(in: .fetched(batch)))
  }

  /// CKSyncEngine may not name a zone that had no changes. Only the return then shows that the fetch worked,
  /// here after its changes are saved and a plan has already left the delete out.
  func testACheckThatFindsNoChangesReleasesTheDeleteWithoutAZoneResult() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    device.engine.namesFetchedZones.withLock { $0 = false }
    let check = device.engine.pauseNextFetch(beforeReturning: true)
    await device.transport.checkBeforeDeletes()
    try await delete(snipID, on: device)
    try await waitUntil("The check has only to return") {
      let isApplied = await device.transport.isApplied()
      return check.isPaused.withLock { $0 } && isApplied
    }
    try await device.planAndSend()
    await assertNoDeleteReachedICloud(creator)

    check.resume()
    try await waitUntil("The delete is offered again") { !device.engine.pendingRecordZoneChanges.isEmpty }
    let position = try await peer.store.loadEngineState()
    XCTAssertNotNil(position, "The saved sync position is kept")
    try await waitUntilDeleted(deletion: snipID, by: device)
    XCTAssertEqual(device.clock.longWaits.count, 1, "Nothing waited for the repeat")
  }

  func testTheEnginesOwnFetchWithoutAZoneResultStartsACheck() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    device.engine.fetchError.withLock { $0 = .serviceUnavailable }
    await device.transport.checkBeforeDeletes()
    try await delete(snipID, on: device)
    try await waitUntilCheckFails(on: device)

    device.engine.fetchError.withLock { $0 = nil }
    device.engine.namesFetchedZones.withLock { $0 = false }
    try await device.engine.fetchFromServer()
    try await waitUntilDeleted(deletion: snipID, by: device)
    XCTAssertEqual(device.clock.longWaits.count, 1, "Nothing waited for the repeat")
  }

  func testADeleteAfterAnIdleReconnectDoesNotWait() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    let fetches = device.engine.fetchCount
    device.setOnline(false)
    device.setOnline(true)
    try await waitUntil("The reconnect settles") { device.clock.shortWaits == 1 }
    device.clock.release()
    try await waitUntil("The reconnect fetches") {
      let isApplied = await device.transport.isApplied()
      return device.engine.fetchCount == fetches + 1 && !device.engine.isFetching && isApplied
    }
    try await delete(snipID, on: device)

    let record = await creator.server.fullSnapshot(for: .snip(snipID, in: Self.dataZone))
    XCTAssertNil(record)
    XCTAssertEqual(device.engine.fetchCount, fetches + 1)
  }

  func testAFetchThatStartedBeforeTheUndoWaitEndedDoesNotCount() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let deletion = try await startDelete(on: peer)
    try await device.planAndSend()
    let earlier = device.engine.pauseNextFetch(beforeReturning: false)
    let fetch = Task { try await device.engine.fetchFromServer() }
    try await waitUntil("The fetch has read iCloud") { earlier.isPaused.withLock { $0 } }
    try await editText(ofSnip: creator.snipID, to: "typed elsewhere", in: creator.library)
    try await settle(creator)
    _ = await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)
    try await device.planAndSend()
    earlier.resume()
    try await fetch.value

    try await waitUntil("The edit comes back") {
      await device.engine.sendQueued()
      return try await self.contents(of: peer) == ["typed elsewhere"]
    }
    let deletions = await creator.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)
  }

  func testRelaunchingWhileADeleteWaitsStillSendsIt() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let first = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: first)
    first.engine.fetchError.withLock { $0 = .serviceUnavailable }
    await first.transport.checkBeforeDeletes()
    try await delete(snipID, on: first)
    try await waitUntilCheckFails(on: first)
    await first.transport.reset()

    let device = try await relaunch(first)
    try await device.planAndSend()
    try await waitUntilDeleted(deletion: snipID, by: device)
  }

  func testAnAccountEventWhileADeleteWaitsStillSendsIt() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    device.engine.fetchError.withLock { $0 = .serviceUnavailable }
    await device.transport.checkBeforeDeletes()
    try await delete(snipID, on: device)
    try await waitUntilCheckFails(on: device)
    device.engine.dropPendingChanges()
    await device.transport.handle(.accountChange, from: device.engine)

    device.engine.fetchError.withLock { $0 = nil }
    device.clock.release()
    try await waitUntilDeleted(deletion: snipID, by: device)
  }

  /// Try Again and turning sync off fetch first, then send.
  func testAnExplicitSyncSendsAWaitingDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    device.engine.fetchError.withLock { $0 = .serviceUnavailable }
    await device.transport.checkBeforeDeletes()
    try await delete(snipID, on: device)
    try await waitUntilCheckFails(on: device)
    device.engine.fetchError.withLock { $0 = nil }

    try await device.sync.fetchRemote()
    let sent = try await device.sync.sendPendingUntilSettled()
    XCTAssertTrue(sent.settled)
    let record = await creator.server.fullSnapshot(for: .snip(snipID, in: Self.dataZone))
    XCTAssertNil(record)
  }

  /// Turning sync off fetches, then sends. Here the Undo wait ends in between.
  func testTurningSyncOffDoesNotLeaveTheDeleteBehind() async throws {
    try await turnSyncOff(undoEnds: .duringTheFetch)
  }

  func testSyncStaysOnWhenTheDeleteCannotBeChecked() async throws {
    try await turnSyncOff(undoEnds: .duringTheFetchThenChecksFail)
  }

  func testTurningSyncOffDoesNotMissAWaitThatEndsAfterTheLastPlan() async throws {
    try await turnSyncOff(undoEnds: .afterTheLastPlan)
  }

  /// A file that's too big for iCloud may never be sent, so it can't keep sync on.
  func testAnUnsendableFileDoesNotStopSyncFromTurningOff() async throws {
    let device = try await modeDevice()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    let file = device.creator.root.appendingPathComponent("large.txt")
    try Data("large".utf8).write(to: file)
    _ = try await device.library.perform(.add(
      content: "Has a file", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
      attachmentURLs: [file], requestID: UUID(), now: Date()), sortedBy: .manual)
    device.engine.saveError.withLock {
      $0 = { $0.recordType == CloudAttachmentRecordCodec.payloadRecordType ? .quotaExceeded : nil }
    }
    do {
      _ = try await device.lifecycle.retrySynchronization()
      XCTFail("The file can't be sent")
    } catch let error as CloudSyncIssueError { XCTAssertEqual(error.issue, .iCloudStorageFull) }
    let storeID = try await device.persistence.snapshot().activeStore.id
    let stored = try await device.persistence.libraryForTransition(storeID: storeID)
      .cloudAttachmentStorageSnapshot(namespaceKey: device.creator.namespace.namespaceKey)
    XCTAssertEqual(stored.publications.map(\.lastFailure), [.quotaExceeded], "Sync gave up on the file")
    let sent = await device.creator.server.storedRecordTypes(in: Self.dataZone)
    XCTAssertEqual(sent.filter { $0 == "Snip" }.count, 2, "The snip itself was sent")

    try await turnOffWhenNotBusy(device)
    let isOn = try await device.isOn()
    XCTAssertFalse(isOn)
    let files = await device.creator.server.storedRecordTypes(in: Self.payloadZone)
    XCTAssertEqual(files, [], "The file still can't be sent")
    let kept = try await device.lifecycle.activeLibrary().library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(kept.snips.first { $0.content == "Has a file" }?.attachments.count, 1)
    await device.transport.reset()
  }

  // MARK: Full iCloud storage

  func testTryAgainAfterFreeingSpaceLetsSyncTurnOff() async throws {
    let (device, snipID) = try await deviceWithFullStorage()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    device.engine.saveError.withLock { $0 = nil }
    _ = try await device.lifecycle.retrySynchronization()
    try await assertUploaded(snipID, on: device)
    try await assertSyncTurnsOff(keeping: snipID, on: device)
  }

  /// Nobody presses Try Again. The engine sends what the app planned.
  func testStatusSettlesWhenASnipUploadsAfterFreeingSpace() async throws {
    let (device, _) = try await deviceThatUploadsAfterFreeingSpace()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    try await assertStatus(isFull: false, on: device)
    await device.transport.reset()
  }

  func testSyncTurnsOffWhenASnipUploadedAfterFreeingSpace() async throws {
    let (device, snipID) = try await deviceThatUploadsAfterFreeingSpace()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    try await assertSyncTurnsOff(keeping: snipID, on: device)
  }

  private func deviceThatUploadsAfterFreeingSpace() async throws -> (ModeDevice, UUID) {
    let (device, snipID) = try await deviceWithFullStorage()
    device.engine.saveError.withLock { $0 = nil }
    try await device.lifecycle.scheduleAutomaticSync()
    await device.engine.sendQueued()
    try await assertUploaded(snipID, on: device)
    try await waitUntil("The upload is saved") { await device.transport.isApplied() }
    return (device, snipID)
  }

  /// The snip that didn't fit is gone, so nothing is left to upload.
  func testSyncTurnsOffAfterDeletingTheSnipThatDidNotFit() async throws {
    let (device, snipID) = try await deviceWithFullStorage()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    _ = try await device.library.perform(.delete(ids: [snipID]), sortedBy: .manual)
    try await assertSyncTurnsOff(keeping: device.creator.snipID, on: device)
  }

  func testSyncTurnsOffAfterFreeingSpace() async throws {
    let (device, snipID) = try await deviceWithFullStorage()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    device.engine.saveError.withLock { $0 = nil }
    try await assertSyncTurnsOff(keeping: snipID, on: device)
    try await assertUploaded(snipID, on: device)
  }

  func testSyncStaysOnWhileStorageIsFull() async throws {
    let (device, snipID) = try await deviceWithFullStorage()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    for _ in 0..<2 { try await assertSyncStaysOnForFullStorage(on: device) }
    let kept = try await device.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertTrue(kept.snips.contains { $0.id == snipID })
    await device.transport.reset()
  }

  /// The first version uploaded. The edit made later still doesn't fit.
  func testSyncStaysOnWhenALaterEditDoesNotFit() async throws {
    let (device, snipID) = try await deviceThatUploadsAfterFreeingSpace()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    device.engine.saveError.withLock { $0 = { _ in .quotaExceeded } }
    try await edit(snipID, to: "Edited later", on: device)
    try await assertSyncStaysOnForFullStorage(on: device)
    let kept = try await device.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(kept.snips.first { $0.id == snipID }?.content, "Edited later")

    device.engine.saveError.withLock { $0 = nil }
    try await assertSyncTurnsOff(keeping: snipID, on: device)
  }

  /// One refused send held both snips. Only the first fits now.
  func testAFullStorageErrorStaysUntilEverySnipInItUploads() async throws {
    let (device, first) = try await deviceWithFullStorage()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    let second = try await add("Doesn't fit either", to: device)
    await assertTryAgainReportsFullStorage(on: device)
    let errors = try await savedSendErrors(on: device)
    XCTAssertFalse(errors.isEmpty)
    let secondRecord = CloudKitRecordMapper.recordID(for: .snip(second, in: Self.dataZone))
    device.engine.saveError.withLock { $0 = { $0.recordID == secondRecord ? .quotaExceeded : nil } }
    try await device.lifecycle.scheduleAutomaticSync()
    await device.engine.sendQueued()
    try await waitUntil("The upload is saved") { await device.transport.isApplied() }
    try await assertUploaded(first, on: device)
    try await device.lifecycle.scheduleAutomaticSync()
    let kept = try await savedSendErrors(on: device)
    XCTAssertTrue(kept.isSuperset(of: errors), "The errors stay while a snip is unsent")
    try await assertSyncStaysOnForFullStorage(on: device)

    device.engine.saveError.withLock { $0 = nil }
    try await assertSyncTurnsOff(keeping: second, on: device)
  }

  /// The error is for an edit to a synced snip. Its delete then waits for a check.
  func testAFullStorageErrorStaysWhileTheSnipsDeleteWaits() async throws {
    let device = try await modeDevice()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    let snipID = device.creator.snipID
    device.engine.saveError.withLock { $0 = { _ in .quotaExceeded } }
    try await edit(snipID, to: "Doesn't fit", on: device)
    await assertTryAgainReportsFullStorage(on: device)
    await device.transport.checkBeforeDeletes()
    device.engine.fetchError.withLock { $0 = .serviceUnavailable }
    _ = try await device.library.perform(.delete(ids: [snipID]), sortedBy: .manual)
    try await device.lifecycle.scheduleAutomaticSync()
    await device.engine.sendQueued()
    try await assertUploaded(snipID, on: device)
    try await device.lifecycle.scheduleAutomaticSync()
    try await assertStatus(isFull: true, on: device)

    device.engine.fetchError.withLock { $0 = nil }
    try await turnOffWhenNotBusy(device)
    let isOn = try await device.isOn()
    XCTAssertFalse(isOn)
    let record = await device.creator.server.fullSnapshot(for: .snip(snipID, in: Self.dataZone))
    XCTAssertNil(record, "The delete went out first")
    await device.transport.reset()
  }

  /// A plan leaves out a delete that waits for Undo, but the snip's change still isn't in iCloud.
  func testAFullStorageErrorStaysWhileTheSnipsDeleteWaitsForUndo() async throws {
    let device = try await modeDevice()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    device.engine.saveError.withLock { $0 = { _ in .quotaExceeded } }
    try await edit(device.creator.snipID, to: "Doesn't fit", on: device)
    await assertTryAgainReportsFullStorage(on: device)
    let undo = try await deleteWaitingForUndo(on: device)
    try await device.lifecycle.scheduleAutomaticSync()
    try await assertStatus(isFull: true, on: device)

    XCTAssertTrue(device.persistence.heldDeletes.release(undo))
    try await turnOffWhenNotBusy(device)
    let isOn = try await device.isOn()
    XCTAssertFalse(isOn)
    let record = await device.creator.server.fullSnapshot(
      for: .snip(device.creator.snipID, in: Self.dataZone))
    XCTAssertNil(record, "The delete went out first")
    await device.transport.reset()
  }

  /// iCloud refused the send as a whole, so the error doesn't name the snip.
  func testAFullStorageErrorWithoutRecordsStaysUntilTheSnipUploads() async throws {
    let device = try await modeDevice()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    device.engine.wholeSendError.withLock { $0 = .quotaExceeded }
    let snipID = try await add("Doesn't fit", to: device)
    await assertTryAgainReportsFullStorage(on: device)
    try await device.lifecycle.scheduleAutomaticSync()
    try await device.lifecycle.scheduleAutomaticSync()
    try await assertStatus(isFull: true, on: device)

    device.engine.wholeSendError.withLock { $0 = nil }
    try await assertSyncTurnsOff(keeping: snipID, on: device)
    try await assertUploaded(snipID, on: device)
  }

  /// Another device deletes the snip, so the refused edit moves to a recovered snip with a new ID.
  func testAFullStorageErrorStaysUntilARecoveredEditUploads() async throws {
    let device = try await modeDevice()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    device.engine.saveError.withLock { $0 = { _ in .quotaExceeded } }
    try await edit(device.creator.snipID, to: "Doesn't fit", on: device)
    await assertTryAgainReportsFullStorage(on: device)
    let errors = try await savedSendErrors(on: device)
    XCTAssertFalse(errors.isEmpty)
    _ = try await device.creator.library.perform(.delete(ids: [device.creator.snipID]), sortedBy: .manual)
    try await settle(device.creator)
    try await device.engine.fetchFromServer()
    try await waitUntil("The edit is recovered") {
      try await device.library.checkedSnapshot(sortedBy: .manual).snips.contains {
        $0.content == "Doesn't fit" && $0.id != device.creator.snipID
      }
    }
    try await device.lifecycle.scheduleAutomaticSync()
    let kept = try await savedSendErrors(on: device)
    XCTAssertTrue(kept.isSuperset(of: errors), "The errors stay while the edit is unsent")

    device.engine.saveError.withLock { $0 = nil }
    await device.engine.sendQueued()
    try await waitUntil("The errors clear") { try await self.savedSendErrors(on: device).isEmpty }
    await device.transport.reset()
  }

  /// The snip and its file were refused together. Now only the file doesn't fit.
  func testStatusStillSaysFullWhenOnlyAFileDoesNotFit() async throws {
    let device = try await modeDevice()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    let file = device.creator.root.appendingPathComponent("large.txt")
    try Data("large".utf8).write(to: file)
    device.engine.saveError.withLock { $0 = { _ in .quotaExceeded } }
    let snipID = try await add("Has a file", file: file, to: device)
    await assertTryAgainReportsFullStorage(on: device)
    device.engine.saveError.withLock {
      $0 = { $0.recordType == CloudAttachmentRecordCodec.payloadRecordType ? .quotaExceeded : nil }
    }
    try await device.lifecycle.scheduleAutomaticSync()
    await device.engine.sendQueued()
    try await waitUntil("The upload is saved") { await device.transport.isApplied() }
    try await assertUploaded(snipID, on: device)
    try await assertStatus(isFull: true, on: device)
    try await assertSyncTurnsOff(keeping: snipID, on: device)
  }

  /// The saved errors themselves, because a new refusal would hide one that was removed too early.
  private func savedSendErrors(on device: ModeDevice) async throws -> Set<UUID> {
    let events = try await device.records().library
      .cloudFullRecoveryEvents(namespaceKey: device.creator.namespace.namespaceKey)
    return Set(events.filter { $0.kind == .terminalSend }.map(\.batchID))
  }

  private func assertStatus(isFull: Bool, on device: ModeDevice, line: UInt = #line) async throws {
    if !isFull {
      try await waitUntil("Settings stops saying storage is full") {
        if case .settled = try await device.records().syncStatus() { true } else { false }
      }
    }
    switch try await device.records().syncStatus() {
    case .settled: XCTAssertFalse(isFull, "Settings should say storage is full", line: line)
    case .issue(.iCloudStorageFull): XCTAssertTrue(isFull, "Storage is no longer full", line: line)
    case let status: XCTFail("Unexpected status: \(status)", line: line)
    }
  }

  private func assertSyncStaysOnForFullStorage(on device: ModeDevice, line: UInt = #line) async throws {
    do {
      try await turnOffWhenNotBusy(device)
      XCTFail("A change still isn't in iCloud", line: line)
    } catch let error as CloudSyncIssueError { XCTAssertEqual(error.issue, .iCloudStorageFull, line: line) }
    let isOn = try await device.isOn()
    XCTAssertTrue(isOn, line: line)
  }

  private func assertTryAgainReportsFullStorage(on device: ModeDevice, line: UInt = #line) async {
    do {
      _ = try await device.lifecycle.retrySynchronization()
      XCTFail("Storage is full", line: line)
    } catch {
      XCTAssertEqual((error as? CloudSyncIssueError)?.issue, .iCloudStorageFull, line: line)
    }
  }

  private func add(_ content: String, file: URL? = nil, to device: ModeDevice) async throws -> UUID {
    let added = try await device.library.perform(.add(
      content: content, origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
      attachmentURLs: file.map { [$0] } ?? [], requestID: UUID(), now: Date()), sortedBy: .manual)
    guard case .add(.added(let id)) = added.outcome else { throw SnipLibraryError.snipNotFound }
    return id
  }

  private func edit(_ snipID: UUID, to content: String, on device: ModeDevice) async throws {
    let storeID = try await device.persistence.snapshot().activeStore.id
    try await editText(
      ofSnip: snipID, to: content, in: device.persistence.libraryForTransition(storeID: storeID))
  }

  /// A new snip that iCloud has refused for lack of space.
  private func deviceWithFullStorage() async throws -> (ModeDevice, UUID) {
    let device = try await modeDevice()
    device.engine.saveError.withLock { $0 = { _ in .quotaExceeded } }
    let snipID = try await add("Doesn't fit", to: device)
    await assertTryAgainReportsFullStorage(on: device)
    return (device, snipID)
  }

  private func assertUploaded(
    _ snipID: UUID, on device: ModeDevice, line: UInt = #line
  ) async throws {
    let record = await device.creator.server.fullSnapshot(for: .snip(snipID, in: Self.dataZone))
    XCTAssertNotNil(record, "The snip is in iCloud", line: line)
  }

  private func assertSyncTurnsOff(
    keeping snipID: UUID, on device: ModeDevice, line: UInt = #line
  ) async throws {
    do { try await turnOffWhenNotBusy(device) } catch { XCTFail("Turning sync off failed: \(error)", line: line) }
    let isOn = try await device.isOn()
    XCTAssertFalse(isOn, line: line)
    let kept = try await device.lifecycle.activeLibrary().library.checkedSnapshot(sortedBy: .manual)
    XCTAssertTrue(kept.snips.contains { $0.id == snipID }, line: line)
    await device.transport.reset()
  }

  /// The app offers this device's copy after any refusal.
  func testSyncCanTurnOffFromThisDevicesCopyWhenICloudCannotBeRead() async throws {
    let device = try await modeDevice()
    defer { try? FileManager.default.removeItem(at: device.creator.root) }
    _ = try await device.library.perform(.delete(ids: [device.creator.snipID]), sortedBy: .manual)
    device.engine.fetchError.withLock { $0 = .serviceUnavailable }
    do {
      try await device.lifecycle.disableICloudSync(.refreshThenCopy)
      XCTFail("Sync can't turn off this way without iCloud")
    } catch {}
    device.control.fails.withLock { $0 = true }

    try await turnOffWhenNotBusy(device, .useCurrentCache)
    let isOn = try await device.isOn()
    XCTAssertFalse(isOn)
    await device.transport.reset()
  }

  private enum UndoEnd { case duringTheFetch, duringTheFetchThenChecksFail, afterTheLastPlan }

  private func turnSyncOff(undoEnds: UndoEnd) async throws {
    let checkFails = undoEnds == .duringTheFetchThenChecksFail
    let device = try await modeDevice()
    let (creator, engine) = (device.creator, device.engine)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let undo = try await deleteWaitingForUndo(on: device)
    let held = device.persistence.heldDeletes
    let fetches = engine.fetchCount
    let endUndo: @Sendable () -> Void = {
      guard engine.fetchCount > fetches, held.release(undo), checkFails else { return }
      engine.fetchError.withLock { $0 = .serviceUnavailable }
    }
    if undoEnds == .afterTheLastPlan { device.plans.onPlan(endUndo) } else { device.control.onRead(endUndo) }
    var issue: SyncedContentSyncIssue?
    do {
      try await device.lifecycle.disableICloudSync(.refreshThenCopy)
    } catch let error as CloudSyncIssueError {
      issue = error.issue
    } catch SyncModePersistenceError.transitionInProgress {
      // Background sync can briefly keep the library busy. The delete must have gone out even then.
      let record = await creator.server.fullSnapshot(for: .snip(creator.snipID, in: Self.dataZone))
      XCTAssertNil(record, "The delete was not sent before sync was refused")
      try await turnOffWhenNotBusy(device)
    }

    XCTAssertFalse(held.isHolding, "The wait ended while sync was turning off")
    let isInICloud = await creator.server.fullSnapshot(for: .snip(creator.snipID, in: Self.dataZone)) != nil
    let isOn = try await device.isOn()
    XCTAssertTrue(!isInICloud || isOn, "Sync turned off and the delete was never sent")
    XCTAssertEqual(isInICloud, checkFails)
    XCTAssertEqual(isOn, checkFails)
    XCTAssertEqual(issue != nil, checkFails)
    if checkFails {
      engine.fetchError.withLock { $0 = nil }
      _ = try await device.lifecycle.retrySynchronization()
      let record = await creator.server.fullSnapshot(for: .snip(creator.snipID, in: Self.dataZone))
      XCTAssertNil(record, "The delete still goes out")
    }
    await device.transport.reset()
  }

  /// Deletes the creator's snip as if a file of it were only in iCloud, and returns the open Undo.
  private func deleteWaitingForUndo(on device: ModeDevice) async throws -> UUID {
    let snipID = device.creator.snipID
    _ = try await device.library.perform(.delete(ids: [snipID]), sortedBy: .manual)
    let undo = UUID()
    let storeURL = await device.persistence.storeFileURL(try await device.persistence.snapshot().activeStore)
    device.persistence.heldDeletes.hold([snipID], for: undo)
    device.persistence.heldDeletes.save(needed: [snipID], removed: [snipID],
      in: SnipLibraryStore(url: storeURL.appendingPathExtension("lock")))
    return undo
  }

  private func turnOffWhenNotBusy(
    _ device: ModeDevice, _ choice: SyncedContentDisableChoice = .refreshThenCopy
  ) async throws {
    try await waitUntil("Sync turns off") {
      do {
        try await device.lifecycle.disableICloudSync(choice)
        return true
      } catch SyncModePersistenceError.transitionInProgress { return false }
    }
  }

  private struct ModeDevice {
    let creator: AttachmentClient
    let persistence: SwiftDataSyncModePersistence
    let engine: ServerRecordEngine
    let transport: CloudKitRecordTransport
    let plans: PlanHook
    let control: ControlReadHook
    let lifecycle: SnipSnapICloudSyncLifecycle
    let library: any SnipLibrary

    func isOn() async throws -> Bool { try await persistence.snapshot().activeStore.kind == .iCloudSync }

    func records() async throws -> CloudFullSyncPersistence {
      let storeID = try await persistence.snapshot().activeStore.id
      return CloudFullSyncPersistence(
        library: try await persistence.libraryForTransition(storeID: storeID), namespace: creator.namespace,
        dataZone: CloudAttachmentTransferTests.dataZone, payloadZone: CloudAttachmentTransferTests.payloadZone)
    }
  }

  /// A device with sync turned on in the app's own sync mode, holding the creator's text snip.
  private func modeDevice() async throws -> ModeDevice {
    let creator = try await makeAttachmentClient(files: [], content: "Deleted here")
    try await settle(creator)
    let namespace = creator.namespace
    let collection = CloudCollectionDescriptor(
      generation: namespace.generation, metadataZone: Self.dataZone, payloadZone: Self.payloadZone)
    await creator.server.seedControl(collection)
    let root = creator.root.appendingPathComponent("mode")
    let persistence = try SwiftDataSyncModePersistence(rootURL: root)
    try await persistence.seedEmptyActiveStore(namespace: namespace.binding)
    let engine = ServerRecordEngine(server: creator.server, cursors: [:])
    let clock = CheckClock()
    let transport = CloudKitRecordTransport(
      namespace: namespace, automaticallyFetchedZones: [Self.dataZone],
      diagnostics: AppDiagnosticRecorder(record: { _ in }), now: { clock.now },
      sleep: { try await clock.sleep($0) }, readRecords: { _, _ in [:] }, makeEngine: { _, _, _ in engine })
    engine.transport.withLock { $0 = transport }
    runningTransports.withLock { $0.append(transport) }
    let plans = PlanHook(base: transport)
    let control = ControlReadHook(base: FakeCloudControlTransport(server: creator.server))
    let lifecycle = SnipSnapICloudSyncLifecycle(
      rootURL: root, sourceLibrary: try JSONSnipLibrary(fileURL: creator.root.appendingPathComponent("source.json")),
      syncModeStore: SnipSyncModeStore(persistence), cloudScope: namespace.cloudScope,
      accountLineage: namespace.accountLineage, ownerName: Self.dataZone.ownerName,
      controlTransport: control, makeRecordTransport: { _ in plans }, makeDescriptor: { collection })
    _ = try await lifecycle.retrySynchronization()
    let library = try await lifecycle.activeLibrary().library
    let received = try await library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(try XCTUnwrap(received.snips.first).id, creator.snipID)
    return ModeDevice(
      creator: creator, persistence: persistence, engine: engine, transport: transport, plans: plans,
      control: control, lifecycle: lifecycle, library: library)
  }

  // MARK: What happens meanwhile

  func testUndoDuringTheCheckWins() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Undone", to: creator, and: device)
    device.engine.fetchError.withLock { $0 = .serviceUnavailable }
    await device.transport.checkBeforeDeletes()
    let deletion = try await startDelete(on: peer, ids: [snipID])
    try await device.planAndSend()
    try await waitUntilCheckFails(on: device)
    try await deletion.undo()
    try await device.planAndSend()

    device.engine.fetchError.withLock { $0 = nil }
    try await device.engine.fetchFromServer()
    try await waitUntil("The fetch is saved") { await device.transport.isApplied() }
    try await device.planAndSend()

    let deletions = await creator.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0)
    try await settle(creator)
    for client in [peer, creator] {
      let kept = try await contents(of: client)
      XCTAssertTrue(kept.contains("Undone"))
    }
  }

  /// The snips move to Inbox in iCloud first. Their list goes later.
  func testOtherWorkGoesOutAheadOfAWaitingListDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let created = try await creator.library.perform(
      .createList(name: "Work", systemImage: "folder"), sortedBy: .manual)
    guard case .listCreated(let list) = created.outcome else { return XCTFail("Expected a list") }
    let snipID = try await addText("In the list", listID: list.id, to: creator)
    try await settle(creator)
    try await device.receive()
    device.engine.fetchError.withLock { $0 = .serviceUnavailable }
    await device.transport.checkBeforeDeletes()
    _ = try await peer.library.perform(.deleteList(id: list.id), sortedBy: .manual)
    try await editText(ofSnip: snipID, to: "Edited while waiting", in: peer.library)
    let added = try await addText("Added while waiting", to: peer)
    try await device.planAndSend()
    try await waitUntilCheckFails(on: device)

    try await settle(creator)
    let meanwhile = try await creator.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertTrue(meanwhile.lists.contains { $0.id == list.id }, "The list's delete waits")
    XCTAssertEqual(meanwhile.snips.first { $0.id == snipID }?.content, "Edited while waiting")
    XCTAssertEqual(meanwhile.snips.first { $0.id == snipID }?.listID, SnipList.inbox.id)
    XCTAssertTrue(meanwhile.snips.contains { $0.id == added })

    device.engine.fetchError.withLock { $0 = nil }
    device.clock.release()
    try await waitUntil("The list's delete goes out") {
      await device.engine.sendQueued()
      return await creator.server.fullSnapshot(for: .list(list.id, in: Self.dataZone)) == nil
    }
    try await settle(creator)
    let after = try await creator.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertFalse(after.lists.contains { $0.id == list.id })
    XCTAssertEqual(Set(after.snips.map(\.id)), Set(meanwhile.snips.map(\.id)))
  }

  func testANetworkThatComesAndGoesCausesOneCheck() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    device.setOnline(false)
    try await delete(snipID, on: device)
    let fetches = device.engine.fetchCount
    for isOnline in [true, false, true, false, true] {
      device.setOnline(isOnline)
      // Releasing the clock wakes only a wait that has begun, so each change has to take effect first.
      try await waitUntil(isOnline ? "The reconnect waits" : "The reconnect's wait is cancelled") {
        device.clock.activeShortWaits == (isOnline ? 1 : 0)
      }
    }
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(device.engine.fetchCount, fetches)

    device.clock.release()
    try await waitUntilDeleted(deletion: snipID, by: device)
    XCTAssertEqual(device.engine.fetchCount, fetches + 1)
  }

  func testNothingRepeatsOffline() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let device = try await connect(peer)
    let snipID = try await addSyncedText("Before", to: creator, and: device)
    device.setOnline(false)
    let fetches = device.engine.fetchCount
    try await delete(snipID, on: device)
    try await Task.sleep(for: .milliseconds(50))

    XCTAssertEqual(device.engine.fetchCount, fetches)
    XCTAssertEqual(device.clock.longWaits, [])
  }

  // MARK: Helpers

  /// `client`'s library on the app's transport, after its first fetch.
  private func connect(_ client: AttachmentClient) async throws -> CheckedDevice {
    let device = try CheckedDevice(client, cursors: [:])
    await device.configure()
    try await device.sync.prepareAutomaticSync()
    await device.transport.requestFetch()
    try await waitUntil("The first fetch ends") {
      let isApplied = await device.transport.isApplied()
      return device.engine.fetchCount == 1 && isApplied
    }
    return device
  }

  private func relaunch(_ device: CheckedDevice) async throws -> CheckedDevice {
    let relaunched = try CheckedDevice(reopened(device.client), cursors: device.engine.cursors.withLock { $0 })
    await relaunched.configure()
    return relaunched
  }

  private func addText(
    _ content: String, listID: UUID = SnipList.inbox.id, to client: AttachmentClient
  ) async throws -> UUID {
    let result = try await client.library.perform(.add(
      content: content, origin: .quickEntry, source: nil, listID: listID,
      attachmentURLs: [], requestID: UUID(), now: Date()
    ), sortedBy: .manual)
    guard case .add(.added(let id)) = result.outcome else { throw SnipLibraryError.snipNotFound }
    return id
  }

  private func addSyncedText(
    _ content: String, to creator: AttachmentClient, and device: CheckedDevice
  ) async throws -> UUID {
    let id = try await addText(content, to: creator)
    try await settle(creator)
    try await device.receive()
    let received = try await contents(of: device.client)
    XCTAssertTrue(received.contains(content))
    return id
  }

  private func delete(_ snipID: UUID, on device: CheckedDevice) async throws {
    _ = try await device.client.library.perform(.delete(ids: [snipID]), sortedBy: .manual)
    try await device.planAndSend()
  }

  /// Waits for the offline notice to take the delete out of the queue. The caller checks what was sent.
  private func letEngineGiveBackDelete(on device: CheckedDevice) async {
    for _ in 0..<400 where !device.engine.pendingRecordZoneChanges.isEmpty {
      try? await Task.sleep(for: .milliseconds(5))
    }
  }

  private func assertNoDeleteReachedICloud(_ client: AttachmentClient, line: UInt = #line) async {
    let deletions = await client.server.acceptedDeletionCount()
    XCTAssertEqual(deletions, 0, "The delete reached iCloud before the other device's change arrived", line: line)
  }

  private func contents(of client: AttachmentClient) async throws -> [String] {
    try await client.library.checkedSnapshot(sortedBy: .manual).snips.map(\.content)
  }

  private func waitUntilDeleted(
    deletion snipID: UUID, by device: CheckedDevice, line: UInt = #line
  ) async throws {
    try await waitUntil("The delete goes out", line: line) {
      await device.engine.sendQueued()
      return await device.client.server.fullSnapshot(for: .snip(snipID, in: Self.dataZone)) == nil
    }
  }

  /// The three quick tries of one check.
  private func waitUntilCheckFails(on device: CheckedDevice, line: UInt = #line) async throws {
    try await waitUntil("The check fails", line: line) {
      device.engine.failedFetchCount == 3 && device.clock.longWaits.count == 1
    }
  }

  private func waitUntil(
    _ what: String, line: UInt = #line, _ condition: () async throws -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
      if try await condition() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("Timed out: \(what)", line: line)
    // The test is about to delete the stores, so sync must stop first.
    for transport in runningTransports.withLock({ $0 }) { await transport.reset() }
    throw CancellationError()
  }
}

private let runningTransports = Mutex<[CloudKitRecordTransport]>([])

/// A client's library, synced the way the app does it.
private final class CheckedDevice: Sendable {
  let client: AttachmentClient
  let engine: ServerRecordEngine
  let transport: CloudKitRecordTransport
  let sync: CloudFullSyncCoordinator
  let clock = CheckClock()
  private let network: AsyncStream<Bool>.Continuation

  init(_ client: AttachmentClient, cursors: [CloudZoneID: Int]) throws {
    let engine = ServerRecordEngine(server: client.server, cursors: cursors)
    let (updates, network) = AsyncStream.makeStream(of: Bool.self)
    let transport = CloudKitRecordTransport(
      namespace: client.namespace, automaticallyFetchedZones: [CloudAttachmentTransferTests.dataZone],
      diagnostics: AppDiagnosticRecorder(record: { _ in }), now: { [clock] in clock.now },
      sleep: { [clock] in try await clock.sleep($0) },
      readRecords: { _, _ in [:] }, makeEngine: { _, _, _ in engine }, networkUpdates: { updates })
    let sync = CloudFullSyncCoordinator(
      store: client.store, transport: transport,
      fetchScope: .zones([CloudAttachmentTransferTests.dataZone]))
    engine.transport.withLock { $0 = transport }
    runningTransports.withLock { $0.append(transport) }
    self.client = client
    self.engine = engine
    self.transport = transport
    self.sync = sync
    self.network = network
    network.yield(true)
  }

  deinit { network.finish() }

  func setOnline(_ isOnline: Bool) {
    engine.isOnline.withLock { $0 = isOnline }
    network.yield(isOnline)
  }

  func configure(workAvailable: (@Sendable () async -> Void)? = nil) async {
    await transport.configureAutomaticSync(
      workAvailableHandler: workAvailable ?? { [sync] in _ = try? await sync.processAutomaticChanges() },
      recordSendGate: {},
      takeEndedUndoWait: { [library = client.library] in library.takeEndedUndoWait() })
  }

  /// What the app does after a change, with an engine that sends at once.
  func planAndSend() async throws {
    try await sync.prepareAutomaticSync()
    await engine.sendQueued()
  }

  func receive() async throws {
    try await engine.fetchFromServer()
    while await !transport.isApplied() { try await Task.sleep(for: .milliseconds(5)) }
  }
}

/// Runs a step after each plan reaches the app's real transport.
private final class PlanHook: CloudRecordTransport, CloudAutomaticSyncConfiguring, CloudAutomaticSyncScheduling {
  // Called through the protocols, so an actor's own methods win over the protocols' async defaults.
  private let base: any CloudRecordTransport & CloudAutomaticSyncConfiguring & CloudAutomaticSyncScheduling
  private let step = Mutex<(@Sendable () -> Void)?>(nil)

  init(base: CloudKitRecordTransport) { self.base = base }

  func onPlan(_ value: @escaping @Sendable () -> Void) { step.withLock { $0 = value } }

  func scheduleAutomaticSync(_ batch: CloudOutboundBatch) async throws {
    try await base.scheduleAutomaticSync(batch)
    step.withLock { $0 }?()
  }

  func requestFetch() async { await base.requestFetch() }

  func configureAutomaticSync(
    workAvailableHandler: @escaping WorkAvailableHandler, recordSendGate: @escaping RecordSendGate,
    takeEndedUndoWait: @escaping EndedUndoWait
  ) async {
    await base.configureAutomaticSync(
      workAvailableHandler: workAvailableHandler, recordSendGate: recordSendGate,
      takeEndedUndoWait: takeEndedUndoWait)
  }

  func start(state: CloudEngineStateEnvelope?) async throws { try await base.start(state: state) }
  func start(
    state: CloudEngineStateEnvelope?, initialOutbound: CloudOutboundBatch?,
    outboundAdmission: CloudRecordOutboundAdmission
  ) async throws {
    try await base.start(state: state, initialOutbound: initialOutbound, outboundAdmission: outboundAdmission)
  }
  func reset() async { await base.reset() }
  func fetch(scope: CloudFetchScope) async throws -> CloudFetchedBatch { try await base.fetch(scope: scope) }
  func send(_ batch: CloudOutboundBatch) async throws -> CloudSentBatch { try await base.send(batch) }
  func confirmApplied(_ batchID: UUID) async throws { try await base.confirmApplied(batchID) }
  func confirmApplied(_ batchID: UUID, outboundAdmission: CloudRecordOutboundAdmission) async throws {
    try await base.confirmApplied(batchID, outboundAdmission: outboundAdmission)
  }
  func pendingEvent() async -> CloudRecordTransportEvent? { await base.pendingEvent() }
  func finishCurrentSyncCycle() async throws { try await base.finishCurrentSyncCycle() }
  func fetchRecord(_ id: CloudRecordID, fields: Set<String>) async throws -> CloudRecordSnapshot? {
    try await base.fetchRecord(id, fields: fields)
  }
  func fetchAsset(
    _ id: CloudRecordID, field: String, destination: CloudAssetDestination
  ) async throws -> CloudAssetReceipt? {
    try await base.fetchAsset(id, field: field, destination: destination)
  }
}

/// Runs a step each time the app reads the collection's control record.
private final class ControlReadHook: CloudCollectionControlTransport {
  private let base: FakeCloudControlTransport
  private let step = Mutex<(@Sendable () -> Void)?>(nil)

  init(base: FakeCloudControlTransport) { self.base = base }

  let fails = Mutex(false)

  func onRead(_ value: @escaping @Sendable () -> Void) { step.withLock { $0 = value } }

  func fetchControl() async throws -> CloudCollectionControlRecord? {
    step.withLock { $0 }?()
    if fails.withLock({ $0 }) { throw CloudTransportError.fetchFailed }
    return await base.fetchControl()
  }

  func createZones(_ zones: Set<CloudZoneID>) async throws { await base.createZones(zones) }

  func saveControl(
    _ descriptor: CloudCollectionDescriptor, replacing version: Data?
  ) async throws -> CloudCollectionControlSaveResult {
    await base.saveControl(descriptor, replacing: version)
  }

  func deleteZones(_ zones: Set<CloudZoneID>) async throws { try await base.deleteZones(zones) }
}

/// Backoff ends at once. Longer waits last until the test releases them.
private final class CheckClock: Sendable {
  private struct State {
    var releases = 0
    var shortWaits = 0
    var activeShortWaits = 0
    var longWaits: [Duration] = []
    var elapsed = Duration.zero
  }

  private let origin = ContinuousClock.now
  private let state = Mutex(State())

  var shortWaits: Int { state.withLock { $0.shortWaits } }
  var activeShortWaits: Int { state.withLock { $0.activeShortWaits } }
  var longWaits: [Duration] { state.withLock { $0.longWaits } }

  var now: ContinuousClock.Instant { origin.advanced(by: state.withLock { $0.elapsed }) }

  func release() { state.withLock { $0.releases += 1 } }
  func advance(_ duration: Duration) { state.withLock { $0.elapsed += duration } }

  func sleep(_ duration: Duration) async throws {
    // Retries wait 1 and 2 seconds, so a reconnect's wait can be told apart.
    let isReconnect = duration == CloudKitRecordTransport.reconnectDelay
    let isRepeat = duration >= CloudKitRecordTransport.deleteCheckInterval
    let start = state.withLock { state in
      if isReconnect {
        state.shortWaits += 1
        state.activeShortWaits += 1
      }
      if isRepeat { state.longWaits.append(duration) }
      return state.releases
    }
    defer { if isReconnect { state.withLock { $0.activeShortWaits -= 1 } } }
    while isReconnect || isRepeat, state.withLock({ $0.releases }) == start {
      try await Task.sleep(for: .milliseconds(2))
    }
    state.withLock { $0.elapsed += duration }
  }
}

/// CKSyncEngine's events and queue, with the fake server as iCloud. It sends when the test says so.
private final class ServerRecordEngine: CloudKitRecordEngine {
  final class Pause: Sendable {
    let beforeReturning: Bool
    let isPaused = Mutex(false)
    let isDone = Mutex(false)
    private let isResumed = Mutex(false)

    init(beforeReturning: Bool) { self.beforeReturning = beforeReturning }

    func resume() { isResumed.withLock { $0 = true } }

    func wait() async throws {
      isPaused.withLock { $0 = true }
      while !isResumed.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(2)) }
      isDone.withLock { $0 = true }
    }
  }

  let transport = Mutex<CloudKitRecordTransport?>(nil)
  let isOnline = Mutex(true)
  let fetchError = Mutex<CKError.Code?>(nil)
  let zoneError = Mutex<CKError.Code?>(nil)
  let sendError = Mutex<CKError.Code?>(nil)
  let saveError = Mutex<(@Sendable (CKRecord) -> CKError.Code?)?>(nil)
  /// How many of the next fetches iCloud answers with an expired position.
  let expiredFetches = Mutex(0)
  /// Fails an explicit send before the engine asks for records.
  let wholeSendError = Mutex<CKError.Code?>(nil)
  let namesFetchedZones = Mutex(true)
  let cursors: Mutex<[CloudZoneID: Int]>
  private let server: FakeCloudServer
  private let fetches = Mutex(0)
  private let failedFetches = Mutex(0)
  private let running = Mutex(0)
  private let fetchGate = AsyncOperationGate()
  private let pause = Mutex<Pause?>(nil)
  private let records = Mutex<[CKSyncEngine.PendingRecordZoneChange]>([])
  private let zones = Mutex<[CKSyncEngine.PendingDatabaseChange]>([])

  init(server: FakeCloudServer, cursors: [CloudZoneID: Int]) {
    self.server = server
    self.cursors = Mutex(cursors)
  }

  var fetchCount: Int { fetches.withLock { $0 } }
  var isFetching: Bool { running.withLock { $0 } > 0 }
  var failedFetchCount: Int { failedFetches.withLock { $0 } }
  var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] { records.withLock { $0 } }
  var pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] { zones.withLock { $0 } }

  func add(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
    records.withLock { records in records += changes.filter { !records.contains($0) } }
  }

  func remove(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
    records.withLock { $0.removeAll { changes.contains($0) } }
  }

  func add(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
    zones.withLock { zones in zones += changes.filter { !zones.contains($0) } }
  }

  func remove(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
    zones.withLock { $0.removeAll { changes.contains($0) } }
  }

  /// CKSyncEngine forgets its queue when the account changes.
  func dropPendingChanges() { records.withLock { $0 = [] } }

  /// Pauses the next fetch once it has read iCloud, or once it has only to return.
  func pauseNextFetch(beforeReturning: Bool) -> Pause {
    let value = Pause(beforeReturning: beforeReturning)
    pause.withLock { $0 = value }
    return value
  }

  func fetchChanges(_ options: CKSyncEngine.FetchChangesOptions) async throws { try await fetchFromServer() }
  func sendChanges(_ options: CKSyncEngine.SendChangesOptions) async throws {
    if let code = wholeSendError.withLock({ $0 }) { throw CKError(code) }
    await sendQueued()
  }

  func fetchFromServer(overlapping: Bool = false) async throws {
    if overlapping { return try await fetchNow() }
    try await fetchGate.withLease { try await self.fetchNow() }
  }

  private func fetchNow() async throws {
    fetches.withLock { $0 += 1 }
    running.withLock { $0 += 1 }
    defer { running.withLock { $0 -= 1 } }
    let paused = pause.withLock { pause in
      defer { pause = nil }
      return pause
    }
    if !isOnline.withLock({ $0 }) { throw CKError(.networkUnavailable) }
    if let code = fetchError.withLock({ $0 }) {
      failedFetches.withLock { $0 += 1 }
      throw CKError(code)
    }
    await emit(.willFetchChanges)
    let zone = CloudAttachmentTransferTests.dataZone
    let zoneID = CloudKitRecordMapper.zoneID(for: zone)
    let isExpired = expiredFetches.withLock { count in
      defer { count = max(0, count - 1) }
      return count > 0
    }
    if isExpired {
      // The app then starts an engine that reads everything.
      cursors.withLock { $0 = [:] }
      await emit(.didFetchRecordZoneChanges(zoneID: zoneID, error: CKError(.changeTokenExpired)))
    } else if let code = zoneError.withLock({ $0 }) {
      await emit(.didFetchRecordZoneChanges(zoneID: zoneID, error: CKError(code)))
    } else {
      let (batch, next) = await server.changes(
        after: cursors.withLock { $0 }, scope: .zones([zone]), failures: [:])
      if paused?.beforeReturning == false { try await paused?.wait() }
      var saved: [CKRecord] = []
      var deleted: [CKRecord.ID] = []
      for item in batch.items {
        switch item {
        case .record(let snapshot): saved.append(try snapshot.shadow.record())
        case .deleted(let id): deleted.append(CloudKitRecordMapper.recordID(for: id))
        case .failed: break
        }
      }
      cursors.withLock { $0 = next }
      if !saved.isEmpty || !deleted.isEmpty {
        await emit(.fetchedRecordZoneChanges(modifications: saved, deletions: deleted))
      }
      if namesFetchedZones.withLock({ $0 }) {
        await emit(.didFetchRecordZoneChanges(zoneID: zoneID, error: nil))
      }
    }
    await emit(.stateUpdate(Self.serialization))
    await emit(.didFetchChanges)
    if paused?.beforeReturning == true { try await paused?.wait() }
  }

  func sendQueued() async {
    guard isOnline.withLock({ $0 }), !pendingRecordZoneChanges.isEmpty,
      let transport = transport.withLock({ $0 }) else { return }
    await emit(.willSendChanges)
    var tried: Set<CKRecord.ID> = []
    while let batch = await transport.nextRecordZoneChangeBatch(scope: .all, from: self) {
      let ids = Set(batch.recordsToSave.map(\.recordID) + batch.recordIDsToDelete)
      guard tried.isDisjoint(with: ids) else { break }
      tried.formUnion(ids)
      if let code = sendError.withLock({ $0 }) {
        await emit(.sentRecordZoneChanges(
          savedRecords: [], deletedRecordIDs: [],
          failedRecordSaves: batch.recordsToSave.map { ($0.recordID, CKError(code)) },
          failedRecordDeletes: batch.recordIDsToDelete.map { ($0, CKError(code)) }))
        break
      }
      do {
        try await save(batch)
      } catch {
        XCTFail("The fake server refused a batch: \(error)")
      }
    }
    await emit(.didSendChanges)
  }

  private func save(_ batch: CKSyncEngine.RecordZoneChangeBatch) async throws {
    let refuses = saveError.withLock { $0 }
    let failed = batch.recordsToSave.compactMap { record in
      refuses?(record).map { (recordID: record.recordID, error: CKError($0)) }
    }
    let accepted = batch.recordsToSave.filter { record in !failed.contains { $0.recordID == record.recordID } }
    var operations: [CloudOutboundOperation] = []
    for record in accepted {
      let snapshot = try CloudKitRecordMapper.snapshot(record)
      operations.append(.save(CloudRecordDraft(
        id: snapshot.id, recordType: snapshot.recordType, schemaVersion: snapshot.schemaVersion,
        routingFields: snapshot.routingFields, encryptedFields: snapshot.encryptedFields,
        base: await server.fullSnapshot(for: snapshot.id)?.shadow)))
    }
    operations += batch.recordIDsToDelete.map { .delete(CloudKitRecordMapper.id(for: $0), base: nil) }
    let sent = try await server.send(CloudOutboundBatch(operations: operations), failures: [:])
    var saved: [CKRecord] = []
    for case .saved(let snapshot) in sent.items { saved.append(try snapshot.shadow.record()) }
    remove(pendingRecordZoneChanges: accepted.map { .saveRecord($0.recordID) }
      + batch.recordIDsToDelete.map { .deleteRecord($0) })
    await emit(.sentRecordZoneChanges(
      savedRecords: saved, deletedRecordIDs: batch.recordIDsToDelete,
      failedRecordSaves: failed, failedRecordDeletes: []))
  }

  private func emit(_ event: CloudKitRecordEngineEvent) async {
    await transport.withLock { $0 }?.handle(event, from: self)
  }

  /// Decodes as a saved CKSyncEngine state, so a relaunch can start from it.
  static let serialization = Data(#"{"data":""}"#.utf8)
}

private extension CloudKitRecordTransport {
  /// Async callers otherwise bind to the protocol's default, which has no events.
  func isApplied() -> Bool { pendingEvent() == nil }
}
