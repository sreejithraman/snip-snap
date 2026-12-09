import Foundation
import SnipSnapCore
import XCTest

@testable import SnipSnapPersistence

extension SnipLibraryBehaviorTests {
  func testBatchRejectsAttachmentPruningBeforeAnySideEffect() async throws {
    try await withLibrary { directory, library in
      let sourceURL = directory.appendingPathComponent("keep-me.txt")
      try Data("Keep".utf8).write(to: sourceURL)
      let added = try await library.perform(
        .add(
          content: "Has file",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [sourceURL],
          requestID: UUID(),
          now: Date(timeIntervalSince1970: 100)
        ),
        sortedBy: .manual
      )
      let snip = try XCTUnwrap(added.snapshot.snips.first)
      let attachment = try XCTUnwrap(snip.attachments.first)
      let storedURL = try XCTUnwrap(added.snapshot.attachmentURLs[attachment.id])

      await assertThrows(.invalidCommand) {
        _ = try await library.perform(
          .batch([
            .delete(ids: [snip.id]),
            .pruneAttachments(retaining: []),
          ]),
          sortedBy: .manual
        )
      }

      let snapshot = await library.snapshot(sortedBy: .manual)
      XCTAssertTrue(snapshot.snips.contains(where: { $0.id == snip.id }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))
    }
  }

  func testLargeNewTextIsStoredAsAnAttachment() async throws {
    try await withLibrary { directory, library in
      let text = String(repeating: "p", count: LargePastedText.attachmentCharacterLimit)
      let added = try await library.perform(
        .add(
          content: text,
          origin: .selection,
          source: SnipSource(applicationName: "Safari"),
          listID: SnipList.inboxID,
          attachmentURLs: [],
          requestID: UUID(),
          now: Date(timeIntervalSince1970: 100)
        ),
        sortedBy: .chronological
      )
      let snip = try XCTUnwrap(added.snapshot.snips.first)
      XCTAssertEqual(snip.content, "")
      XCTAssertEqual(snip.attachments.count, 1)
      let attachment = try XCTUnwrap(snip.attachments.first)
      XCTAssertTrue(attachment.fileName.hasPrefix("Pasted Text "))
      XCTAssertTrue(attachment.fileName.hasSuffix(".txt"))
      let storedURL = try XCTUnwrap(added.snapshot.attachmentURLs[attachment.id])
      XCTAssertEqual(
        String(data: try Data(contentsOf: storedURL), encoding: .utf8),
        text)

      let short = try await add(
        String(repeating: "s", count: LargePastedText.attachmentCharacterLimit - 1),
        requestID: UUID(),
        at: 200,
        to: SnipList.inboxID,
        in: library
      )
      XCTAssertEqual(
        short.content.count,
        LargePastedText.attachmentCharacterLimit - 1)
      XCTAssertTrue(short.attachments.isEmpty)
    }
  }

  func testAttachmentRecordsAndSharedFilesSurviveReopen() async throws {
    try await withLibrary { directory, library in
      let sourceURL = directory.appendingPathComponent("note.txt")
      try Data("Attachment body".utf8).write(to: sourceURL)
      let added = try await library.perform(
        .add(
          content: "With file",
          origin: .quickEntry,
          source: SnipSource(applicationName: "Tests", windowTitle: "Contract"),
          listID: SnipList.inboxID,
          attachmentURLs: [sourceURL],
          requestID: UUID(),
          now: Date(timeIntervalSince1970: 100)
        ),
        sortedBy: .chronological
      )
      let attachment = try XCTUnwrap(added.snapshot.snips.first?.attachments.first)
      XCTAssertEqual(attachment.fileName, "note.txt")
      XCTAssertEqual(attachment.byteCount, 15)
      let storedURL = try XCTUnwrap(added.snapshot.attachmentURLs[attachment.id])
      XCTAssertEqual(
        try Data(contentsOf: storedURL), Data("Attachment body".utf8))

      _ = try await library.perform(
        .add(
          content: "Shares file",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [storedURL],
          requestID: UUID(),
          now: Date(timeIntervalSince1970: 200)
        ),
        sortedBy: .chronological
      )

      let reopened = try open(in: directory)
      let snapshot = await reopened.snapshot(sortedBy: .chronological)
      XCTAssertEqual(snapshot.snips.map(\.content), ["Shares file", "With file"])
      XCTAssertEqual(snapshot.snips.last?.source?.windowTitle, "Contract")
      XCTAssertEqual(
        snapshot.snips.flatMap(\.attachments).map(\.id), [attachment.id, attachment.id])
      let reopenedURL = try XCTUnwrap(snapshot.attachmentURLs[attachment.id])
      XCTAssertEqual(
        try Data(contentsOf: reopenedURL), Data("Attachment body".utf8))
    }
  }

  func testAttachmentPruningKeepsRetainedFilesAndRemovesTheRest() async throws {
    try await withLibrary { _, library in
      let sourceDirectory = temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: sourceDirectory) }
      let sourceURL = sourceDirectory.appendingPathComponent("remove-me.txt")
      try Data("Temporary".utf8).write(to: sourceURL)
      let added = try await library.perform(
        .add(
          content: "File",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [sourceURL],
          requestID: UUID(),
          now: Date(timeIntervalSince1970: 100)
        ),
        sortedBy: .chronological
      )
      let snip = try XCTUnwrap(added.snapshot.snips.first)
      let attachment = try XCTUnwrap(snip.attachments.first)
      let storedURL = try XCTUnwrap(added.snapshot.attachmentURLs[attachment.id])

      _ = try await library.perform(.delete(ids: [snip.id]), sortedBy: .chronological)
      XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))
      _ = try await library.perform(
        .pruneAttachments(retaining: [attachment.id]),
        sortedBy: .chronological
      )
      XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))
      _ = try await library.perform(
        .pruneAttachments(retaining: []),
        sortedBy: .chronological
      )
      XCTAssertFalse(FileManager.default.fileExists(atPath: storedURL.path))
    }
  }

  func testEditingAttachmentsKeepsUnchangedFiles() async throws {
    try await withLibrary { directory, library in
      let sourceDirectory = temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: sourceDirectory) }
      let firstSource = sourceDirectory.appendingPathComponent("first.txt")
      let secondSource = sourceDirectory.appendingPathComponent("second.txt")
      let replacementSource = sourceDirectory.appendingPathComponent("replacement.txt")
      try Data("First".utf8).write(to: firstSource)
      try Data("Second".utf8).write(to: secondSource)
      try Data("Replacement".utf8).write(to: replacementSource)

      let added = try await library.perform(
        .add(
          content: "Two files",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [firstSource, secondSource],
          requestID: UUID(),
          now: Date(timeIntervalSince1970: 100)
        ),
        sortedBy: .chronological
      )
      let original = try XCTUnwrap(added.snapshot.snips.first)
      let first = try XCTUnwrap(original.attachments.first)
      let second = try XCTUnwrap(original.attachments.last)
      let firstStoredURL = try XCTUnwrap(added.snapshot.attachmentURLs[first.id])
      let secondStoredURL = try XCTUnwrap(added.snapshot.attachmentURLs[second.id])

      let edited = try await library.perform(
        .editAttachments(
          snipID: original.id,
          content: "Two files, revised",
          edits: [
            .replacement(attachmentID: first.id, sourceURL: replacementSource),
            .existing(attachmentID: second.id),
          ],
          expectedUpdatedAt: original.updatedAt,
          now: Date(timeIntervalSince1970: 200)
        ),
        sortedBy: .chronological
      )
      let revised = try XCTUnwrap(edited.snapshot.snips.first)
      XCTAssertEqual(revised.content, "Two files, revised")
      XCTAssertNotEqual(revised.attachments[0].id, first.id)
      XCTAssertEqual(revised.attachments[1].id, second.id)
      XCTAssertTrue(FileManager.default.fileExists(atPath: firstStoredURL.path))
      _ = try await library.perform(
        .pruneAttachments(retaining: []),
        sortedBy: .chronological
      )
      XCTAssertFalse(FileManager.default.fileExists(atPath: firstStoredURL.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: secondStoredURL.path))

      let reopened = try open(in: directory)
      let snapshot = await reopened.snapshot(sortedBy: .chronological)
      let reopenedSnip = try XCTUnwrap(snapshot.snips.first)
      XCTAssertEqual(reopenedSnip.attachments.map(\.id), revised.attachments.map(\.id))
      let replacementURL = try XCTUnwrap(snapshot.attachmentURLs[reopenedSnip.attachments[0].id])
      XCTAssertEqual(try Data(contentsOf: replacementURL), Data("Replacement".utf8))
      XCTAssertEqual(snapshot.attachmentURLs[second.id], secondStoredURL)
    }
  }

  func testSharedFileIsKeptUntilItsLastReferenceIsRemoved() async throws {
    try await withLibrary { _, library in
      let sourceDirectory = temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: sourceDirectory) }
      let sourceURL = sourceDirectory.appendingPathComponent("shared.txt")
      try Data("Shared".utf8).write(to: sourceURL)

      let firstAdd = try await library.perform(
        .add(
          content: "First reference",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [sourceURL],
          requestID: UUID(),
          now: Date(timeIntervalSince1970: 100)
        ),
        sortedBy: .chronological
      )
      let first = try XCTUnwrap(firstAdd.snapshot.snips.first)
      let attachment = try XCTUnwrap(first.attachments.first)
      let storedURL = try XCTUnwrap(firstAdd.snapshot.attachmentURLs[attachment.id])
      let secondAdd = try await library.perform(
        .add(
          content: "Second reference",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [storedURL],
          requestID: UUID(),
          now: Date(timeIntervalSince1970: 200)
        ),
        sortedBy: .chronological
      )
      let second = try XCTUnwrap(secondAdd.snapshot.snips.first(where: { $0.id != first.id }))
      XCTAssertEqual(second.attachments.first?.id, attachment.id)

      _ = try await library.perform(
        .guarded(
          expectation: SnipLibraryExpectation(expectedSnips: [first]),
          command: .batch([
            .editAttachments(
              snipID: first.id,
              content: first.content,
              edits: [],
              expectedUpdatedAt: first.updatedAt,
              now: Date(timeIntervalSince1970: 300)
            )
          ])
        ),
        sortedBy: .chronological
      )
      XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))
      _ = try await library.perform(
        .pruneAttachments(retaining: []),
        sortedBy: .chronological
      )
      XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))

      _ = try await library.perform(
        .guarded(
          expectation: SnipLibraryExpectation(expectedSnips: [second]),
          command: .batch([
            .editAttachments(
              snipID: second.id,
              content: second.content,
              edits: [],
              expectedUpdatedAt: second.updatedAt,
              now: Date(timeIntervalSince1970: 400)
            )
          ])
        ),
        sortedBy: .chronological
      )
      _ = try await library.perform(
        .pruneAttachments(retaining: []),
        sortedBy: .chronological
      )
      XCTAssertFalse(FileManager.default.fileExists(atPath: storedURL.path))
    }
  }

  func testTransferPreservesListOrderFullSnipFieldsAndAttachmentBytes() async throws {
    try await withLibrary { _, library in
      let work = SnipList(id: UUID(), name: "Work", systemImage: "briefcase.fill", position: 3)
      let later = SnipList(id: UUID(), name: "Later", systemImage: "clock.fill", position: 9)
      let attachmentID = UUID()
      let bytes = Data([0, 1, 2, 3, 255])
      let attachment = SnipAttachment(
        id: attachmentID,
        fileName: "proof.bin",
        relativePath: "\(attachmentID.uuidString)/proof.bin",
        contentType: "application/octet-stream",
        byteCount: Int64(bytes.count)
      )
      let snip = Snip(
        id: UUID(),
        requestID: UUID(),
        createdAt: Date(timeIntervalSince1970: 10),
        updatedAt: Date(timeIntervalSince1970: 20),
        content: "all fields",
        origin: .agent,
        source: SnipSource(
          applicationName: "",
          agentContext: SnipAgentContext(
            sessionTitle: "Agent provenance",
            branchName: "feature/agent-context"
          )
        ),
        listID: work.id,
        isDone: true,
        manualPosition: 42,
        attachments: [attachment]
      )
      let source = SnipLibraryTransferSnapshot(
        revision: 7,
        snips: [snip],
        lists: [.inbox, work, later],
        attachmentData: [attachmentID: bytes]
      )

      let result = try await library.mergeTransferSnapshot(source, transitionID: UUID())
      let copied = try await library.transferSnapshot(revision: 8)

      XCTAssertEqual(result.approvedSnipIDs, [snip.id])
      XCTAssertEqual(copied.lists, source.lists)
      XCTAssertEqual(copied.snips, source.snips)
      XCTAssertEqual(copied.attachmentData, source.attachmentData)
    }
  }

  func testTransferRejectsAttachmentStableIDConflict() async throws {
    try await withLibrary { _, library in
      let attachmentID = UUID()
      let firstAttachment = SnipAttachment(
        id: attachmentID,
        fileName: "first.bin",
        relativePath: "\(attachmentID.uuidString)/first.bin",
        contentType: "application/octet-stream",
        byteCount: 1
      )
      let first = Snip(
        id: UUID(),
        content: "first",
        origin: .share,
        attachments: [firstAttachment]
      )
      _ = try await library.mergeTransferSnapshot(
        SnipLibraryTransferSnapshot(
          revision: 1,
          snips: [first],
          lists: [.inbox],
          attachmentData: [attachmentID: Data([1])]
        ),
        transitionID: UUID()
      )
      var conflictingAttachment = firstAttachment
      conflictingAttachment.fileName = "other.bin"
      let conflict = Snip(
        id: UUID(),
        content: "conflict",
        origin: .share,
        attachments: [conflictingAttachment]
      )

      await assertThrows(.transferConflict(.attachmentIdentity(attachmentID))) {
        _ = try await library.mergeTransferSnapshot(
          SnipLibraryTransferSnapshot(
            revision: 2,
            snips: [conflict],
            lists: [.inbox],
            attachmentData: [attachmentID: Data([2])]
          ),
          transitionID: UUID()
        )
      }
    }
  }
}
