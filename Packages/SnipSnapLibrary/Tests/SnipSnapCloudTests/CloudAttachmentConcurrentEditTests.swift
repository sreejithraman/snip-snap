import Foundation
import SnipSnapCore
import SnipSnapPersistence
import XCTest

@testable import SnipSnapCloud

extension CloudAttachmentTransferTests {
  func testCompletedPeerReorderReplacesTheCachedOrder() async throws {
    let owner = try await makeAttachmentClient(fileNames: ["a", "b", "c"])
    defer { try? FileManager.default.removeItem(at: owner.root) }
    try await owner.sync.fetchThenSend()
    try await owner.sync.fetchThenSend()
    let original = try await owner.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(original.snips.first(where: { $0.id == owner.snipID }))
    let idsByName = Dictionary(uniqueKeysWithValues: snip.attachments.map { ($0.fileName, $0.id) })
    let first = try XCTUnwrap(idsByName["a.txt"])
    let second = try XCTUnwrap(idsByName["b.txt"])
    let third = try XCTUnwrap(idsByName["c.txt"])
    XCTAssertEqual(snip.attachments.map(\.id), [first, second, third])
    let peer = try attachmentClient(
      root: owner.root,
      storeURL: owner.root.appendingPathComponent("peer.store"),
      namespace: owner.namespace,
      server: owner.server,
      snipID: owner.snipID
    )
    try await peer.sync.fetchRemote()
    try await keepAttachments([second, first, third], ofSnip: owner.snipID, in: peer.library)
    try await keepAttachments([first, third, second], ofSnip: owner.snipID, in: owner.library)
    try await owner.sync.sendPendingUntilSettled()

    let expectedOrder = [first, third, second]
    let published = try await snapshot(owner.library, owner.namespace)
    for (position, id) in expectedOrder.enumerated() {
      let attachment = try publication(of: id, in: published)
      let recordID = CloudAttachmentRecordCodec.recordID(attachment.metadataIdentity)
      let server = try await serverAttachmentMetadata(recordID, on: owner.server)
      XCTAssertEqual(server.position, position, "The peer must fetch a complete remote order.")
    }
    try await peer.sync.fetchRemote()

    let fetched = try await peer.library.checkedSnapshot(sortedBy: .manual)
    let fetchedSnip = try XCTUnwrap(fetched.snips.first(where: { $0.id == owner.snipID }))
    XCTAssertEqual(fetchedSnip.attachments.map(\.id), expectedOrder)
    XCTAssertEqual(fetchedSnip.attachments.map(\.fileName), ["a.txt", "c.txt", "b.txt"])
    let fetchedStorage = try await snapshot(peer.library, owner.namespace)
    for (position, id) in expectedOrder.enumerated() {
      XCTAssertEqual(try publication(of: id, in: fetchedStorage).metadata.position, position)
    }
    try await peer.sync.sendPendingUntilSettled()
    for (position, id) in expectedOrder.enumerated() {
      let attachment = try publication(of: id, in: published)
      let recordID = CloudAttachmentRecordCodec.recordID(attachment.metadataIdentity)
      let server = try await serverAttachmentMetadata(recordID, on: owner.server)
      XCTAssertEqual(server.position, position)
    }
  }

  func testAttachmentOrderUndoSurvivesLostAcknowledgement() async throws {
    enum Interruption: Error { case beforeCommit }

    let pair = try await makeDownloadedAttachmentPair()
    defer { try? FileManager.default.removeItem(at: pair.root) }
    try await pair.sender.fetchRemote()
    let initial = try await pair.senderLibrary.checkedSnapshot(sortedBy: .manual)
    let restored = try XCTUnwrap(initial.snips.first(where: { $0.id == pair.snipID }))
    let order = restored.attachments.map(\.id)
    try await keepAttachments(Array(order.reversed()), ofSnip: pair.snipID, in: pair.senderLibrary)
    do {
      try await pair.sender.sendPendingUntilSettled(beforeApply: { throw Interruption.beforeCommit })
      XCTFail("Expected the reorder result to be lost before staging.")
    } catch Interruption.beforeCommit {}
    let firstID = CloudAttachmentRecordCodec.recordID(pair.first.metadataIdentity)
    let secondID = CloudAttachmentRecordCodec.recordID(pair.second.metadataIdentity)
    let reversedFirst = try await serverAttachmentMetadata(firstID, on: pair.server)
    let reversedSecond = try await serverAttachmentMetadata(secondID, on: pair.server)
    XCTAssertEqual([reversedFirst.position, reversedSecond.position], [1, 0])

    try await restoreSnip(restored, in: pair.senderLibrary)
    let reopened = try attachmentClient(
      root: pair.root,
      storeURL: pair.root.appendingPathComponent("sender.store"),
      namespace: pair.namespace,
      server: pair.server,
      snipID: pair.snipID
    )
    try await reopened.sync.fetchThenSend()
    try await pair.receiver.fetchRemote()

    for library in [reopened.library, pair.receiverLibrary] {
      let local = try await library.checkedSnapshot(sortedBy: .manual)
      let snip = try XCTUnwrap(local.snips.first(where: { $0.id == pair.snipID }))
      XCTAssertEqual(snip.attachments.map(\.id), order)
      XCTAssertEqual(snip.attachments.map(\.fileName), restored.attachments.map(\.fileName))
    }
    let first = try await serverAttachmentMetadata(firstID, on: pair.server)
    let second = try await serverAttachmentMetadata(secondID, on: pair.server)
    XCTAssertEqual([first.position, second.position], [0, 1])
    XCTAssertEqual([first.fileName, second.fileName], restored.attachments.map(\.fileName))
  }

  /// Each device removes a different attachment. The survivor's shifted position is no edit to keep.
  func testRemovingADifferentAttachmentOnEachDeviceRemovesBoth() async throws {
    for (fetchesFirst, editsText) in [(true, false), (false, false), (false, true)] {
      let label = "fetchesFirst=\(fetchesFirst) editsText=\(editsText)"
      let (owner, peer, first, second) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      try await keepAttachments([second.metadata.attachmentID], ofSnip: owner.snipID, in: owner.library)
      if editsText { try await editText(ofSnip: owner.snipID, to: "edited", in: owner.library) }
      try await keepAttachments([first.metadata.attachmentID], ofSnip: owner.snipID, in: peer.library)
      try await peer.sync.sendPendingUntilSettled()
      if fetchesFirst { try await owner.sync.fetchRemote() }
      try await owner.sync.sendPendingUntilSettled()
      for client in [peer, owner] { try await client.sync.fetchThenSend() }

      try await assertAttachments([], on: [owner, peer], label)
      for publication in [first, second] {
        for identity in [publication.metadataIdentity, publication.metadata.payloadIdentity] {
          let record = await owner.server.fullSnapshot(for: CloudAttachmentRecordCodec.recordID(identity))
          XCTAssertNil(record, label)
        }
      }
    }
  }

  /// Both devices remove the first attachment, and the peer removes the second before the owner
  /// retries the shifted position iCloud already holds.
  func testRemovalBetweenAPositionConflictAndItsRetryWins() async throws {
    let (owner, peer, _, second) = try await makeSyncedPairWithTwoAttachments()
    defer { try? FileManager.default.removeItem(at: owner.root) }
    for client in [owner, peer] {
      try await keepAttachments([second.metadata.attachmentID], ofSnip: owner.snipID, in: client.library)
    }
    try await peer.sync.sendPendingUntilSettled()
    try await owner.sync.sendOneBatch()
    try await keepAttachments([], ofSnip: owner.snipID, in: peer.library)
    try await peer.sync.sendPendingUntilSettled()
    try await owner.sync.sendPendingUntilSettled()
    for client in [peer, owner] { try await client.sync.fetchThenSend() }

    try await assertAttachments([], on: [owner, peer])
  }

  /// The peer deletes the whole snip, so the edited snip comes back with the attachment it kept,
  /// even when the snip's own save has to be retried.
  func testEditedSnipDeletedByAPeerKeepsTheAttachmentThatOnlyShifted() async throws {
    for snipSaveFails in [false, true] {
      let label = "snipSaveFails=\(snipSaveFails)"
      let (owner, peer, _, second) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      try await keepAttachments([second.metadata.attachmentID], ofSnip: owner.snipID, in: owner.library)
      try await editText(ofSnip: owner.snipID, to: "edited", in: owner.library)
      _ = try await peer.library.perform(.delete(ids: [owner.snipID]), sortedBy: .manual)
      try await peer.sync.sendPendingUntilSettled()
      if snipSaveFails {
        await owner.transport.failNextSentItem(.snip(owner.snipID, in: Self.dataZone), failure: .retryable)
        try await owner.sync.sendOneBatch()
      }
      try await owner.sync.sendPendingUntilSettled()
      for client in [peer, owner] { try await client.sync.fetchThenSend() }

      try await assertAttachments(["b.txt"], on: [owner, peer], label)
      let local = try await owner.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(local.snips.map(\.content), ["edited"], label)
    }
  }

  /// The new file brings the snip back, so the attachment that only shifted comes back too.
  func testSnipWithANewFileDeletedByAPeerKeepsTheAttachmentThatOnlyShifted() async throws {
    for addsWhileSending in [false, true] {
      let label = "addsWhileSending=\(addsWhileSending)"
      let (owner, peer, _, second) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      let added = owner.root.appendingPathComponent("c.txt")
      try Data("c".utf8).write(to: added)
      let addFile = {
        let local = try await owner.library.checkedSnapshot(sortedBy: .manual)
        let snip = try XCTUnwrap(local.snips.first)
        _ = try await owner.library.perform(
          .editAttachments(
            snipID: snip.id,
            content: snip.content,
            edits: [.existing(attachmentID: second.metadata.attachmentID), .added(sourceURL: added)],
            expectedUpdatedAt: snip.updatedAt,
            now: Date(timeIntervalSince1970: 3)
          ),
          sortedBy: .manual
        )
      }
      try await keepAttachments([second.metadata.attachmentID], ofSnip: owner.snipID, in: owner.library)
      if !addsWhileSending { try await addFile() }
      _ = try await peer.library.perform(.delete(ids: [owner.snipID]), sortedBy: .manual)
      try await peer.sync.sendPendingUntilSettled()
      let outbound = try await owner.store.pendingChanges()
      let sent = try await owner.transport.send(outbound)
      if addsWhileSending { try await addFile() }
      try await owner.store.stage(.sent(sent), outbound: outbound)
      try await owner.store.applyStaged(sent.id)
      try await owner.transport.confirmApplied(sent.id)
      for client in [owner, peer, owner] { try await client.sync.fetchThenSend() }
      try await owner.sync.sendPendingUntilSettled()
      try await peer.sync.fetchRemote()

      try await assertAttachments(["b.txt", "c.txt"], on: [owner, peer], label)
    }
  }

  /// A file added or replaced on one device outlives a deletion or merge of its snip that iCloud
  /// accepted first, whichever device hears about the other's change first.
  func testNewFileOutlivesAPeersSnipDeletion() async throws {
    for replaces in [false, true] {
      for merges in [false, true] {
        for fetchesFirst in [false, true] {
          let label = "replaces=\(replaces) merges=\(merges) fetchesFirst=\(fetchesFirst)"
          let (owner, peer, first, second) = try await makeSyncedPairWithTwoAttachments()
          defer { try? FileManager.default.removeItem(at: owner.root) }
          let otherID = merges ? try await addSyncedSnip(on: peer, sharedWith: owner) : nil
          let bytes = try await addNewFile(on: owner, keeping: first, second, replacesSecond: replaces)
          if let otherID {
            _ = try await peer.library.perform(.merge(ids: [owner.snipID, otherID], now: Date()), sortedBy: .manual)
          } else {
            _ = try await peer.library.perform(.delete(ids: [owner.snipID]), sortedBy: .manual)
          }
          try await peer.sync.sendPendingUntilSettled()
          if fetchesFirst { try await owner.sync.fetchRemote() }
          try await owner.sync.sendPendingUntilSettled()
          for client in [peer, owner, peer] { try await client.sync.fetchThenSend() }

          let merged = replaces ? ["a.txt"] : ["a.txt", "b.txt"]
          let expected = (merges ? [merged] : []) + [["new.txt"]]
          for client in [owner, peer] {
            let settled = try await client.library.checkedSnapshot(sortedBy: .manual)
            let names = settled.snips.map { $0.attachments.map(\.fileName) }.sorted { $0[0] < $1[0] }
            XCTAssertEqual(names, expected, label)
          }
          let published = try await snapshot(owner.library, owner.namespace)
          let file = try XCTUnwrap(published.publications.first { $0.metadata.fileName == "new.txt" }, label)
          let payloadID = CloudAttachmentRecordCodec.recordID(file.metadata.payloadIdentity)
          let asset = await owner.server.asset(for: payloadID, field: CloudAttachmentRecordCodec.assetField)
          XCTAssertEqual(try Data(contentsOf: XCTUnwrap(asset, label)), bytes, label)
        }
      }
    }
  }

  /// The merged snip keeps the files it took from a snip another device was still changing.
  func testMergedSnipKeepsItsFilesWhenAPeerChangesTheOriginal() async throws {
    enum Change: CaseIterable { case text, removeFirst, removeFirstAndAdd }
    for change in Change.allCases {
      for ownerMerges in [false, true] {
        for fetchesFirst in [false, true] {
          let label = "change=\(change) ownerMerges=\(ownerMerges) fetchesFirst=\(fetchesFirst)"
          let (owner, peer, first, second) = try await makeSyncedPairWithTwoAttachments()
          defer { try? FileManager.default.removeItem(at: owner.root) }
          let (editor, merger) = ownerMerges ? (peer, owner) : (owner, peer)
          let otherID = try await addSyncedSnip(on: merger, sharedWith: editor)
          switch change {
          case .text:
            try await editText(ofSnip: owner.snipID, to: "edited", in: editor.library)
          case .removeFirst:
            try await keepAttachments([second.metadata.attachmentID], ofSnip: owner.snipID, in: editor.library)
          case .removeFirstAndAdd:
            _ = try await addNewFile(on: editor, keeping: second, first, replacesSecond: true)
          }
          _ = try await merger.library.perform(.merge(ids: [owner.snipID, otherID], now: Date()), sortedBy: .manual)
          try await merger.sync.sendPendingUntilSettled()
          if fetchesFirst { try await editor.sync.fetchRemote() }
          try await editor.sync.sendPendingUntilSettled()
          for client in [merger, editor, merger, editor] { try await client.sync.fetchThenSend() }

          // A fetch that moves the file before its removal is sent keeps the file.
          let merged = change == .text || ownerMerges && fetchesFirst ? ["a.txt", "b.txt"] : ["b.txt"]
          let expected: [[String]] = switch change {
          case .text: [[], merged]
          case .removeFirst: [merged]
          case .removeFirstAndAdd: [merged, ["new.txt"]]
          }
          for client in [editor, merger] {
            let settled = try await client.library.checkedSnapshot(sortedBy: .manual)
            let names = settled.snips.map { $0.attachments.map(\.fileName) }
              .sorted { ($0.first ?? "") < ($1.first ?? "") }
            XCTAssertEqual(names, expected, "\(label) editor=\(client.storeURL == editor.storeURL)")
            let mergedSnip = settled.snips.first { $0.content.contains("other") }
            XCTAssertEqual(mergedSnip?.attachments.map(\.fileName), merged, label)
            if change == .text {
              let recovered = settled.snips.first { $0.id != mergedSnip?.id }
              XCTAssertEqual(recovered?.content, "edited", label)
              XCTAssertEqual(recovered?.listID, SnipList.inbox.id, label)
            }
          }
          let published = try await snapshot(owner.library, owner.namespace)
          for file in published.publications {
            let payloadID = CloudAttachmentRecordCodec.recordID(file.metadata.payloadIdentity)
            let asset = await owner.server.asset(for: payloadID, field: CloudAttachmentRecordCodec.assetField)
            XCTAssertNotNil(asset, "\(label) \(file.metadata.fileName)")
          }
        }
      }
    }
  }

  /// iCloud moved the files into this device's own merge, but the device never heard back.
  func testFilesSurviveUndoingOrRepeatingAMergeWhoseReplyWasLost() async throws {
    enum Interruption: Error { case beforeCommit }
    for mergesAgain in [false, true] {
      let label = "mergesAgain=\(mergesAgain)"
      let (owner, peer, _, _) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      let otherID = try await addSyncedSnip(on: owner, sharedWith: peer)
      let thirdID = try await addSyncedSnip(on: owner, sharedWith: peer)
      let original = try await owner.library.checkedSnapshot(sortedBy: .manual)
      _ = try await owner.library.perform(.merge(ids: [owner.snipID, otherID], now: Date()), sortedBy: .manual)
      if mergesAgain {
        // The merged snip goes out in an earlier batch, whose reply arrives.
        try await sendOnly(from: owner) { !$0.name.hasPrefix("a-") }
      }
      do {
        try await owner.sync.sendPendingUntilSettled(beforeApply: { throw Interruption.beforeCommit })
        XCTFail("Expected the reply to be lost.")
      } catch Interruption.beforeCommit {}
      let merged = try await owner.library.checkedSnapshot(sortedBy: .manual)
      let mergedID = try XCTUnwrap(merged.snips.first { !$0.attachments.isEmpty }).id
      if mergesAgain {
        _ = try await owner.library.perform(.merge(ids: [mergedID, thirdID], now: Date()), sortedBy: .manual)
      } else {
        _ = try await owner.library.perform(.delete(ids: [mergedID]), sortedBy: .manual)
        let restored = original.snips.filter { [owner.snipID, otherID].contains($0.id) }
        _ = try await owner.library.perform(.restore(snips: restored), sortedBy: .manual)
      }
      let relaunched = try reopened(owner)
      try await relaunched.sync.sendPendingUntilSettled()
      for client in [peer, relaunched, peer] { try await client.sync.fetchThenSend() }

      for client in [relaunched, peer] {
        let settled = try await client.library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(settled.snips.flatMap(\.attachments).map(\.fileName), ["a.txt", "b.txt"], label)
        if mergesAgain { XCTAssertEqual(settled.snips.count, 1, label) }
      }
    }
  }

  func testMergingAgainWhileTheFirstMergeIsSendingKeepsTheFiles() async throws {
    let (owner, peer, _, _) = try await makeSyncedPairWithTwoAttachments()
    defer { try? FileManager.default.removeItem(at: owner.root) }
    let otherID = try await addSyncedSnip(on: owner, sharedWith: peer)
    let thirdID = try await addSyncedSnip(on: owner, sharedWith: peer)
    _ = try await owner.library.perform(.merge(ids: [owner.snipID, otherID], now: Date()), sortedBy: .manual)
    let outbound = try await owner.store.pendingChanges()
    let sent = try await owner.transport.send(outbound)
    let merged = try await owner.library.checkedSnapshot(sortedBy: .manual)
    let mergedID = try XCTUnwrap(merged.snips.first { !$0.attachments.isEmpty }).id
    _ = try await owner.library.perform(.merge(ids: [mergedID, thirdID], now: Date()), sortedBy: .manual)
    _ = try await owner.store.pendingChanges()
    try await owner.store.stage(.sent(sent), outbound: outbound)
    try await owner.store.applyStaged(sent.id)
    try await owner.transport.confirmApplied(sent.id)
    try await owner.sync.sendPendingUntilSettled()
    for client in [peer, owner, peer] { try await client.sync.fetchThenSend() }

    try await assertAttachments(["a.txt", "b.txt"], on: [owner, peer])
  }

  func testReorderingAMergeWhoseReplyWasLostKeepsTheNewOrder() async throws {
    enum Interruption: Error { case beforeCommit }
    for ownerMerges in [false, true] {
      let (owner, peer, first, second) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      let (merger, other) = ownerMerges ? (owner, peer) : (peer, owner)
      let otherID = try await addSyncedSnip(on: merger, sharedWith: other)
      _ = try await merger.library.perform(.merge(ids: [owner.snipID, otherID], now: Date()), sortedBy: .manual)
      do {
        try await merger.sync.sendPendingUntilSettled(beforeApply: { throw Interruption.beforeCommit })
        XCTFail("Expected the reply to be lost.")
      } catch Interruption.beforeCommit {}
      let merged = try await merger.library.checkedSnapshot(sortedBy: .manual)
      try await keepAttachments(
        [second.metadata.attachmentID, first.metadata.attachmentID],
        ofSnip: XCTUnwrap(merged.snips.first).id, in: merger.library)
      let relaunched = try reopened(merger)
      try await relaunched.sync.sendPendingUntilSettled()
      for client in [other, relaunched] { try await client.sync.fetchThenSend() }

      try await assertAttachments(["b.txt", "a.txt"], on: [relaunched, other], "ownerMerges=\(ownerMerges)")
    }
  }

  func testTwoDevicesMergingTheSameSnipKeepItsFilesOnce() async throws {
    for ownerSendsFirst in [false, true] {
      let label = "ownerSendsFirst=\(ownerSendsFirst)"
      let (owner, peer, _, _) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      let ownerOther = try await addSyncedSnip(on: owner, sharedWith: peer)
      let peerOther = try await addSyncedSnip(on: owner, sharedWith: peer)
      _ = try await owner.library.perform(.merge(ids: [owner.snipID, ownerOther], now: Date()), sortedBy: .manual)
      _ = try await peer.library.perform(.merge(ids: [owner.snipID, peerOther], now: Date()), sortedBy: .manual)
      let (sender, later) = ownerSendsFirst ? (owner, peer) : (peer, owner)
      let kept = try await sender.library.checkedSnapshot(sortedBy: .manual)
      let keptID = try XCTUnwrap(kept.snips.first { !$0.attachments.isEmpty }).id
      for client in [sender, later] { try await client.sync.sendPendingUntilSettled() }
      for client in [sender, later, sender] { try await client.sync.fetchThenSend() }

      for client in [owner, peer] {
        let settled = try await client.library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(settled.snips.count, 2, label)
        XCTAssertEqual(settled.snips.flatMap(\.attachments).map(\.fileName), ["a.txt", "b.txt"], label)
        XCTAssertEqual(settled.snips.first { $0.id == keptID }?.attachments.count, 2, label)
      }
    }
  }

  /// The merged snip reaches the editing device before the new list it belongs to.
  func testMergedSnipWaitingForItsListKeepsItsFiles() async throws {
    for ownerMerges in [false, true] {
      let label = "ownerMerges=\(ownerMerges)"
      let (owner, peer, _, _) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      let (editor, merger) = ownerMerges ? (peer, owner) : (owner, peer)
      let otherID = try await addSyncedSnip(on: merger, sharedWith: editor)
      _ = try await merger.library.perform(.merge(ids: [owner.snipID, otherID], now: Date()), sortedBy: .manual)
      let merged = try await merger.library.checkedSnapshot(sortedBy: .manual)
      let mergedID = try XCTUnwrap(merged.snips.first).id
      let created = try await merger.library.perform(
        .createList(name: "Later", systemImage: "folder"), sortedBy: .manual)
      let listID = try XCTUnwrap(created.snapshot.lists.first { $0.name == "Later" }).id
      _ = try await merger.library.perform(.moveChronologically(ids: [mergedID], to: listID), sortedBy: .manual)
      try await sendOnly(from: merger) { $0 == .snip(mergedID, in: Self.dataZone) }
      try await editor.sync.fetchRemote()
      try await merger.sync.sendPendingUntilSettled()
      try await editText(ofSnip: owner.snipID, to: "edited", in: editor.library)
      try await editor.sync.sendPendingUntilSettled()
      for client in [merger, editor, merger] { try await client.sync.fetchThenSend() }

      for client in [editor, merger] {
        let settled = try await client.library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(settled.snips.count, 2, label)
        let mergedSnip = settled.snips.first { $0.id == mergedID }
        XCTAssertEqual(mergedSnip?.attachments.map(\.fileName), ["a.txt", "b.txt"], label)
      }
    }
  }

  /// A third device that already opened the new file hears about the deletion before its owner does.
  func testNewFileOutlivesAPeersSnipDeletionSeenFirstByAnotherDevice() async throws {
    let (owner, peer, first, second) = try await makeSyncedPairWithTwoAttachments()
    defer { try? FileManager.default.removeItem(at: owner.root) }
    let other = try attachmentClient(
      root: owner.root, storeURL: owner.root.appendingPathComponent("other.store"),
      namespace: owner.namespace, server: owner.server, snipID: owner.snipID
    )
    _ = try await addNewFile(on: owner, keeping: first, second, replacesSecond: false)
    try await owner.sync.sendPendingUntilSettled()
    try await other.sync.fetchRemote()
    let seen = try await snapshot(other.library, other.namespace)
    let file = try XCTUnwrap(seen.publications.first { $0.metadata.fileName == "new.txt" })
    let downloads = transferCoordinator(other.library, other.namespace, transport: other.transport)
    _ = try await downloads.download(attachmentID: file.metadata.attachmentID)

    _ = try await peer.library.perform(.delete(ids: [owner.snipID]), sortedBy: .manual)
    try await peer.sync.sendPendingUntilSettled()
    for client in [other, peer, owner, other, peer] { try await client.sync.fetchThenSend() }

    try await assertAttachments(["new.txt"], on: [owner, peer, other])
  }

  func testTwoDevicesCanEachRecoverTheirEditOfADeletedSnip() async throws {
    for addsFiles in [false, true] {
      let label = "addsFiles=\(addsFiles)"
      let (owner, peer, first, second) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      let other = try attachmentClient(
        root: owner.root, storeURL: owner.root.appendingPathComponent("other.store"),
        namespace: owner.namespace, server: owner.server, snipID: owner.snipID
      )
      try await other.sync.fetchRemote()
      for (client, name) in [(owner, "owner.txt"), (other, "other.txt")] {
        if addsFiles {
          _ = try await addNewFile(on: client, named: name, keeping: first, second, replacesSecond: false)
        } else {
          _ = try await client.library.perform(
            .update(id: owner.snipID, content: name, attachmentURLs: nil, expectedUpdatedAt: nil, now: Date()),
            sortedBy: .manual)
        }
      }
      _ = try await peer.library.perform(.delete(ids: [owner.snipID]), sortedBy: .manual)
      try await peer.sync.sendPendingUntilSettled()
      if addsFiles { for client in [owner, other] { try await client.sync.sendPendingUntilSettled() } }
      for client in [owner, other, peer, owner, other, peer] { try await client.sync.fetchThenSend() }

      for client in [owner, other, peer] {
        let settled = try await client.library.checkedSnapshot(sortedBy: .manual)
        let found = settled.snips.flatMap { addsFiles ? $0.attachments.map(\.fileName) : [$0.content] }
        XCTAssertEqual(found.sorted(), ["other.txt", "owner.txt"], label)
      }
    }
  }

  func testSnipDeletionStaysDeletedAfterTheOwnerRefetchesEverything() async throws {
    let (owner, peer, _, _) = try await makeSyncedPairWithTwoAttachments()
    defer { try? FileManager.default.removeItem(at: owner.root) }
    let backup = owner.root.appendingPathComponent("Backup", isDirectory: true)
    try JSONSnipArchiveTransfer.write(try await owner.library.archive(), to: backup)
    _ = try await peer.library.perform(.delete(ids: [owner.snipID]), sortedBy: .manual)
    try await peer.sync.sendPendingUntilSettled()
    let relaunched = try await refetchEverything(on: owner)
    for client in [relaunched, peer, relaunched, peer] { try await client.sync.fetchThenSend() }

    for client in [relaunched, peer] {
      let settled = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertTrue(settled.snips.isEmpty)
    }

    // Restoring the snip from a backup uploads its files again.
    let preview = try await SnipLibraryImport.preview(backupURL: backup, target: relaunched.library)
    _ = try await relaunched.library.applyImport(preview)
    try await relaunched.sync.sendPendingUntilSettled()
    try await peer.sync.fetchRemote()
    try await assertAttachments(["a.txt", "b.txt"], on: [relaunched, peer])
  }

  /// The merge is only half uploaded: the original snip is gone, and its files haven't moved yet.
  func testFilesSurviveRefetchingEverythingDuringAPeersMerge() async throws {
    let (owner, peer, first, second) = try await makeSyncedPairWithTwoAttachments()
    defer { try? FileManager.default.removeItem(at: owner.root) }
    let otherID = try await addSyncedSnip(on: peer, sharedWith: owner)
    try await keepAttachments(
      [second.metadata.attachmentID, first.metadata.attachmentID], ofSnip: owner.snipID, in: owner.library)
    try await owner.sync.sendPendingUntilSettled()
    _ = try await peer.library.perform(.merge(ids: [owner.snipID, otherID], now: Date()), sortedBy: .manual)
    try await peer.sync.sendOneBatch()
    let relaunched = try await refetchEverything(on: owner)
    try await peer.sync.sendPendingUntilSettled()
    for client in [relaunched, peer, relaunched, peer] { try await client.sync.fetchThenSend() }

    for client in [relaunched, peer] {
      let settled = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(settled.snips.map { Set($0.attachments.map(\.fileName)) }, [["a.txt", "b.txt"]])
    }
  }

  /// The file changes on disk after its position save leaves, before sync next reads the file.
  func testFileEditedWhileItsPositionSaveIsInFlightOutlivesAPeersRemoval() async throws {
    for editsAfterStaging in [false, true] {
      let label = "editsAfterStaging=\(editsAfterStaging)"
      let (owner, peer, first, second) = try await makeSyncedPairWithTwoAttachments()
      defer { try? FileManager.default.removeItem(at: owner.root) }
      try await keepAttachments([second.metadata.attachmentID], ofSnip: owner.snipID, in: owner.library)
      try await keepAttachments([first.metadata.attachmentID], ofSnip: owner.snipID, in: peer.library)
      try await peer.sync.sendPendingUntilSettled()
      let outbound = try await owner.store.pendingChanges()
      let sent = try await owner.transport.send(outbound)
      XCTAssertTrue(sent.items.contains(.unknownItem(CloudAttachmentRecordCodec.recordID(second.metadataIdentity))))
      let bytes = Data("edited while sending".utf8)
      let file = try XCTUnwrap(second.localSourceURL)
      if !editsAfterStaging { try bytes.write(to: file) }
      try await owner.store.stage(.sent(sent), outbound: outbound)
      if editsAfterStaging { try bytes.write(to: file) }
      try await owner.store.applyStaged(sent.id)
      try await owner.transport.confirmApplied(sent.id)
      try await owner.sync.sendPendingUntilSettled()
      for client in [peer, owner] { try await client.sync.fetchThenSend() }

      try await assertAttachments(["b.txt"], on: [owner, peer], label)
      let settled = try await snapshot(owner.library, owner.namespace)
      let republished = try XCTUnwrap(settled.publications.first, label)
      let payloadID = CloudAttachmentRecordCodec.recordID(republished.metadata.payloadIdentity)
      let asset = await owner.server.asset(for: payloadID, field: CloudAttachmentRecordCodec.assetField)
      XCTAssertEqual(try Data(contentsOf: XCTUnwrap(asset)), bytes, label)
    }
  }

  /// `owner` holds the original files of a snip with "a.txt" and "b.txt", and `peer` has fetched it.
  private func makeSyncedPairWithTwoAttachments() async throws -> (
    owner: AttachmentClient, peer: AttachmentClient,
    first: CloudAttachmentPublication, second: CloudAttachmentPublication
  ) {
    let owner = try await makeAttachmentClient(fileNames: ["a", "b"])
    try await owner.sync.sendPendingUntilSettled()
    let peer = try attachmentClient(
      root: owner.root,
      storeURL: owner.root.appendingPathComponent("peer.store"),
      namespace: owner.namespace,
      server: owner.server,
      snipID: owner.snipID
    )
    try await peer.sync.fetchRemote()
    let published = try await snapshot(owner.library, owner.namespace)
    let order = published.publications.sorted { $0.metadata.position < $1.metadata.position }
    return (owner, peer, try XCTUnwrap(order.first), try XCTUnwrap(order.last))
  }

  /// Relaunches with no sync state, and fetches the whole zone.
  private func refetchEverything(on client: AttachmentClient) async throws -> AttachmentClient {
    let relaunched = try reopened(client)
    try await relaunched.store.prepareInitialFetch()
    try await relaunched.transport.start(state: nil)
    let fetched = try await relaunched.transport.fetch(scope: .all)
    // iCloud omits deleted records from a full fetch instead of reporting them.
    let complete = CloudFetchedBatch(
      id: fetched.id,
      items: fetched.items.filter { if case .deleted = $0 { false } else { true } },
      databaseEvents: fetched.databaseEvents, zoneEvents: fetched.zoneEvents,
      engineState: fetched.engineState, isInitialFetch: true
    )
    try await relaunched.store.stage(.fetched(complete), outbound: nil)
    try await relaunched.store.applyStaged(complete.id)
    try await relaunched.transport.confirmApplied(complete.id)
    return relaunched
  }

  /// Sends part of the pending work as its own batch, and applies the reply.
  private func sendOnly(from client: AttachmentClient, where isIncluded: (CloudRecordID) -> Bool) async throws {
    let operations = try await client.store.pendingChanges().operations.filter { isIncluded($0.id) }
    XCTAssertFalse(operations.isEmpty)
    let batch = CloudOutboundBatch(operations: operations, zonesToSave: [])
    let sent = try await client.transport.send(batch)
    try await client.store.stage(.sent(sent), outbound: batch)
    try await client.store.applyStaged(sent.id)
    try await client.transport.confirmApplied(sent.id)
  }

  private func addSyncedSnip(on client: AttachmentClient, sharedWith other: AttachmentClient) async throws -> UUID {
    let added = try await client.library.perform(
      .add(content: "other", origin: .quickEntry, source: nil, listID: SnipList.inbox.id,
        attachmentURLs: [], requestID: UUID(), now: Date()),
      sortedBy: .manual
    )
    guard case .add(.added(let id)) = added.outcome else { throw CancellationError() }
    try await client.sync.sendPendingUntilSettled()
    try await other.sync.fetchRemote()
    return id
  }

  private func addNewFile(
    on client: AttachmentClient, named name: String = "new.txt", keeping first: CloudAttachmentPublication,
    _ second: CloudAttachmentPublication, replacesSecond: Bool
  ) async throws -> Data {
    let bytes = Data("new bytes".utf8)
    let source = client.root.appendingPathComponent(name)
    try bytes.write(to: source)
    let local = try await client.library.checkedSnapshot(sortedBy: .manual)
    let snip = try XCTUnwrap(local.snips.first { $0.id == client.snipID })
    let kept = SnipAttachmentEdit.existing(attachmentID: first.metadata.attachmentID)
    let secondID = second.metadata.attachmentID
    _ = try await client.library.perform(
      .editAttachments(
        snipID: snip.id,
        content: snip.content,
        edits: replacesSecond
          ? [kept, .replacement(attachmentID: secondID, sourceURL: source)]
          : [kept, .existing(attachmentID: secondID), .added(sourceURL: source)],
        expectedUpdatedAt: snip.updatedAt,
        now: Date(timeIntervalSince1970: 2)
      ),
      sortedBy: .manual
    )
    return bytes
  }

  private func assertAttachments(
    _ fileNames: [String], on clients: [AttachmentClient], _ label: String = "", line: UInt = #line
  ) async throws {
    for client in clients {
      let local = try await client.library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(local.snips.map { $0.attachments.map(\.fileName) }, [fileNames], label, line: line)
    }
  }
}
