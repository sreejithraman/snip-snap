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
    _ = try await addSnip(to: creator)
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

  // MARK: Merge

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
      let other = try await addSnip(to: merging)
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
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let other = try await addSnip(to: peer)
    try await syncAll([peer, creator])
    let stored = try await snapshot(creator.library, creator.namespace)
    let source = try XCTUnwrap(stored.publications.first?.localSourceURL)
    try Data("a longer changed payload".utf8).write(to: source)
    _ = try await creator.store.pendingChanges()
    _ = try await creator.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await merge([peer.snipID, other], on: peer)
    try await syncAll([peer, creator, peer, creator])
    for client in [creator, peer] {
      let files = try await openFiles(on: client)
      XCTAssertEqual(Array(files.values), [["a longer changed payload"]], client.storeURL.path)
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

  private func addSnip(to client: AttachmentClient) async throws -> UUID {
    let added = try await client.library.perform(.add(
      content: "other", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
      attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
    guard case .add(.added(let id)) = added.outcome else { throw CocoaError(.featureUnsupported) }
    return id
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
    onCreator: Bool, downloadsFirst: Bool = false, syncs: Bool = true
  ) async throws -> (creator: AttachmentClient, peer: AttachmentClient) {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    if downloadsFirst { _ = try await openFiles(on: peer) }
    let (device, other) = onCreator ? (creator, peer) : (peer, creator)
    for (client, text) in [(other, "typed elsewhere"), (device, "typed here")] {
      try await editText(ofSnip: client.snipID, to: text, in: client.library)
      _ = try await client.sync.fetchThenSendOneBatch()
    }
    let scope = SnipRecoveryScope(rawValue: device.namespace.namespaceKey.rawValue)
    let reviews = try await device.library.recoverySnapshot(in: scope).pendingSnips
    _ = try await device.library.resolveRecovery(XCTUnwrap(reviews.first).id, in: scope, choice: .keepBoth)
    if syncs { try await syncAll([device, other, device, other]) }
    return (creator, peer)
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
    let other = try await addSnip(to: merging)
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
    removesOnCreator: Bool, line: UInt = #line
  ) async throws {
    let creator = try await makeAttachmentClient(fileNames: ["first", "second"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await syncAll([creator], line: line)
    let peer = try attachmentClient(
      root: creator.root, storeURL: creator.root.appendingPathComponent("peer/store"),
      cacheRoot: creator.root.appendingPathComponent("peer-cache"),
      namespace: creator.namespace, server: creator.server, snipID: creator.snipID)
    try await syncAll([peer], line: line)
    let (removing, merging) = removesOnCreator ? (creator, peer) : (peer, creator)
    let other = try await addSnip(to: merging)
    try await syncAll([merging, removing], line: line)

    let current = try await removing.library.checkedSnapshot(sortedBy: .manual)
    let files = try XCTUnwrap(current.snips.first { $0.id == creator.snipID }).attachments
    let kept = try XCTUnwrap(files.first { $0.fileName == "first.txt" })
    try await keepAttachments([kept.id], ofSnip: creator.snipID, in: removing.library)
    _ = try await removing.store.pendingChanges()
    _ = try await removing.library.perform(.delete(ids: [creator.snipID]), sortedBy: .manual)
    try await merge([creator.snipID, other], on: merging)
    try await syncAll([merging, removing, merging, removing], line: line)
    for client in [creator, peer] {
      let files = try await openFiles(on: reopened(client))
      XCTAssertEqual(files.values.flatMap { $0 }, ["first payload"], client.storeURL.path, line: line)
    }
  }
}
