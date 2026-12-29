import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

/// Another device adds a file to a snip before iCloud gets this device's delete. That counts as an
/// edit, so the snip comes back on both devices with all its files (ADR 0014).
extension CloudAttachmentTransferTests {
  private enum Progress { case notPlanned, planned, sendFailed }
  private enum FileChange { case added, replaced }

  private static let original = "original payload"
  private static let new = "from the other device"

  // MARK: The delete waits for Undo

  func testAFileAddedElsewhereSurvivesUndo() async throws {
    try await assertNewFileSurvivesAWaitingDelete(.added, undoes: true)
  }

  func testAFileAddedElsewhereSurvivesTheEndOfUndo() async throws {
    try await assertNewFileSurvivesAWaitingDelete(.added, undoes: false)
  }

  func testAFileReplacedElsewhereSurvivesUndo() async throws {
    try await assertNewFileSurvivesAWaitingDelete(.replaced, undoes: true)
  }

  func testAFileReplacedElsewhereSurvivesTheEndOfUndo() async throws {
    try await assertNewFileSurvivesAWaitingDelete(.replaced, undoes: false)
  }

  func testAFileAddedElsewhereSurvivesUndoPressedBeforeItArrives() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true)
    try await changeFile(.added, on: creator)
    try await deletion.undo()
    try await assertWhole([Self.original, Self.new], on: peer, creator)
  }

  func testAFileAddedElsewhereSurvivesARelaunchWhileTheDeleteWaits() async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    _ = try await startDelete(on: peer)
    try await settle(peer, waits: true)
    try await changeFile(.added, on: creator)
    try await assertWhole([Self.original, Self.new], on: reopened(peer), creator)
  }

  // MARK: The delete hasn't been sent

  func testAFileAddedElsewhereSurvivesAnUnplannedDelete() async throws {
    try await assertNewFileSurvivesAnUnsentDelete(.added, .notPlanned)
  }

  func testAFileAddedElsewhereSurvivesAPlannedDelete() async throws {
    try await assertNewFileSurvivesAnUnsentDelete(.added, .planned)
  }

  func testAFileAddedElsewhereSurvivesADeleteThatFailedToSend() async throws {
    try await assertNewFileSurvivesAnUnsentDelete(.added, .sendFailed)
  }

  func testAFileReplacedElsewhereSurvivesAPlannedDelete() async throws {
    try await assertNewFileSurvivesAnUnsentDelete(.replaced, .planned)
  }

  func testAFileAddedElsewhereSurvivesARelaunchBeforeItArrives() async throws {
    try await assertNewFileSurvivesAnUnsentDelete(.added, .planned, relaunches: true)
  }

  /// A full fetch reads the unchanged snip again beside its new file.
  func testAFileAddedElsewhereSurvivesWhenEverythingIsFetchedAgain() async throws {
    try await assertNewFileSurvivesAnUnsentDelete(.added, .planned, fetchesEverything: true)
  }

  /// A full fetch leaves out the replaced file instead of reporting that it was removed.
  func testAFileReplacedElsewhereSurvivesWhenEverythingIsFetchedAgain() async throws {
    try await assertNewFileSurvivesAnUnsentDelete(.replaced, .planned, fetchesEverything: true)
  }

  // MARK: Changes that leave the delete as it is

  func testRemovingAFileElsewhereDoesNotBringTheSnipBack() async throws {
    try await assertDeleteStands { files in Array(files.dropFirst()) }
  }

  func testReorderingFilesElsewhereDoesNotBringTheSnipBack() async throws {
    try await assertDeleteStands { files in files.reversed() }
  }

  func testFetchingEverythingAgainDoesNotBringTheSnipBack() async throws {
    try await assertDeleteStands(fetchesEverything: true) { files in files }
  }

  // MARK: Helpers

  private func assertNewFileSurvivesAWaitingDelete(
    _ change: FileChange, undoes: Bool, line: UInt = #line
  ) async throws {
    let (creator, peer) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    let deletion = try await startDelete(on: peer)
    try await settle(peer, waits: true, line: line)
    try await changeFile(change, on: creator)
    try await peer.sync.fetchRemote()

    let back = try await peer.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(back.snips.map(\.id), [peer.snipID], "The new file brings the snip back", line: line)
    if undoes {
      try await deletion.undo()
    } else {
      await deletion.session.discardDeletion(token: deletion.token, sortedBy: .manual)
    }
    try await assertWhole(
      change == .added ? [Self.original, Self.new] : [Self.new], on: peer, creator, line: line)
  }

  private func assertNewFileSurvivesAnUnsentDelete(
    _ change: FileChange, _ progress: Progress, relaunches: Bool = false,
    fetchesEverything: Bool = false, line: UInt = #line
  ) async throws {
    let (creator, other) = try await makeSyncedAttachmentClients()
    defer { try? FileManager.default.removeItem(at: creator.root) }
    // With the file here, the delete never waits for Undo.
    try await assertFileOpens(on: other, "downloaded")
    var peer = other
    _ = try await peer.library.perform(.delete(ids: [peer.snipID]), sortedBy: .manual)
    try await changeFile(change, on: creator)
    if progress != .notPlanned {
      let deletion = try await peer.store.pendingChanges()
      XCTAssertFalse(deletion.operations.isEmpty, line: line)
      if progress == .sendFailed {
        let sent = try await peer.server.send(deletion, failures: Dictionary(
          uniqueKeysWithValues: deletion.operations.map { ($0.id, .networkUnavailable) }))
        try await peer.store.stage(.sent(sent), outbound: deletion)
        try await peer.store.applyStaged(sent.id)
      }
    }
    if relaunches { peer = try reopened(peer) }
    if fetchesEverything { peer = try await fetchingEverything(peer) }

    try await assertWhole(
      change == .added ? [Self.original, Self.new] : [Self.new], on: peer, creator,
      reportsFailedSend: progress == .sendFailed, line: line)
  }

  private func assertDeleteStands(
    fetchesEverything: Bool = false, line: UInt = #line, changing: ([UUID]) -> [UUID]
  ) async throws {
    let creator = try await makeAttachmentClient(fileNames: ["first", "second"])
    defer { try? FileManager.default.removeItem(at: creator.root) }
    try await settle(creator, line: line)
    var peer = try attachmentClient(
      root: creator.root, storeURL: creator.root.appendingPathComponent("peer/store"),
      cacheRoot: creator.root.appendingPathComponent("peer-cache"),
      namespace: creator.namespace, server: creator.server, snipID: creator.snipID)
    try await peer.sync.fetchRemote()
    _ = try await peer.library.perform(.delete(ids: [peer.snipID]), sortedBy: .manual)
    _ = try await peer.store.pendingChanges()
    let current = try await creator.library.checkedSnapshot(sortedBy: .manual)
    let files = try XCTUnwrap(current.snips.first).attachments.map(\.id)
    try await keepAttachments(changing(files), ofSnip: creator.snipID, in: creator.library)
    try await settle(creator, line: line)
    if fetchesEverything { peer = try await fetchingEverything(peer) }
    try await peer.sync.fetchRemote()

    let kept = try await peer.library.checkedSnapshot(sortedBy: .manual)
    XCTAssertEqual(kept.snips.map(\.id), [], line: line)
    for client in [peer, creator, peer, creator] { try await settle(client, line: line) }
    try await assertDeletedEverywhere([peer, creator], line: line)
  }

  private func changeFile(_ change: FileChange, on client: AttachmentClient) async throws {
    let source = client.root.appendingPathComponent("new.txt")
    try Data(Self.new.utf8).write(to: source)
    let current = try await client.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(current.snips.first)
    let file = try XCTUnwrap(snip.attachments.first).id
    let edits: [SnipAttachmentEdit] = switch change {
    case .added: [.existing(attachmentID: file), .added(sourceURL: source)]
    case .replaced: [.replacement(attachmentID: file, sourceURL: source)]
    }
    _ = try await client.library.perform(.editAttachments(
      snipID: snip.id, content: snip.content, edits: edits, expectedUpdatedAt: nil, now: Date()
    ), sortedBy: .manual)
    try await settle(client)
  }

  /// The device lost its place in iCloud's changes, so its next fetch reads every record.
  private func fetchingEverything(_ client: AttachmentClient) async throws -> AttachmentClient {
    _ = try await client.store.loadEngineState()
    try await client.store.clearEngineState()
    return try reopened(client)
  }

  /// Both devices show the original snip with exactly these files, and iCloud has each file once.
  private func assertWhole(
    _ expected: [String], on device: AttachmentClient, _ other: AttachmentClient,
    reportsFailedSend: Bool = false, line: UInt = #line
  ) async throws {
    for _ in 0..<2 {
      // A failed send stays reported until the next one, and here nothing is left to send.
      try await settle(device, waits: reportsFailedSend, line: line)
      try await settle(other, line: line)
    }
    for (client, name) in [(device, "this device"), (other, "other device")] {
      let current = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(current.snips.map(\.id), [client.snipID], name, line: line)
      let contents = try await openedFiles(on: client).map { String(decoding: $0, as: UTF8.self) }
      XCTAssertEqual(contents.sorted(), expected.sorted(), name, line: line)
    }
    for (zone, type) in [
      (Self.dataZone, CloudAttachmentRecordCodec.metadataRecordType),
      (Self.payloadZone, CloudAttachmentRecordCodec.payloadRecordType),
    ] {
      let types = await device.server.storedRecordTypes(in: zone)
      XCTAssertEqual(types.filter { $0 == type }.count, expected.count, type, line: line)
    }
  }
}
