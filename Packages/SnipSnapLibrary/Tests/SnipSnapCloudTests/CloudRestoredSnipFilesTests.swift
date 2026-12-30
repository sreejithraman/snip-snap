import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

/// Another device's edit reaches iCloud before this device's delete, so the snip comes back
/// (ADR 0014). Its files must come back too, on both devices and in iCloud.
extension CloudAttachmentTransferTests {
  private enum DeleteProgress { case notPlanned, planned, sendFailed }
  private enum Relaunch { case beforeFetch, beforeApply, afterFetch }

  func testAFileAddedHereSurvivesAnEditThatBeatsAnUnplannedDelete() async throws {
    try await assertFileSurvives(onCreator: true, .notPlanned)
  }

  func testAFileAddedHereSurvivesAnEditThatBeatsAPlannedDelete() async throws {
    try await assertFileSurvives(onCreator: true, .planned)
  }

  func testAFileAddedHereSurvivesAnEditThatArrivesWhileTheDeleteIsSending() async throws {
    try await assertFileSurvives(onCreator: true, .sendFailed)
  }

  /// Opening the app plans the delete before it fetches.
  func testAFileAddedHereSurvivesARelaunchBeforeTheEditArrives() async throws {
    try await assertFileSurvives(onCreator: true, .notPlanned, relaunch: .beforeFetch)
  }

  func testAFileAddedHereSurvivesARelaunchBeforeTheFetchedEditIsApplied() async throws {
    try await assertFileSurvives(onCreator: true, .notPlanned, relaunch: .beforeApply)
  }

  func testAFileAddedHereSurvivesARelaunchAfterTheEditBringsTheSnipBack() async throws {
    try await assertFileSurvives(onCreator: true, .notPlanned, relaunch: .afterFetch)
  }

  func testAFileAddedHereSurvivesAfterItsLocalCopyIsGone() async throws {
    try await assertFileSurvives(onCreator: true, .notPlanned, losesLocalCopy: true)
  }

  func testADownloadedFileSurvivesAnEditThatBeatsAnUnplannedDelete() async throws {
    try await assertFileSurvives(onCreator: false, .notPlanned)
  }

  func testADownloadedFileSurvivesAnEditThatBeatsAPlannedDelete() async throws {
    try await assertFileSurvives(onCreator: false, .planned)
  }

  func testADownloadedFileSurvivesAnEditThatArrivesWhileTheDeleteIsSending() async throws {
    try await assertFileSurvives(onCreator: false, .sendFailed)
  }

  func testAFileThatWasNeverDownloadedSurvivesAnEditThatBeatsAnUnplannedDelete() async throws {
    try await assertFileSurvives(onCreator: false, .notPlanned, downloadsFirst: false)
  }

  func testAFileAddedHereSurvivesWhileItsSnipWaitsForItsList() async throws {
    try await assertFileSurvivesWaitingForAList(planned: false)
  }

  func testAFileAddedHereSurvivesAPlannedDeleteWhileItsSnipWaitsForItsList() async throws {
    try await assertFileSurvivesWaitingForAList(planned: true)
  }

  func testAFileAddedHereSurvivesWaitingForAListAfterItsLocalCopyIsGone() async throws {
    try await assertFileSurvivesWaitingForAList(planned: false, losesLocalCopy: true)
  }

  /// The staged upload finishes while the snip waits.
  func testAFileStillUploadingSurvivesWaitingForAListAfterItsLocalCopyIsGone() async throws {
    try await assertFileSurvivesWaitingForAList(planned: false, losesLocalCopy: true, addsFile: true)
  }

  func testReorderedFilesSurviveAnEditThatBeatsAnUnplannedDelete() async throws {
    try await assertReorderedFilesSurvive(planned: false)
  }

  func testReorderedFilesSurviveAnEditThatBeatsAPlannedDelete() async throws {
    try await assertReorderedFilesSurvive(planned: true)
  }

  func testAFileThatHasNotUploadedYetSurvivesAnEditThatBeatsAnUnplannedDelete() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await addUnsentFile(on: creator)
    try await deleteSnip(on: creator)
    try await editElsewhere(on: peer)
    for client in [creator, peer, creator, peer] { try await settleFiles(client) }

    try await assertFiles(["original.txt": "original payload", "new.txt": "new payload"], on: [creator, peer])
  }

  func testAFileTheOtherDeviceRemovedStaysRemovedAfterAnUnplannedDelete() async throws {
    try await assertRemovedElsewhereStaysRemoved(planned: false)
  }

  func testAFileTheOtherDeviceRemovedStaysRemovedAfterAPlannedDelete() async throws {
    try await assertRemovedElsewhereStaysRemoved(planned: true)
  }

  func testAFileTheOtherDeviceRemovedStaysRemovedAfterItsLocalCopyIsGone() async throws {
    try await assertRemovedElsewhereStaysRemoved(planned: false, losesLocalCopy: true)
  }

  /// The edit brings the snip back first, and the removal arrives later.
  func testAFileTheOtherDeviceRemovesLaterGoesAway() async throws {
    try await assertRemovedElsewhereStaysRemoved(planned: false, removalArrivesLater: true)
  }

  func testAFileTheOtherDeviceRemovesLaterGoesAwayAfterItsLocalCopyIsGone() async throws {
    try await assertRemovedElsewhereStaysRemoved(planned: false, losesLocalCopy: true, removalArrivesLater: true)
  }

  func testAKeptFileSurvivesWhenItsSiblingWasRemovedByItsCreatorBeforeAnUnplannedDelete() async throws {
    try await assertKeptSiblingSurvives(onCreator: true, planned: false)
  }

  func testAKeptFileSurvivesWhenItsSiblingWasRemovedByItsCreatorBeforeAPlannedDelete() async throws {
    try await assertKeptSiblingSurvives(onCreator: true, planned: true)
  }

  func testAKeptFileSurvivesWhenItsSiblingWasRemovedElsewhereBeforeAnUnplannedDelete() async throws {
    try await assertKeptSiblingSurvives(onCreator: false, planned: false)
  }

  func testAKeptFileSurvivesWhenItsSiblingWasRemovedElsewhereBeforeAPlannedDelete() async throws {
    try await assertKeptSiblingSurvives(onCreator: false, planned: true)
  }

  /// This device removes one file, then deletes the snip.
  private func assertKeptSiblingSurvives(onCreator: Bool, planned: Bool, line: UInt = #line) async throws {
    let creator = try await makeAttachmentClient(fileNames: ["first", "second"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await settleFiles(creator, line: line)
    let peer = try await makePeer(of: creator)
    let (device, other) = onCreator ? (creator, peer) : (peer, creator)
    let local = try await device.library.checkedSnapshot(sortedBy: .manual)
    let kept = try XCTUnwrap(local.snips.first?.attachments.first { $0.fileName == "second.txt" })
    try await keepAttachments([kept.id], ofSnip: device.snipID, in: device.library)
    if planned { _ = try await device.store.pendingChanges() }
    try await deleteSnip(on: device)
    if planned { _ = try await device.store.pendingChanges() }
    try await editElsewhere(on: other)
    for client in [device, other, device, other] { try await settleFiles(client, line: line) }
    for client in [device, other] {
      let contents = try await fileContents(on: client)
      XCTAssertEqual(contents["second.txt"], "second payload", line: line)
    }
  }

  /// A full fetch leaves a deleted file out instead of reporting it.
  func testAFileTheOtherDeviceRemovedStaysRemovedAfterAFullFetch() async throws {
    try await assertRemovedElsewhereStaysRemovedAfterAFullFetch(keepsAnotherFile: true)
  }

  func testTheOnlyFileTheOtherDeviceRemovedStaysRemovedAfterAFullFetch() async throws {
    try await assertRemovedElsewhereStaysRemovedAfterAFullFetch(keepsAnotherFile: false)
  }

  private func assertRemovedElsewhereStaysRemovedAfterAFullFetch(
    keepsAnotherFile: Bool, line: UInt = #line
  ) async throws {
    let creator = try await makeAttachmentClient(fileNames: keepsAnotherFile ? ["first", "second"] : ["first"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await settleFiles(creator, line: line)
    let peer = try await makePeer(of: creator)
    try await deleteSnip(on: creator)
    let local = try await peer.library.checkedSnapshot(sortedBy: .manual)
    let kept = try XCTUnwrap(local.snips.first).attachments.filter { $0.fileName == "second.txt" }
    try await keepAttachments(kept.map(\.id), ofSnip: peer.snipID, in: peer.library)
    try await editElsewhere(on: peer)
    let relaunched = try await refetchEverything(on: creator)
    let back = try await relaunched.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(back.snips.map(\.content), ["typed elsewhere"], line: line)
    XCTAssertEqual(back.snips.flatMap(\.attachments).map(\.id), kept.map(\.id), line: line)
    for client in [relaunched, peer, relaunched, peer] { try await settleFiles(client, line: line) }

    try await assertFiles(
      keepsAnotherFile ? ["second.txt": "second payload"] : [:], on: [relaunched, peer], line: line)
  }

  func testAFileAddedHereSurvivesWhenItsSnipRecordCannotBeRead() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await damageAcceptedSnip(of: creator)
    try await deleteSnip(on: creator)
    try await editElsewhere(on: peer)
    try await creator.sync.prepareManualRetry()
    for client in [creator, peer, creator, peer] { try await settleFiles(client) }

    try await assertFiles(["original.txt": "original payload"], on: [creator, peer])
  }

  /// A full fetch shows that the snip's list never reached iCloud, so the snip goes to Inbox at once.
  func testAFileSurvivesAPlannedDeleteWhenItsSnipGoesToInbox() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await deleteSnip(on: creator)
    _ = try await creator.store.pendingChanges()
    let created = try await peer.library.perform(
      .createList(name: "Later", systemImage: "folder"), sortedBy: .manual)
    guard case .listCreated(let list) = created.outcome else { return XCTFail("Expected a list") }
    _ = try await peer.library.perform(
      .place(ids: [peer.snipID], in: list.id, before: nil, basedOn: .manual), sortedBy: .manual)
    try await editText(ofSnip: peer.snipID, to: "typed elsewhere", in: peer.library)
    let plan = try await peer.store.pendingChanges()
    let snipRecordID = CloudRecordID.snip(peer.snipID, in: Self.dataZone)
    let snipOnly = try await peer.transport.send(CloudOutboundBatch(
      operations: plan.operations.filter { $0.id == snipRecordID }))
    try await peer.transport.confirmApplied(snipOnly.id)
    let relaunched = try await refetchEverything(on: creator)
    let back = try await relaunched.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(back.snips.map(\.listID), [SnipList.inbox.id])
    XCTAssertEqual(back.snips.flatMap(\.attachments).map(\.fileName), ["original.txt"])
    for client in [relaunched, peer, relaunched, peer] { try await settleFiles(client) }

    try await assertFiles(["original.txt": "original payload"], on: [relaunched, peer])
  }

  // MARK: iCloud's web service refuses outdated deletes. CKSyncEngine's deletes always go through.

  /// iCloud refuses the snip's delete, but deletes its file.
  func testSyncSettlesWhenICloudDeletesTheFileButKeepsItsSnip() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    await creator.server.refuseOutdatedDeletes()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await deleteSnip(on: creator)
    let deletion = try await creator.store.pendingChanges()
    try await editElsewhere(on: peer)
    try await sendDeletion(deletion, from: creator)
    let staged = try await creator.store.stagedBatches()
    XCTAssertEqual(staged, [])
    for client in [creator, peer, creator, peer] { try await settleFiles(client) }

    for client in [creator, peer] {
      let kept = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(kept.snips.map(\.content), ["typed elsewhere"])
      XCTAssertEqual(kept.snips.flatMap(\.attachments), [])
    }
  }

  func testFilesSurviveWhenICloudRefusesEveryDelete() async throws {
    let (creator, peer) = try await makePairWithTwoFiles()
    await creator.server.refuseOutdatedDeletes()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await deleteSnip(on: creator)
    let deletion = try await creator.store.pendingChanges()
    let local = try await peer.library.checkedSnapshot(sortedBy: .manual)
    let order = try XCTUnwrap(local.snips.first).attachments.map(\.id)
    try await keepAttachments(order.reversed(), ofSnip: peer.snipID, in: peer.library)
    try await editElsewhere(on: peer)
    try await sendDeletion(deletion, from: creator)
    let staged = try await creator.store.stagedBatches()
    XCTAssertEqual(staged, [])
    for client in [creator, peer, creator, peer] { try await settleFiles(client) }

    try await assertFiles(
      ["first.txt": "first payload", "second.txt": "second payload"], on: [creator, peer])
  }

  /// The refused deletes return the snip and a new version of its file.
  func testANewVersionOfAFileOpensWhenICloudRefusesEveryDelete() async throws {
    try await assertNewVersionOpensAfterRefusedDeletes(plannedByAnOlderBuild: false)
  }

  func testANewVersionOfAFileOpensWhenAnOlderBuildPlannedTheRefusedDeletes() async throws {
    try await assertNewVersionOpensAfterRefusedDeletes(plannedByAnOlderBuild: true)
  }

  private func assertNewVersionOpensAfterRefusedDeletes(
    plannedByAnOlderBuild: Bool, line: UInt = #line
  ) async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    await creator.server.refuseOutdatedDeletes()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await deleteSnip(on: peer)
    let deletion = try await peer.store.pendingChanges()
    let published = try await snapshot(creator.library, creator.namespace)
    let source = try XCTUnwrap(published.publications.first?.localSourceURL)
    try Data("a longer changed payload".utf8).write(to: source)
    try await editElsewhere(on: creator)
    let sent = try await peer.transport.send(deletion)
    try await peer.store.stage(.sent(sent), outbound: deletion)
    if plannedByAnOlderBuild { try await storeOlderRefusedDelete(on: peer) }
    let relaunched = try reopened(peer)
    try await relaunched.store.applyStaged(sent.id)
    let staged = try await relaunched.store.stagedBatches()
    XCTAssertEqual(staged, [], line: line)
    let opened = try await fileContents(on: relaunched)
    XCTAssertEqual(opened, ["original.txt": "a longer changed payload"], "before another fetch", line: line)
    for client in [relaunched, creator, relaunched, creator] { try await settleFiles(client, line: line) }

    try await assertFiles(
      ["original.txt": "a longer changed payload"], on: [relaunched, creator], line: line)
  }

  /// Earlier versions kept only the server's record and payload name from a refused file delete.
  private func storeOlderRefusedDelete(on client: AttachmentClient) async throws {
    let staged = try await client.store.stagedBatches()
    let batch = try XCTUnwrap(staged.first)
    let stored = try await snapshot(client.library, client.namespace)
    let file = try XCTUnwrap(stored.publications.first)
    guard case .remoteMetadataAccepted(let metadata, _, let shadow, let systemFields)?
      = batch.attachmentTransitions.first, batch.attachmentTransitions.count == 1
    else { return XCTFail("Expected one refused file delete") }
    XCTAssertNotEqual(metadata.payloadIdentity, file.metadata.payloadIdentity)
    try await client.library.replaceStagedCloudFullBatch(stagedByAnOlderBuild(
      batch,
      attachmentTransitions: [.metadataDeleteConflict(
        attachmentID: metadata.attachmentID, expectedRevision: file.revision,
        shadowData: shadow, systemFields: systemFields, payloadIdentity: metadata.payloadIdentity)]))
  }

  /// A merge here moved the file before the other device removed it, and a full fetch omits it.
  func testAFileRemovedElsewhereLeavesASnipMergedHereAfterAFullFetch() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let added = try await peer.library.perform(
      .add(content: "other", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
        attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
    guard case .add(.added(let otherID)) = added.outcome else { return XCTFail("Expected a snip") }
    for client in [peer, creator] { try await settleFiles(client) }
    _ = try await peer.library.perform(.merge(ids: [peer.snipID, otherID], now: Date()), sortedBy: .manual)
    try await keepAttachments([], ofSnip: creator.snipID, in: creator.library)
    try await editElsewhere(on: creator)
    let relaunched = try await refetchEverything(on: peer)
    for client in [relaunched, creator, relaunched, creator] { try await settleFiles(client) }

    for client in [relaunched, creator] {
      let current = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(current.snips.count, 2)
      XCTAssertEqual(current.snips.flatMap(\.attachments), [])
    }
  }

  /// This device merged the snip after an unsent new file order. The merged snip keeps the files.
  func testAReturningSnipLeavesItsFilesInTheSnipMergedHere() async throws {
    for plansReorder in [false, true] {
      let label = "plansReorder=\(plansReorder)"
      let (creator, peer) = try await makePairWithTwoFiles()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      let added = try await peer.library.perform(
        .add(content: "other", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
          attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
      guard case .add(.added(let otherID)) = added.outcome else { return XCTFail("Expected a snip") }
      for client in [peer, creator] { try await settleFiles(client, label) }
      let local = try await peer.library.checkedSnapshot(sortedBy: .manual)
      let snip = try XCTUnwrap(local.snips.first { $0.id == peer.snipID })
      try await keepAttachments(snip.attachments.map(\.id).reversed(), ofSnip: snip.id, in: peer.library)
      if plansReorder { _ = try await peer.store.pendingChanges() }
      _ = try await peer.library.perform(.merge(ids: [snip.id, otherID], now: Date()), sortedBy: .manual)
      try await editElsewhere(on: creator, label)
      try await peer.sync.fetchRemote()
      for step in ["fetched", "settled"] {
        let current = try await peer.library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(current.snips.count, 2, "\(label) \(step)")
        XCTAssertEqual(
          current.snips.filter { !$0.attachments.isEmpty }.map(\.attachments.count), [2], "\(label) \(step)")
        XCTAssertEqual(
          current.snips.first { $0.id == snip.id }?.attachments, [], "\(label) \(step)")
        if step == "fetched" {
          for client in [peer, creator, peer, creator] { try await settleFiles(client, label) }
        }
      }
      let contents = try await fileContents(on: creator)
      XCTAssertEqual(contents, ["first.txt": "first payload", "second.txt": "second payload"], label)
    }
  }

  private func makePairWithTwoFiles() async throws -> (AttachmentClient, AttachmentClient) {
    let creator = try await makeAttachmentClient(fileNames: ["first", "second"])
    try await settleFiles(creator)
    return (creator, try await makePeer(of: creator))
  }

  private func sendDeletion(_ deletion: CloudOutboundBatch, from client: AttachmentClient) async throws {
    let sent = try await client.transport.send(deletion)
    try await client.store.stage(.sent(sent), outbound: deletion)
    try await client.store.applyStaged(sent.id)
    try await client.transport.confirmApplied(sent.id)
  }

  private func assertRemovedElsewhereStaysRemoved(
    planned: Bool, losesLocalCopy: Bool = false, removalArrivesLater: Bool = false, line: UInt = #line
  ) async throws {
    let creator = try await makeAttachmentClient(fileNames: ["first", "second"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await settleFiles(creator, line: line)
    let peer = try await makePeer(of: creator)
    try await deleteSnip(on: creator)
    if losesLocalCopy { try await endUndo(on: creator) }
    if planned { _ = try await creator.store.pendingChanges() }
    let removeFirst = {
      let local = try await peer.library.checkedSnapshot(sortedBy: .manual)
      let kept = try XCTUnwrap(local.snips.first?.attachments.first { $0.fileName == "second.txt" })
      try await self.keepAttachments([kept.id], ofSnip: peer.snipID, in: peer.library)
    }
    if !removalArrivesLater { try await removeFirst() }
    try await editElsewhere(on: peer)
    if removalArrivesLater {
      try await settleFiles(creator, line: line)
      try await removeFirst()
      try await settleFiles(peer, line: line)
    }
    for client in [creator, peer, creator, peer] { try await settleFiles(client, line: line) }

    try await assertFiles(["second.txt": "second payload"], on: [creator, peer], line: line)
  }

  private func assertFileSurvives(
    onCreator: Bool, _ progress: DeleteProgress, downloadsFirst: Bool = true,
    relaunch: Relaunch? = nil, losesLocalCopy: Bool = false, line: UInt = #line
  ) async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    var device = onCreator ? creator : peer
    let other = onCreator ? peer : creator
    if !onCreator, downloadsFirst { _ = try await fileContents(on: device) }
    let published = try await snapshot(other.library, other.namespace)
    let before = try XCTUnwrap(published.publications.first).metadata

    try await deleteSnip(on: device)
    if losesLocalCopy { try await endUndo(on: device) }
    try await editElsewhere(on: other)
    switch progress {
    case .notPlanned:
      break
    case .planned:
      _ = try await device.store.pendingChanges()
    case .sendFailed:
      let deletion = try await device.store.pendingChanges()
      XCTAssertFalse(deletion.operations.isEmpty, line: line)
      let sent = try await device.server.send(
        deletion,
        failures: Dictionary(uniqueKeysWithValues: deletion.operations.map { ($0.id, .networkUnavailable) }))
      try await device.store.stage(.sent(sent), outbound: deletion)
      try await device.store.applyStaged(sent.id)
    }
    switch relaunch {
    case .beforeFetch:
      device = try reopened(device)
      try await device.sync.fetchRemote()
    case .beforeApply:
      let fetched = try await device.transport.fetch(scope: .zones([Self.dataZone]))
      try await device.store.stage(.fetched(fetched))
      device = try reopened(device)
    case .afterFetch:
      try await device.sync.fetchRemote()
      device = try reopened(device)
    case nil:
      try await device.sync.fetchRemote()
    }
    for client in [device, other, device, other] {
      // A failed send stays reported until the next one, and here nothing is left to send.
      try await settleFiles(client, expectsSettled: progress != .sendFailed || client.storeURL == other.storeURL, line: line)
    }

    try await assertFiles(["original.txt": "original payload"], on: [device, other], line: line)
    let after = try await snapshot(other.library, other.namespace)
    XCTAssertEqual(after.publications.map(\.metadata), [before], "Nothing uploads again.", line: line)
  }

  private func assertFileSurvivesWaitingForAList(
    planned: Bool, losesLocalCopy: Bool = false, addsFile: Bool = false, line: UInt = #line
  ) async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    if addsFile { try await addUnsentFile(on: creator) }
    try await deleteSnip(on: creator)
    if losesLocalCopy { try await endUndo(on: creator) }
    if planned { _ = try await creator.store.pendingChanges() }
    let created = try await peer.library.perform(
      .createList(name: "Later", systemImage: "folder"), sortedBy: .manual)
    guard case .listCreated(let list) = created.outcome else { return XCTFail("Expected a list") }
    _ = try await peer.library.perform(
      .place(ids: [peer.snipID], in: list.id, before: nil, basedOn: .manual), sortedBy: .manual)
    try await editText(ofSnip: peer.snipID, to: "typed elsewhere", in: peer.library)
    // The snip reaches iCloud before its new list does.
    let plan = try await peer.store.pendingChanges()
    let snipRecordID = CloudRecordID.snip(peer.snipID, in: Self.dataZone)
    let snipOnly = try await peer.transport.send(CloudOutboundBatch(
      operations: plan.operations.filter { $0.id == snipRecordID }))
    try await peer.transport.confirmApplied(snipOnly.id)
    try await creator.sync.fetchRemote()
    let waiting = try await creator.library.cloudFullStorageSnapshot(namespaceKey: creator.namespace.namespaceKey)
    XCTAssertTrue(waiting.deferredEntities.contains { $0.reference.domainID == creator.snipID }, line: line)
    let whileWaiting = try await creator.sync.sendPendingUntilSettled()
    XCTAssertNil(whileWaiting.issue, line: line)
    // Any change on this device cleans up unused files while the snip waits.
    try await endUndo(on: creator)
    let relaunched = try reopened(creator)
    let rest = try await peer.transport.send(CloudOutboundBatch(
      operations: plan.operations.filter { $0.id != snipRecordID }, zonesToSave: plan.zonesToSave))
    try await peer.transport.confirmApplied(rest.id)
    for client in [relaunched, peer, relaunched, peer] { try await settleFiles(client, line: line) }

    try await assertFiles(
      ["original.txt": "original payload"].merging(addsFile ? ["new.txt": "new payload"] : [:]) { first, _ in first },
      on: [relaunched, peer], line: line)
  }

  /// The new order hasn't reached iCloud when the snip is deleted.
  private func assertReorderedFilesSurvive(planned: Bool, line: UInt = #line) async throws {
    let creator = try await makeAttachmentClient(fileNames: ["first", "second"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await settleFiles(creator, line: line)
    let peer = try await makePeer(of: creator)
    let local = try await creator.library.checkedSnapshot(sortedBy: .manual)
    let order = try XCTUnwrap(local.snips.first).attachments.map(\.id)
    try await keepAttachments(order.reversed(), ofSnip: creator.snipID, in: creator.library)
    _ = try await creator.store.pendingChanges()
    let unsent = try await snapshot(creator.library, creator.namespace)
    XCTAssertEqual(unsent.publications.map(\.metadataAccepted), [false, false], line: line)
    try await deleteSnip(on: creator)
    if planned { _ = try await creator.store.pendingChanges() }
    try await editElsewhere(on: peer)
    for client in [creator, peer, creator, peer] { try await settleFiles(client, line: line) }

    try await assertFiles(
      ["first.txt": "first payload", "second.txt": "second payload"], on: [creator, peer], line: line)
    // The snip comes back as iCloud's version, so the unsent order goes with the delete.
    let here = try await creator.library.checkedSnapshot(sortedBy: .manual)
    let there = try await peer.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(
      here.snips.flatMap(\.attachments).map(\.id), there.snips.flatMap(\.attachments).map(\.id), line: line)
  }

  /// Sync has staged the file's upload but hasn't sent it.
  private func addUnsentFile(on client: AttachmentClient) async throws {
    let source = client.root.appendingPathComponent("new.txt")
    try Data("new payload".utf8).write(to: source)
    let local = try await client.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first)
    _ = try await client.library.perform(.editAttachments(
      snipID: snip.id, content: snip.content,
      edits: snip.attachments.map { .existing(attachmentID: $0.id) } + [.added(sourceURL: source)],
      expectedUpdatedAt: nil, now: Date()
    ), sortedBy: .manual)
    _ = try await client.store.pendingChanges()
  }

  private func makePeer(of client: AttachmentClient) async throws -> AttachmentClient {
    let peer = try attachmentClient(
      root: client.root, storeURL: client.root.appendingPathComponent("peer/store"),
      cacheRoot: client.root.appendingPathComponent("peer-cache"),
      namespace: client.namespace, server: client.server, snipID: client.snipID
    )
    try await peer.sync.fetchRemote()
    return peer
  }

  private func deleteSnip(on client: AttachmentClient) async throws {
    _ = try await client.library.perform(.delete(ids: [client.snipID]), sortedBy: .manual)
  }

  /// Ending Undo removes the files that no snip uses.
  private func endUndo(on client: AttachmentClient) async throws {
    _ = try await client.library.perform(.pruneAttachments(retaining: []), sortedBy: .manual)
  }

  private func editElsewhere(on client: AttachmentClient, _ label: String = "") async throws {
    try await editText(ofSnip: client.snipID, to: "typed elsewhere", in: client.library)
    try await settleFiles(client, label)
  }

  private func settleFiles(
    _ client: AttachmentClient, _ label: String = "", expectsSettled: Bool = true, line: UInt = #line
  ) async throws {
    try await client.sync.fetchRemote()
    let outcome = try await client.sync.sendPendingUntilSettled()
    XCTAssertNil(outcome.issue, label, line: line)
    if expectsSettled { XCTAssertTrue(outcome.settled, label, line: line) }
  }

  /// Opens every file, downloading it if needed.
  private func fileContents(on client: AttachmentClient) async throws -> [String: String] {
    let current = try await client.library.checkedSnapshot(sortedBy: .manual)
    let downloads = CloudAttachmentTransferCoordinator(
      library: client.library, namespace: client.namespace, payloadZone: Self.payloadZone,
      transport: client.transport, maximumCacheBytes: 1_024
    )
    var contents: [String: String] = [:]
    for file in current.snips.flatMap(\.attachments) {
      let opened = try await downloads.prepare(attachmentID: file.id, for: .open)
      contents[file.fileName] = String(decoding: try Data(contentsOf: opened), as: UTF8.self)
    }
    return contents
  }

  /// Both devices show the edit with these files, and iCloud holds each of them once.
  private func assertFiles(
    _ expected: [String: String], on clients: [AttachmentClient], _ label: String = "", line: UInt = #line
  ) async throws {
    for (index, client) in clients.enumerated() {
      let name = "\(label) \(index == 0 ? "this device" : "other device")"
      let relaunched = try reopened(client)
      let kept = try await relaunched.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(kept.snips.map(\.content), ["typed elsewhere"], name, line: line)
      XCTAssertEqual(kept.snips.flatMap(\.attachments).count, expected.count, name, line: line)
      let contents = try await fileContents(on: relaunched)
      XCTAssertEqual(contents, expected, name, line: line)
      let plan = try await relaunched.store.pendingChanges()
      XCTAssertEqual(plan.operations.map(\.id), [], "\(name): nothing left to send", line: line)
    }
    for (zone, type) in [
      (Self.dataZone, CloudAttachmentRecordCodec.metadataRecordType),
      (Self.payloadZone, CloudAttachmentRecordCodec.payloadRecordType),
    ] {
      let types = await clients[0].server.storedRecordTypes(in: zone)
      XCTAssertEqual(types.filter { $0 == type }.count, expected.count, "\(label) \(type)", line: line)
    }
  }
}
