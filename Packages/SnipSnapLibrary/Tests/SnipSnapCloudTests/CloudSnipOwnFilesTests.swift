import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

/// A file's iCloud record names one snip. Each snip that Keep Both leaves has its own record, and a
/// merged snip takes the records of the files it gets.
extension CloudAttachmentTransferTests {
  // MARK: Keep Both

  func testKeepBothOnTheDeviceThatAddedTheFileKeepsItOnBothSnips() async throws {
    try await assertKeepBothKeepsTheFile(onCreator: true)
  }

  func testKeepBothOnTheOtherDeviceKeepsTheFileOnBothSnips() async throws {
    try await assertKeepBothKeepsTheFile(onCreator: false)
  }

  func testADownloadedFileOpensOfflineOnBothSnipsAfterKeepBothHere() async throws {
    let (_, device) = try await makeKeptBoth(onCreator: false, downloadsFirst: true, syncs: false)
    defer { try? FileManager.default.removeItem(at: device.root) }
    let here = try await device.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(here.attachmentURLs.count, 2, "Both files are here before either one opens.")
    let files = try await openOffline(on: device)
    XCTAssertEqual(files, Self.bothKept)
  }

  func testADownloadedFileOpensOfflineOnBothSnipsAfterKeepBothElsewhere() async throws {
    let (_, other) = try await makeKeptBoth(onCreator: true, downloadsFirst: true)
    defer { try? FileManager.default.removeItem(at: other.root) }
    let files = try await openOffline(on: other)
    XCTAssertEqual(files, Self.bothKept)
  }

  func testAFileAddedHereOpensOfflineOnBothSnipsAfterKeepBothElsewhere() async throws {
    let (creator, _) = try await makeKeptBoth(onCreator: false)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let files = try await openOffline(on: creator)
    XCTAssertEqual(files, Self.bothKept)
  }

  func testDeletingOneKeptSnipOnTheDeviceThatAddedTheFileLeavesTheOthersFile() async throws {
    try await assertDeletingOneLeavesTheOther(keptOnCreator: true, deletesOnCreator: true)
  }

  func testDeletingOneKeptSnipOnTheOtherDeviceLeavesTheOthersFile() async throws {
    try await assertDeletingOneLeavesTheOther(keptOnCreator: true, deletesOnCreator: false)
  }

  func testDeletingOneKeptSnipWhereTheChoiceWasMadeLeavesTheOthersFile() async throws {
    try await assertDeletingOneLeavesTheOther(keptOnCreator: false, deletesOnCreator: false)
  }

  /// The other device erases the upload before it hears of the second snip.
  func testKeepBothKeepsTheFileWhenAnotherDeviceErasedItFirst() async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: true, syncs: false)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    _ = try await peer.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await syncAll([peer])
    try await syncAll([creator, peer, creator, peer])
    for client in [creator, peer] {
      let files = try await openFiles(on: client)
      XCTAssertEqual(files["typed here"], ["original payload"], client.storeURL.path)
    }
  }

  /// As above, but the second snip was already in iCloud and the other device hadn't fetched it.
  /// One fetch then reports the first file's delete and the second file, in the order of their IDs.
  func testKeepBothOnTheDeviceThatAddedTheFileKeepsItWhenItHearsTheDeleteFirst() async throws {
    try await assertKeptWhenErasedWithoutFetching(onCreator: true, deleteSortsFirst: true)
  }

  func testKeepBothOnTheDeviceThatAddedTheFileKeepsItWhenItHearsTheDeleteLast() async throws {
    try await assertKeptWhenErasedWithoutFetching(onCreator: true, deleteSortsFirst: false)
  }

  func testKeepBothOnADeviceThatDownloadedTheFileKeepsItWhenItHearsTheDeleteFirst() async throws {
    try await assertKeptWhenErasedWithoutFetching(onCreator: false, deleteSortsFirst: true)
  }

  func testKeepBothOnADeviceThatDownloadedTheFileKeepsItWhenItHearsTheDeleteLast() async throws {
    try await assertKeptWhenErasedWithoutFetching(onCreator: false, deleteSortsFirst: false)
  }

  func testOneDeleteUploadsTheFileOnceMoreOnTheDeviceThatAddedIt() async throws {
    try await assertOneDeleteUploadsOnceMore(onCreator: true)
  }

  func testOneDeleteUploadsTheFileOnceMoreOnADeviceThatDownloadedIt() async throws {
    try await assertOneDeleteUploadsOnceMore(onCreator: false)
  }

  func testAnUploadThatFailsAfterKeepBothDoesNotHoldUpOtherSnips() async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: true)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    _ = try await peer.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await syncAll([peer])
    try await creator.sync.fetchRemote()
    _ = try await addTextSnip(to: creator, content: "other")
    let plan = try await creator.store.pendingChanges()
    let upload = try XCTUnwrap(plan.operations.map(\.id).first { $0.zone == Self.payloadZone })
    await creator.transport.failNextSentItem(upload, failure: .networkUnavailable)
    _ = try await creator.sync.sendPendingUntilSettled()
    try await peer.sync.fetchRemote()
    let arrived = try await peer.library.checkedSnapshot(sortedBy: .manual).snips.map(\.content)
    XCTAssertEqual(Set(arrived), ["typed here", "other"])

    try await syncAll([creator, peer, creator, peer])
    let files = try await openFiles(on: peer)
    XCTAssertEqual(files, ["typed here": ["original payload"], "other": []])
  }

  /// The other device deletes the second snip after the new upload arrives, but before its record does.
  func testAKeptSnipStaysDeletedWhenItIsDeletedHalfwayThroughTheNewUpload() async throws {
    let (creator, peer) = try await makeHalfUploaded()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await deleteEverything(on: peer)
    try await syncAll([peer])
    _ = try await creator.sync.sendPendingUntilSettled()
    try await syncAll([creator, peer, creator, peer])
    try await assertNothingComesBack(on: [creator, peer])
  }

  /// The other device merges the second snip at the same moment.
  func testAMergeHalfwayThroughTheNewUploadKeepsTheFileAndLeavesNoUploadBehind() async throws {
    let (creator, peer) = try await makeHalfUploaded()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let other = try await addTextSnip(to: peer, content: "other")
    let kept = try await onlySnip(withFilesOn: peer)
    try await merge([kept, other], on: peer)
    try await syncAll([peer, creator, peer, creator])
    for client in [creator, peer] {
      let files = try await openFiles(on: client)
      XCTAssertEqual(Array(files.values), [["original payload"]], client.storeURL.path)
    }
    await assertPayloads(1, on: creator)
    try await deleteEverything(on: peer)
    try await syncAll([peer, creator, peer, creator])
    try await assertNothingComesBack(on: [creator, peer])
  }

  /// The merged snip fails to arrive in the fetch that says its file moved there.
  func testAFileWhoseMergedSnipHasNotArrivedIsNotDeleted() async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: true)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let other = try await addTextSnip(to: peer, content: "other")
    let current = try await peer.library.checkedSnapshot(sortedBy: .manual).snips
    let kept = try XCTUnwrap(current.first { $0.content == "typed here" }).id
    _ = try await peer.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await merge([kept, other], on: peer)
    let merged = try await onlySnip(withFilesOn: peer)
    try await syncAll([peer])
    await creator.transport.failNextFetchedItem(.snip(merged, in: Self.dataZone), failure: .networkUnavailable)
    _ = try await creator.sync.fetchRemote()
    let missing = try await creator.library.checkedSnapshot(sortedBy: .manual).snips.map(\.id)
    XCTAssertFalse(missing.contains(merged))
    let plan = try await creator.store.pendingChanges()
    XCTAssertEqual(plan.operations.filter { if case .delete(let id, _) = $0 { id.zone == Self.dataZone } else { false } }
      .map(\.id), [], "Nothing deletes the file from the snip that hasn't arrived.")
    try await syncAll([creator, peer, creator, peer])
    for client in [creator, peer] {
      let files = try await openFiles(on: client)
      XCTAssertEqual(Array(files.values), [["original payload"]], client.storeURL.path)
    }
  }

  /// The fetch that reports the delete can miss iCloud's copy of the second file, which still names
  /// the erased upload when it arrives later.
  func testAKeptFileUploadsAgainWhenItsOldRecordArrivesLater() async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: true, syncs: false)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    _ = try await creator.sync.sendPendingUntilSettled()
    _ = try await peer.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    _ = try await peer.sync.sendPendingUntilSettled()
    await assertPayloads(0, on: creator)
    let rows = try await snapshot(creator.library, creator.namespace).publications
    let second = try XCTUnwrap(rows.first { $0.metadata.snipID != creator.snipID })
    await creator.transport.failNextFetchedItem(
      CloudAttachmentRecordCodec.recordID(second.metadataIdentity), failure: .networkUnavailable)
    _ = try await creator.sync.fetchRemote()
    try await syncAll([creator, peer, creator, peer])
    for client in [creator, peer] {
      let files = try await openFiles(on: client)
      XCTAssertEqual(files["typed here"], ["original payload"], client.storeURL.path)
    }
    await assertPayloads(1, on: creator)
  }

  /// An edit gives the first snip's file a new upload, but the second snip still uses the old one.
  func testAKeptFileSurvivesWhenTheOtherSnipsFileWasEditedAndThenDeleted() async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: true, syncs: false)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    _ = try await creator.sync.sendPendingUntilSettled()
    let rows = try await snapshot(creator.library, creator.namespace).publications
    let first = try XCTUnwrap(rows.first { $0.metadata.snipID == creator.snipID }?.localSourceURL)
    try Data("a longer changed payload".utf8).write(to: first)
    _ = try await creator.store.pendingChanges()
    _ = try await peer.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    _ = try await peer.sync.sendPendingUntilSettled()
    try await syncAll([creator, peer, creator, peer])
    for client in [creator, peer] {
      let files = try await openFiles(on: client)
      XCTAssertEqual(files["typed here"], ["original payload"], client.storeURL.path)
    }
  }

  func testKeepBothChangesNothingWhenTheFileCannotBeCopied() async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: true, keeps: false)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let scope = SnipRecoveryScope(rawValue: creator.namespace.namespaceKey.rawValue)
    let before = try await creator.library.checkedSnapshot(sortedBy: .manual).snips
    let reviews = try await creator.library.recoverySnapshot(in: scope).pendingSnips
    let review = try XCTUnwrap(reviews.first)
    try await withoutRoomForFiles(on: creator) {
      do {
        _ = try await creator.library.resolveRecovery(review.id, in: scope, choice: .keepBoth)
        XCTFail("The choice can't be saved without the second file.")
      } catch {}
    }
    let after = try await creator.library.checkedSnapshot(sortedBy: .manual).snips
    XCTAssertEqual(after, before)
    _ = try await creator.library.resolveRecovery(review.id, in: scope, choice: .keepBoth)
    try await syncAll([creator, peer, creator, peer])
    for client in [creator, peer] {
      let files = try await openFiles(on: client)
      XCTAssertEqual(files, Self.bothKept, client.storeURL.path)
    }
  }

  /// The file changed while the choice was open, and the new version hasn't uploaded.
  func testKeepBothCopiesAVersionThatHasNotUploadedYet() async throws {
    try await assertKeepBothCopiesNewVersion(planned: true)
  }

  func testKeepBothCopiesAVersionThatSyncHasNotSeenYet() async throws {
    try await assertKeepBothCopiesNewVersion(planned: false)
  }

  private func assertKeepBothCopiesNewVersion(planned: Bool) async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: true, keeps: false)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let stored = try await snapshot(creator.library, creator.namespace)
    let source = try XCTUnwrap(stored.publications.first?.localSourceURL)
    try Data("a longer changed payload".utf8).write(to: source)
    if planned { _ = try await creator.store.pendingChanges() }
    let scope = SnipRecoveryScope(rawValue: creator.namespace.namespaceKey.rawValue)
    let reviews = try await creator.library.recoverySnapshot(in: scope).pendingSnips
    _ = try await creator.library.resolveRecovery(XCTUnwrap(reviews.first).id, in: scope, choice: .keepBoth)
    let here = try await creator.library.checkedSnapshot(sortedBy: .manual).snips
    let second = try XCTUnwrap(here.first { $0.id != creator.snipID }?.attachments.first)
    XCTAssertEqual(second.byteCount, 24, "The second file has the size of the version it copied.")
    try await syncAll([creator, peer, creator, peer])
    for client in [creator, peer] {
      let files = try await openFiles(on: client)
      XCTAssertEqual(
        files, Self.bothKept.mapValues { _ in ["a longer changed payload"] }, client.storeURL.path)
    }
  }

  // MARK: Merge

  /// The deleting device sends before it fetches, so iCloud refuses its delete.
  func testAMergedSnipKeepsItsFileWhenTheDeleteIsSentBeforeTheMergeIsFetched() async throws {
    for deletesOnCreator in [true, false] {
      let (creator, peer) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      let (deleting, merging) = deletesOnCreator ? (creator, peer) : (peer, creator)
      let other = try await addTextSnip(to: merging, content: "other")
      try await syncAll([merging, deleting])
      _ = try await deleting.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
      try await merge([creator.snipID, other], on: merging)
      try await syncAll([merging])
      _ = try await deleting.sync.sendPendingUntilSettled()
      try await syncAll([deleting, merging, deleting, merging])
      for client in [creator, peer] {
        let files = try await openFiles(on: client)
        XCTAssertEqual(Array(files.values), [["original payload"]], client.storeURL.path)
      }
      await assertPayloads(1, on: creator)
    }
  }

  /// One fetch reports that the file is gone, and a later one that its snip is.
  func testAMergedSnipKeepsItsFileWhenTheOriginalsDeleteArrivesLater() async throws {
    for deletesOnCreator in [true, false] {
      let (creator, peer) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      _ = try await openFiles(on: peer)
      let (deleting, merging) = deletesOnCreator ? (creator, peer) : (peer, creator)
      let other = try await addTextSnip(to: merging, content: "other")
      try await syncAll([merging, deleting])
      _ = try await deleting.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
      try await syncAll([deleting])
      try await merge([creator.snipID, other], on: merging)
      await merging.transport.failNextFetchedItem(
        .snip(creator.snipID, in: Self.dataZone), failure: .networkUnavailable)
      _ = try await merging.sync.fetchRemote()
      try await syncAll([merging, deleting, merging, deleting])
      for client in [creator, peer] {
        let files = try await openFiles(on: client)
        XCTAssertEqual(Array(files.values), [["original payload"]], client.storeURL.path)
      }
    }
  }

  func testAMergedDownloadIsNotLostWhenItCannotBeCopied() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    _ = try await openFiles(on: peer)
    let other = try await addTextSnip(to: peer, content: "other")
    try await syncAll([peer, creator])
    _ = try await creator.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await syncAll([creator])
    try await merge([creator.snipID, other], on: peer)
    try await withoutRoomForFiles(on: peer) { _ = try? await peer.sync.fetchRemote() }
    try await syncAll([peer, creator, peer, creator])
    for client in [creator, peer] {
      let files = try await openFiles(on: reopened(client))
      XCTAssertEqual(Array(files.values), [["original payload"]], client.storeURL.path)
    }
  }

  /// The download is here, but this device can't read it now, as when it's locked.
  func testAMergedDownloadIsNotLostWhenItCannotBeRead() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    _ = try await openFiles(on: peer)
    let other = try await addTextSnip(to: peer, content: "other")
    try await syncAll([peer, creator])
    _ = try await creator.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await syncAll([creator])
    try await merge([creator.snipID, other], on: peer)
    let stored = try await snapshot(peer.library, peer.namespace)
    let download = try XCTUnwrap(stored.cacheEntries.first).fileURL
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: download.path)
    _ = try? await peer.sync.fetchRemote()
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: download.path)
    try await syncAll([peer, creator, peer, creator])
    for client in [creator, peer] {
      let files = try await openFiles(on: reopened(client))
      XCTAssertEqual(Array(files.values), [["original payload"]], client.storeURL.path)
    }
  }

  /// The device that merges also has the new version, and sync has already planned its upload.
  func testAMergeKeepsItsOwnVersionThatHasNotUploadedYet() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let other = try await addTextSnip(to: creator, content: "other")
    try await syncAll([creator, peer])
    try await merge([creator.snipID, other], on: creator)
    let stored = try await snapshot(creator.library, creator.namespace)
    let source = try XCTUnwrap(stored.publications.first?.localSourceURL)
    try Data("a longer changed payload".utf8).write(to: source)
    _ = try await creator.store.pendingChanges()
    _ = try await peer.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await syncAll([peer, creator, peer, creator])
    for client in [creator, peer] {
      let files = try await openFiles(on: client)
      XCTAssertEqual(Array(files.values), [["a longer changed payload"]], client.storeURL.path)
    }
    await assertPayloads(1, on: creator)
  }

  func testAMergedSnipKeepsItsFileWhenItsCreatorDeletesTheOriginal() async throws {
    try await assertMergeKeepsTheFile(deletesOnCreator: true, .unplanned)
  }

  func testAMergedSnipKeepsItsFileWhenItsCreatorPlannedToDeleteTheOriginal() async throws {
    try await assertMergeKeepsTheFile(deletesOnCreator: true, .planned)
  }

  func testAMergedSnipKeepsItsFileWhenTheOtherDeviceDeletesTheOriginal() async throws {
    try await assertMergeKeepsTheFile(deletesOnCreator: false, .unplanned)
  }

  func testAMergedSnipKeepsItsFileWhenTheOtherDevicePlannedToDeleteTheOriginal() async throws {
    try await assertMergeKeepsTheFile(deletesOnCreator: false, .planned)
  }

  func testAMergeOnTheDeviceThatDownloadedTheFileKeepsItAfterICloudDeletedTheOriginal() async throws {
    try await assertMergeKeepsTheFile(deletesOnCreator: true, .sent, downloadsFirst: true)
  }

  func testAMergeOnTheDeviceWithTheFileKeepsItAfterICloudDeletedTheOriginal() async throws {
    try await assertMergeKeepsTheFile(deletesOnCreator: false, .sent)
  }

  /// The other device deletes both snips before it hears of anything the first one sends later.
  func testBothKeptSnipsStayDeletedAfterAnotherDeviceDeletesThem() async throws {
    for onCreator in [true, false] {
      let (creator, peer) = try await makeKeptBoth(onCreator: onCreator)
      defer { try? FileManager.default.removeItem(at: creator.root) }
      let (device, other) = onCreator ? (creator, peer) : (peer, creator)
      try await deleteEverything(on: other)
      try await syncAll([other, device, other, device])
      try await assertNothingComesBack(on: [creator, peer])
    }
  }

  func testAKeptSnipStaysDeletedWhenItsFileUploadsAgain() async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: true, syncs: false)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    _ = try await peer.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await syncAll([peer, creator, peer])
    try await deleteEverything(on: peer)
    try await syncAll([creator, peer, creator, peer])
    try await assertNothingComesBack(on: [creator, peer])
  }

  func testAMergedSnipStaysDeleted() async throws {
    for deletesOnCreator in [true, false] {
      let (creator, peer) = try await makeSyncedAttachmentClients()
      defer { try? FileManager.default.removeItem(at: creator.root) }
      let (deleting, merging) = deletesOnCreator ? (creator, peer) : (peer, creator)
      let other = try await addTextSnip(to: merging, content: "other")
      try await syncAll([merging, deleting])
      _ = try await deleting.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
      try await merge([creator.snipID, other], on: merging)
      try await syncAll([merging, deleting])
      try await deleteEverything(on: deleting)
      try await syncAll([merging, deleting, merging, deleting])
      try await assertNothingComesBack(on: [creator, peer])
    }
  }

  func testAFileRemovedByItsCreatorBeforeTheDeleteStaysOutOfTheMergedSnip() async throws {
    try await assertRemovedFileStaysRemoved(removesOnCreator: true)
  }

  func testAFileRemovedElsewhereBeforeTheDeleteStaysOutOfTheMergedSnip() async throws {
    try await assertRemovedFileStaysRemoved(removesOnCreator: false)
  }

  /// The file's record arrives in one fetch, and the merged snip in the next.
  func testARemovedFileStaysOutOfAMergedSnipThatArrivesLater() async throws {
    try await assertRemovedFileStaysRemoved(removesOnCreator: true, mergeArrivesLate: true)
    try await assertRemovedFileStaysRemoved(removesOnCreator: false, mergeArrivesLate: true)
  }

  /// Sync marks a file removed on purpose in a field that otherwise holds a path.
  func testARemovedFileDoesNotGetInTheWayOfCleanupExportOrTurningSyncOff() async throws {
    let creator = try await makeAttachmentClient(fileNames: ["first", "second"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await syncAll([creator])
    let files = try await creator.library.checkedSnapshot(sortedBy: .manual).snips.flatMap(\.attachments)
    let kept = try XCTUnwrap(files.first { $0.fileName == "first.txt" })
    try await keepAttachments([kept.id], ofSnip: creator.snipID, in: creator.library)
    _ = try await creator.store.pendingChanges()
    _ = try await creator.library.perform(.pruneAttachments(retaining: []), sortedBy: .manual)

    let relaunched = try reopened(creator)
    let rows = try await snapshot(relaunched.library, relaunched.namespace).publications
    let removed = try XCTUnwrap(rows.first { $0.metadata.attachmentID != kept.id })
    XCTAssertFalse(removed.isLocallyPresent)
    XCTAssertNil(removed.localSourceURL)
    let downloads = CloudAttachmentTransferCoordinator(
      library: relaunched.library, namespace: relaunched.namespace, payloadZone: Self.payloadZone,
      transport: relaunched.transport, maximumCacheBytes: 1_024)
    try await downloads.preserveAllAttachmentsForLocalCopy()
    let moved = try await relaunched.library.transferSnapshot(revision: 1)
    XCTAssertEqual(moved.snips.flatMap(\.attachments).map(\.id), [kept.id])
    let exported = creator.root.appendingPathComponent("export")
    let archive = try await relaunched.library.archive()
    try JSONSnipArchiveTransfer.write(archive, to: exported)
    let read = try JSONSnipArchiveTransfer.read(from: exported)
    XCTAssertEqual(read.snips.flatMap(\.attachments).map(\.fileName), ["first.txt"])

    try await syncAll([relaunched])
    let opened = try await openFiles(on: relaunched)
    XCTAssertEqual(opened.values.flatMap { $0 }, ["first payload"])
    await assertPayloads(1, on: creator)
  }

  /// The new version exists only on the device that deletes the original.
  func testAMergedSnipKeepsAVersionThatHasNotUploadedYet() async throws {
    try await assertMergeKeepsUnsentVersion(onlyQueued: false)
  }

  func testAMergedSnipKeepsAVersionThatIsOnlyInTheUploadQueue() async throws {
    try await assertMergeKeepsUnsentVersion(onlyQueued: true)
  }

  private func assertMergeKeepsUnsentVersion(onlyQueued: Bool, line: UInt = #line) async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let other = try await addTextSnip(to: peer, content: "other")
    try await syncAll([peer, creator])
    let stored = try await snapshot(creator.library, creator.namespace)
    let source = try XCTUnwrap(stored.publications.first?.localSourceURL)
    try Data("a longer changed payload".utf8).write(to: source)
    _ = try await creator.store.pendingChanges()
    _ = try await creator.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    if onlyQueued { try FileManager.default.removeItem(at: source) }
    try await merge([peer.snipID, other], on: peer)
    try await syncAll([peer], line: line)
    if onlyQueued {
      try await withoutRoomForFiles(on: creator) { _ = try? await creator.sync.fetchRemote() }
    }
    try await syncAll([creator, peer, creator], line: line)
    for client in [creator, peer] {
      let files = try await openFiles(on: client)
      XCTAssertEqual(Array(files.values), [["a longer changed payload"]], client.storeURL.path, line: line)
    }
  }

  // MARK: Steps

  private static let bothKept = ["typed elsewhere": ["original payload"], "typed here": ["original payload"]]

  private enum DeleteProgress { case unplanned, planned, sent }

  private func syncAll(_ clients: [AttachmentClient], line: UInt = #line) async throws {
    for client in clients {
      try await client.sync.fetchRemote()
      let sent = try await client.sync.sendPendingUntilSettled()
      XCTAssertTrue(sent.settled, client.storeURL.path, line: line)
      XCTAssertNil(sent.issue, client.storeURL.path, line: line)
    }
  }

  private func merge(_ ids: Set<UUID>, on client: AttachmentClient) async throws {
    _ = try await client.library.perform(.merge(ids: ids, now: Date()), sortedBy: .manual)
  }

  /// Each snip's text and what its files hold, opened the way the app opens them.
  private func openFiles(
    on client: AttachmentClient, transport: (any CloudRecordTransport)? = nil
  ) async throws -> [String: [String]] {
    let current = try await client.library.checkedSnapshot(sortedBy: .manual)
    let downloads = CloudAttachmentTransferCoordinator(
      library: client.library, namespace: client.namespace, payloadZone: Self.payloadZone,
      transport: transport ?? client.transport, maximumCacheBytes: 1_024)
    var files: [String: [String]] = [:]
    for snip in current.snips {
      files[snip.content] = []
      for file in snip.attachments {
        let url = try await downloads.prepare(attachmentID: file.id, for: .open)
        files[snip.content]?.append(String(decoding: try Data(contentsOf: url), as: UTF8.self))
      }
    }
    return files
  }

  private func openOffline(on client: AttachmentClient) async throws -> [String: [String]] {
    let transport = AssetFetchCountingTransport(base: client.transport)
    let files = try await openFiles(on: reopened(client), transport: transport)
    let downloads = await transport.count
    XCTAssertEqual(downloads, 0, "The file opens without a download.")
    return files
  }

  /// Both devices edit the snip, and one of them keeps both versions.
  private func makeKeptBoth(
    onCreator: Bool, downloadsFirst: Bool = false, keeps: Bool = true, syncs: Bool = true
  ) async throws -> (creator: AttachmentClient, peer: AttachmentClient) {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    if downloadsFirst { _ = try await openFiles(on: peer) }
    let (device, other) = onCreator ? (creator, peer) : (peer, creator)
    for (client, text) in [(other, "typed elsewhere"), (device, "typed here")] {
      try await editText(ofSnip: client.snipID, to: text, in: client.library)
      _ = try await client.sync.fetchThenSendOneBatch()
    }
    guard keeps else { return (creator, peer) }
    let scope = SnipRecoveryScope(rawValue: device.namespace.namespaceKey.rawValue)
    let reviews = try await device.library.recoverySnapshot(in: scope).pendingSnips
    _ = try await device.library.resolveRecovery(XCTUnwrap(reviews.first).id, in: scope, choice: .keepBoth)
    if syncs { try await syncAll([device, other, device, other]) }
    return (creator, peer)
  }

  /// The other device deleted the first snip. This one has sent the second file's new upload, but not
  /// the record that names it.
  private func makeHalfUploaded() async throws -> (creator: AttachmentClient, peer: AttachmentClient) {
    let (creator, peer) = try await makeKeptBoth(onCreator: true)
    _ = try await peer.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await syncAll([peer])
    try await creator.sync.fetchThenSendOneBatch()
    let rows = try await snapshot(creator.library, creator.namespace).publications
    let row = try XCTUnwrap(rows.first)
    XCTAssertEqual(rows.count, 1)
    XCTAssertTrue(row.payloadAccepted)
    XCTAssertFalse(row.metadataAccepted)
    return (creator, peer)
  }

  private func onlySnip(withFilesOn client: AttachmentClient) async throws -> UUID {
    let snips = try await client.library.checkedSnapshot(sortedBy: .manual).snips.filter { !$0.attachments.isEmpty }
    XCTAssertEqual(snips.count, 1)
    return try XCTUnwrap(snips.first).id
  }

  /// Nothing can be added to the folder that holds the library's own files.
  private func withoutRoomForFiles(on client: AttachmentClient, _ body: () async throws -> Void) async throws {
    let folder = client.storeURL.deletingLastPathComponent().appendingPathComponent("Attachments")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
    try await body()
  }

  private func deleteEverything(on client: AttachmentClient) async throws {
    let snips = try await client.library.checkedSnapshot(sortedBy: .manual).snips
    XCTAssertFalse(snips.isEmpty)
    _ = try await client.library.perform(.delete(ids: Set(snips.map(\.id))), sortedBy: .manual)
  }

  private func assertNothingComesBack(on clients: [AttachmentClient], line: UInt = #line) async throws {
    for client in clients {
      let left = try await reopened(client).library.checkedSnapshot(sortedBy: .manual).snips.map(\.content)
      XCTAssertEqual(left, [], client.storeURL.path, line: line)
    }
    await assertPayloads(0, on: clients[0], line: line)
  }

  private func assertPayloads(_ count: Int, on client: AttachmentClient, line: UInt = #line) async {
    let payloads = await client.server.storedRecordTypes(in: Self.payloadZone)
    XCTAssertEqual(payloads.count, count, "uploads in iCloud", line: line)
  }

  /// File IDs are random, so this keeps both again until they sort the way the test needs.
  private func makeKeptBoth(
    onCreator: Bool, firstFileSortsFirst: Bool
  ) async throws -> (creator: AttachmentClient, peer: AttachmentClient) {
    for _ in 1...40 {
      let pair = try await makeKeptBoth(onCreator: onCreator, downloadsFirst: true, syncs: false)
      let snips = try await (onCreator ? pair.creator : pair.peer).library.checkedSnapshot(sortedBy: .manual).snips
      let first = try XCTUnwrap(snips.first { $0.id == pair.creator.snipID }?.attachments.first).id
      let second = try XCTUnwrap(snips.first { $0.id != pair.creator.snipID }?.attachments.first).id
      XCTAssertNotEqual(first, second)
      if (first.uuidString < second.uuidString) == firstFileSortsFirst { return pair }
      try? FileManager.default.removeItem(at: pair.creator.root)
    }
    throw CocoaError(.featureUnsupported)
  }

  private func assertKeptWhenErasedWithoutFetching(
    onCreator: Bool, deleteSortsFirst: Bool, line: UInt = #line
  ) async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: onCreator, firstFileSortsFirst: deleteSortsFirst)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let (device, other) = onCreator ? (creator, peer) : (peer, creator)
    try await syncAll([device], line: line)
    _ = try await other.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    _ = try await other.sync.sendPendingUntilSettled()
    await assertPayloads(0, on: creator, line: line)
    try await syncAll([device, other, device, other], line: line)
    for client in [device, other] {
      let files = try await openFiles(on: client)
      XCTAssertEqual(files["typed here"], ["original payload"], client.storeURL.path, line: line)
    }
    await assertPayloads(1, on: creator, line: line)
  }

  /// The other device knows of both snips, so it keeps the upload. The device that kept both
  /// replaces it once, and the old one goes.
  private func assertOneDeleteUploadsOnceMore(onCreator: Bool, line: UInt = #line) async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: onCreator, downloadsFirst: true)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let (device, other) = onCreator ? (creator, peer) : (peer, creator)
    let shared = try await uploadNames(on: device)
    _ = try await other.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await syncAll([other, device, other, device], line: line)
    let replaced = try await uploadNames(on: device)
    XCTAssertEqual(shared.count, 1, line: line)
    XCTAssertEqual(replaced.count, 1, line: line)
    XCTAssertTrue(shared.isDisjoint(with: replaced), line: line)
    for _ in 1...3 { try await syncAll([device, other], line: line) }
    for client in [device, other] {
      let names = try await uploadNames(on: client)
      XCTAssertEqual(names, replaced, client.storeURL.path, line: line)
      let plan = try await client.store.pendingChanges()
      XCTAssertEqual(plan.operations.map(\.id), [], client.storeURL.path, line: line)
    }
    await assertPayloads(1, on: creator, line: line)
  }

  private func uploadNames(on client: AttachmentClient) async throws -> Set<String> {
    Set(try await snapshot(client.library, client.namespace).publications.map(\.metadata.payloadIdentity.recordName))
  }

  private func assertKeepBothKeepsTheFile(onCreator: Bool, line: UInt = #line) async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: onCreator)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    for client in [creator, peer] {
      let files = try await openFiles(on: reopened(client))
      XCTAssertEqual(files, Self.bothKept, client.storeURL.path, line: line)
    }
    await assertPayloads(1, on: creator, line: line)
  }

  private func assertDeletingOneLeavesTheOther(
    keptOnCreator: Bool, deletesOnCreator: Bool, line: UInt = #line
  ) async throws {
    let (creator, peer) = try await makeKeptBoth(onCreator: keptOnCreator)
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deleting = deletesOnCreator ? creator : peer
    _ = try await deleting.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await syncAll([deleting, creator, peer, creator, peer], line: line)
    for client in [creator, peer] {
      let files = try await openFiles(on: reopened(client))
      XCTAssertEqual(files, ["typed here": ["original payload"]], client.storeURL.path, line: line)
    }
    try await deleteEverything(on: deleting)
    try await syncAll([deleting, creator, peer, creator, peer], line: line)
    try await assertNothingComesBack(on: [creator, peer], line: line)
  }

  private func assertMergeKeepsTheFile(
    deletesOnCreator: Bool, _ progress: DeleteProgress, downloadsFirst: Bool = false, line: UInt = #line
  ) async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    if downloadsFirst { _ = try await openFiles(on: peer) }
    let (deleting, merging) = deletesOnCreator ? (creator, peer) : (peer, creator)
    let other = try await addTextSnip(to: merging, content: "other")
    try await syncAll([merging, deleting], line: line)
    _ = try await deleting.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    switch progress {
    case .unplanned: break
    case .planned: _ = try await deleting.store.pendingChanges()
    case .sent: try await syncAll([deleting], line: line)
    }
    try await merge([creator.snipID, other], on: merging)
    try await syncAll([merging, deleting, merging, deleting], line: line)
    for client in [creator, peer] {
      let files = try await openFiles(on: reopened(client))
      XCTAssertEqual(Array(files.values), [["original payload"]], client.storeURL.path, line: line)
    }
    await assertPayloads(1, on: creator, line: line)
  }

  /// One device removes a file and then deletes the snip before it hears of the merge.
  private func assertRemovedFileStaysRemoved(
    removesOnCreator: Bool, mergeArrivesLate: Bool = false, line: UInt = #line
  ) async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients(fileNames: ["first", "second"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let (removing, merging) = removesOnCreator ? (creator, peer) : (peer, creator)
    let other = try await addTextSnip(to: merging, content: "other")
    try await syncAll([merging, removing], line: line)

    let current = try await removing.library.checkedSnapshot(sortedBy: .manual)
    let files = try XCTUnwrap(current.snips.first { $0.id == creator.snipID }).attachments
    let kept = try XCTUnwrap(files.first { $0.fileName == "first.txt" })
    try await keepAttachments([kept.id], ofSnip: creator.snipID, in: removing.library)
    _ = try await removing.store.pendingChanges()
    _ = try await removing.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await merge([creator.snipID, other], on: merging)
    if mergeArrivesLate {
      try await syncAll([merging], line: line)
      let merged = try await onlySnip(withFilesOn: merging)
      await removing.transport.failNextFetchedItem(.snip(merged, in: Self.dataZone), failure: .networkUnavailable)
      _ = try await removing.sync.fetchRemote()
      _ = try await removing.sync.fetchRemote()
      let arrived = try await removing.library.checkedSnapshot(sortedBy: .manual).snips.map(\.id)
      XCTAssertTrue(arrived.contains(merged), line: line)
    }
    try await syncAll([merging, removing, merging, removing], line: line)
    for client in [creator, peer] {
      let files = try await openFiles(on: reopened(client))
      XCTAssertEqual(files.values.flatMap { $0 }, ["first payload"], client.storeURL.path, line: line)
    }
  }
}
