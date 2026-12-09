import Foundation
import SnipSnapCore
import XCTest

@testable import SnipSnapPersistence

final class SnipLibraryBehaviorTests: XCTestCase {
  func testMovingAListPersistsItsOrderAndPreservesItsSnips() async throws {
    try await withLibrary { directory, library in
      for name in ["Work", "Travel", "Reading"] {
        _ = try await library.perform(
          .createList(name: name, systemImage: "list.bullet"), sortedBy: .manual)
      }
      let initial = try await library.checkedSnapshot(sortedBy: .manual)
      let work = try XCTUnwrap(initial.lists.first { $0.name == "Work" })
      let reading = try XCTUnwrap(initial.lists.first { $0.name == "Reading" })
      _ = try await library.perform(
        .add(content: "Keep this note", origin: .quickEntry, source: nil, listID: reading.id,
             attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
      let moved = try await library.perform(.moveList(id: reading.id, before: work.id), sortedBy: .manual)
      for unchanged in initial.lists where unchanged.id != reading.id {
        XCTAssertEqual(moved.snapshot.lists.first { $0.id == unchanged.id }, unchanged)
      }
      let reopened = try open(in: directory)
      let snapshot = try await reopened.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(snapshot.lists.map(\.name), ["Inbox", "Reading", "Work", "Travel"])
      XCTAssertEqual(snapshot.snips.first?.listID, reading.id)
      _ = try await reopened.perform(.moveList(id: reading.id, before: nil), sortedBy: .manual)
      let reopenedAgain = try open(in: directory)
      let movedToEnd = try await reopenedAgain.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(movedToEnd.lists.map(\.name), ["Inbox", "Work", "Travel", "Reading"])
    }
  }

  func testMovingListsRejectsMissingDestinationsAndKeepsInboxFixed() async throws {
    try await withLibrary { _, library in
      _ = try await library.perform(.createList(name: "Work", systemImage: "list.bullet"), sortedBy: .manual)
      let initial = try await library.checkedSnapshot(sortedBy: .manual)
      let work = try XCTUnwrap(initial.lists.first { $0.name == "Work" })
      let commands: [SnipLibraryCommand] = [
        .moveList(id: SnipList.inboxID, before: nil),
        .moveList(id: work.id, before: SnipList.inboxID),
        .moveList(id: work.id, before: UUID()),
        .moveList(id: UUID(), before: work.id),
      ]
      for command in commands {
        do {
          _ = try await library.perform(command, sortedBy: .manual)
          XCTFail("Invalid moves must fail without changing the library")
        } catch {
          XCTAssertEqual(error as? SnipLibraryError, .invalidList)
        }
        let unchanged = try await library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(unchanged, initial)
      }
      _ = try await library.perform(.moveList(id: work.id, before: work.id), sortedBy: .manual)
      let unchanged = try await library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(unchanged, initial)
    }
  }

  func testListColorsSurviveEditsAndReopen() async throws {
    try await withLibrary { directory, library in
      let created = try await library.perform(
        .createList(name: "Work", systemImage: "briefcase", color: .blue), sortedBy: .manual)
      guard case .listCreated(let list) = created.outcome else { return XCTFail("Expected list") }
      XCTAssertEqual(list.color, .blue)
      _ = try await library.perform(
        .updateList(id: list.id, name: "Projects", systemImage: "folder"), sortedBy: .manual)
      let renamed = await library.snapshot(sortedBy: .manual)
      XCTAssertEqual(renamed.lists.first { $0.id == list.id }?.color, .blue)
      _ = try await library.perform(
        .updateList(id: list.id, name: "Projects", systemImage: "folder", color: .set(.pink)),
        sortedBy: .manual)
      let reopened = try open(in: directory)
      let snapshot = await reopened.snapshot(sortedBy: .manual)
      XCTAssertEqual(snapshot.lists.first { $0.id == list.id }?.color, .pink)
      XCTAssertEqual(snapshot.lists.first { $0.id == SnipList.inboxID }?.color, nil)
      _ = try await reopened.perform(
        .updateList(id: list.id, name: "Projects", systemImage: "folder", color: .set(nil)), sortedBy: .manual)
      let clearedLibrary = try open(in: directory)
      let cleared = await clearedLibrary.snapshot(sortedBy: .manual)
      XCTAssertNil(cleared.lists.first { $0.id == list.id }?.color)
    }
  }

  func testListJSONStoresPresetIDAndOldOrUnknownColorsDefaultToNeutral() throws {
    let list = SnipList(id: UUID(), name: "Work", systemImage: "folder", color: .red, position: 1)
    let encoded = try JSONEncoder().encode(list)
    XCTAssertEqual(try JSONDecoder().decode(SnipList.self, from: encoded).color, .red)
    var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy.removeValue(forKey: "colorPreset")
    legacy["color"] = ["light": "#123456", "dark": "#ABCDEF"]
    let old = try JSONDecoder().decode(SnipList.self, from: JSONSerialization.data(withJSONObject: legacy))
    XCTAssertNil(old.color)
    legacy["colorPreset"] = "future-color"
    let unknown = try JSONDecoder().decode(
      SnipList.self, from: JSONSerialization.data(withJSONObject: legacy))
    XCTAssertNil(unknown.color)
  }

  func testListAddOrderingAndDuplicateRulesSurviveReopen() async throws {
    try await withLibrary { directory, library in
      let work = try await createList(named: " Work ", in: library)
      await assertThrows(.duplicateList) {
        _ = try await library.perform(
          .createList(name: "work", systemImage: "briefcase"),
          sortedBy: .chronological
        )
      }

      let firstRequest = UUID()
      let first = try await add(
        "First",
        requestID: firstRequest,
        at: 100,
        to: work.id,
        in: library
      )
      let second = try await add(
        "Second",
        requestID: UUID(),
        at: 200,
        to: work.id,
        in: library
      )
      let duplicate = try await library.perform(
        .add(
          content: "Ignored retry",
          origin: .quickEntry,
          source: nil,
          listID: work.id,
          attachmentURLs: [],
          requestID: firstRequest,
          now: Date(timeIntervalSince1970: 300)
        ),
        sortedBy: .chronological
      )
      XCTAssertEqual(duplicate.outcome, .add(.duplicate))
      XCTAssertEqual(duplicate.snapshot.snips.map(\.id), [second.id, first.id])

      let reopened = try open(in: directory)
      let reopenedSnapshot = await reopened.snapshot(sortedBy: .chronological)
      XCTAssertEqual(reopenedSnapshot.lists.map(\.name), ["Inbox", "Work"])
      XCTAssertEqual(reopenedSnapshot.snips.map(\.content), ["Second", "First"])

      let reopenedRetry = try await reopened.perform(
        .add(
          content: "Still ignored",
          origin: .quickEntry,
          source: nil,
          listID: work.id,
          attachmentURLs: [],
          requestID: firstRequest,
          now: Date(timeIntervalSince1970: 400)
        ),
        sortedBy: .chronological
      )
      XCTAssertEqual(reopenedRetry.outcome, .add(.duplicate))
      XCTAssertEqual(reopenedRetry.snapshot.snips.count, 2)
    }
  }

  func testSyncOrderKeysPersistAndDesiredListNamesAreNormalized() async throws {
    try await withLibrary { directory, library in
      let list = try await createList(named: "Résumé", in: library)
      await assertThrows(.duplicateList) {
        _ = try await library.perform(
          .createList(name: "  resume  ", systemImage: "doc"),
          sortedBy: .manual
        )
      }
      let first = try await add("First", requestID: UUID(), at: 10, to: list.id, in: library)
      let second = try await add("Second", requestID: UUID(), at: 20, to: list.id, in: library)
      _ = try await library.perform(
        .place(ids: [first.id], in: list.id, before: second.id, basedOn: .manual),
        sortedBy: .manual
      )
      let beforeReopen = await library.snapshot(sortedBy: .manual)
      let keys = beforeReopen.snips.map(\.manualSortKey)
      XCTAssertEqual(Set(keys).count, 2)
      XCTAssertTrue(keys.contains { $0.data.count != 10 })

      let reopened = try open(in: directory)
      let afterReopen = await reopened.snapshot(sortedBy: .manual)
      XCTAssertEqual(afterReopen.snips.map(\.id), beforeReopen.snips.map(\.id))
      XCTAssertEqual(afterReopen.snips.map(\.manualSortKey), keys)
      XCTAssertEqual(afterReopen.lists.first { $0.id == list.id }?.desiredName, "Résumé")
    }
  }

  func testEditMergeListDeletionAndManualOrderingSurviveReopen() async throws {
    try await withLibrary { directory, library in
      let work = try await createList(named: "Work", in: library)
      let first = try await add("First", requestID: UUID(), at: 100, to: work.id, in: library)
      let second = try await add("Second", requestID: UUID(), at: 200, to: work.id, in: library)
      let staleDate = first.updatedAt.addingTimeInterval(-1)
      await assertThrows(.snipChanged) {
        _ = try await library.perform(
          .update(
            id: first.id,
            content: "Stale",
            attachmentURLs: nil,
            expectedUpdatedAt: staleDate,
            now: Date(timeIntervalSince1970: 300)
          ),
          sortedBy: .manual
        )
      }

      _ = try await library.perform(
        .place(ids: [first.id], in: work.id, before: second.id, basedOn: .manual),
        sortedBy: .manual
      )
      let merged = try await library.perform(
        .merge(ids: [first.id, second.id], now: Date(timeIntervalSince1970: 400)),
        sortedBy: .manual
      )
      guard case .merged(let mergedSnip) = merged.outcome else {
        return XCTFail("Expected merged snip")
      }
      XCTAssertTrue(mergedSnip.content.contains("First"))
      XCTAssertTrue(mergedSnip.content.contains("Second"))

      _ = try await library.perform(.deleteList(id: work.id), sortedBy: .manual)
      let reopened = try open(in: directory)
      let snapshot = await reopened.snapshot(sortedBy: .manual)
      XCTAssertEqual(snapshot.lists, [.inbox])
      XCTAssertEqual(snapshot.snips.map(\.listID), [SnipList.inboxID])
      XCTAssertEqual(snapshot.snips.map(\.id), [mergedSnip.id])
    }
  }

  func testDoneStateManualOrderAndListMovesSurviveReopen() async throws {
    try await withLibrary { directory, library in
      let work = try await createList(named: "Work", in: library)
      let first = try await add("First", requestID: UUID(), at: 100, to: SnipList.inboxID, in: library)
      let second = try await add("Second", requestID: UUID(), at: 200, to: SnipList.inboxID, in: library)
      let third = try await add("Third", requestID: UUID(), at: 300, to: SnipList.inboxID, in: library)

      _ = try await library.perform(
        .setDone(ids: [second.id], done: true),
        sortedBy: .manual
      )
      _ = try await library.perform(
        .place(ids: [third.id, first.id], in: work.id, before: nil, basedOn: .manual),
        sortedBy: .manual
      )

      let reopened = try open(in: directory)
      let snapshot = await reopened.snapshot(sortedBy: .manual)
      XCTAssertEqual(
        snapshot.snips.filter { $0.listID == work.id }.map(\.id),
        [third.id, first.id])
      XCTAssertEqual(snapshot.snips.first(where: { $0.id == second.id })?.isDone, true)
      XCTAssertEqual(snapshot.snips.first(where: { $0.id == second.id })?.listID, SnipList.inboxID)
    }
  }

  func testGuardedInverseRejectsChangedRecordsAndKeepsUnrelatedWrites() async throws {
    try await withLibrary { _, library in
      let first = try await add("First", requestID: UUID(), at: 100, to: SnipList.inboxID, in: library)
      let unrelated = try await add("Unrelated", requestID: UUID(), at: 200, to: SnipList.inboxID, in: library)
      let doneUpdate = try await library.perform(
        .setDone(ids: [first.id], done: true),
        sortedBy: .manual
      )
      let expectedDone = try XCTUnwrap(doneUpdate.snapshot.snips.first(where: { $0.id == first.id }))

      _ = try await library.perform(
        .update(
          id: first.id,
          content: "Changed later",
          attachmentURLs: nil,
          expectedUpdatedAt: expectedDone.updatedAt,
          now: Date(timeIntervalSince1970: 300)
        ),
        sortedBy: .manual
      )

      await assertThrows(.snipChanged) {
        _ = try await library.perform(
          .guarded(
            expectation: SnipLibraryExpectation(expectedSnips: [expectedDone]),
            command: .setDone(ids: [first.id], done: first.isDone)
          ),
          sortedBy: .manual
        )
      }

      let snapshot = await library.snapshot(sortedBy: .manual)
      XCTAssertEqual(snapshot.snips.first(where: { $0.id == first.id })?.content, "Changed later")
      XCTAssertEqual(snapshot.snips.first(where: { $0.id == unrelated.id })?.content, "Unrelated")
      XCTAssertEqual(snapshot.snips.count, 2)
    }
  }

  func testGuardedListDeletionRejectsNewListMembers() async throws {
    try await withLibrary { _, library in
      let work = try await createList(named: "Work", in: library)
      let added = try await add(
        "Added elsewhere",
        requestID: UUID(),
        at: 100,
        to: work.id,
        in: library
      )

      await assertThrows(.snipChanged) {
        _ = try await library.perform(
          .guarded(
            expectation: SnipLibraryExpectation(
              expectedListMemberships: [work.id: []]
            ),
            command: .deleteList(id: work.id)
          ),
          sortedBy: .manual
        )
      }

      let snapshot = await library.snapshot(sortedBy: .manual)
      XCTAssertTrue(snapshot.lists.contains(where: { $0.id == work.id }))
      XCTAssertEqual(snapshot.snips.first(where: { $0.id == added.id })?.listID, work.id)
    }
  }

  func testGuardedRestoreRejectsADeletedDestinationList() async throws {
    try await withLibrary { _, library in
      let work = try await createList(named: "Work", in: library)
      let removed = try await add("Removed", requestID: UUID(), at: 100, to: work.id, in: library)
      _ = try await library.perform(.delete(ids: [removed.id]), sortedBy: .manual)
      _ = try await library.perform(.deleteList(id: work.id), sortedBy: .manual)

      await assertThrows(.snipChanged) {
        _ = try await library.perform(
          .guarded(
            expectation: SnipLibraryExpectation(requiredListIDs: [work.id]),
            command: .restore(snips: [removed])
          ),
          sortedBy: .manual
        )
      }

      let snapshot = await library.snapshot(sortedBy: .manual)
      XCTAssertFalse(snapshot.snips.contains(where: { $0.id == removed.id }))
    }
  }

  func testRestoreRejectsSnipsWhoseListDoesNotExist() async throws {
    try await withLibrary { _, library in
      let orphan = Snip(
        content: "Orphan",
        origin: .quickEntry,
        listID: UUID()
      )

      await assertThrows(.invalidList) {
        _ = try await library.perform(.restore(snips: [orphan]), sortedBy: .manual)
      }

      let snapshot = await library.snapshot(sortedBy: .manual)
      XCTAssertTrue(snapshot.snips.isEmpty)
    }
  }

  func testRestoreRetriesIgnoreListIDsOnRecordsThatAlreadyExist() async throws {
    try await withLibrary { _, library in
      let existing = try await add(
        "Existing",
        requestID: UUID(),
        at: 100,
        to: SnipList.inboxID,
        in: library
      )
      let ignoredRetry = Snip(
        id: existing.id,
        requestID: existing.requestID,
        createdAt: existing.createdAt,
        content: "Ignored retry",
        origin: existing.origin,
        listID: UUID()
      )

      _ = try await library.perform(.restore(snips: [ignoredRetry]), sortedBy: .manual)

      let snapshot = await library.snapshot(sortedBy: .manual)
      XCTAssertEqual(snapshot.snips, [existing])
    }
  }

  func testUnavailableLibraryRejectsWrites() async throws {
    let directory = temporaryDirectory()
    let library = SwiftDataSnipLibrary.unavailable(
      storeURL: directory.appendingPathComponent("unavailable.store")
    )
    await assertThrows(.storeUnavailable) {
      _ = try await library.perform(
        .add(
          content: "Must not appear",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [],
          requestID: UUID(),
          now: Date(timeIntervalSince1970: 100)
        ),
        sortedBy: .chronological
      )
    }
    let snapshot = await library.snapshot(sortedBy: .chronological)
    XCTAssertTrue(snapshot.snips.isEmpty)
  }

  func testRemainingCommandRulesSurviveReopen() async throws {
    try await withLibrary { directory, library in
      let work = try await createList(named: "Work", in: library)
      let later = try await createList(named: "Later", in: library)
      let first = try await add("First", requestID: UUID(), at: 100, to: work.id, in: library)
      let second = try await add("Second", requestID: UUID(), at: 200, to: work.id, in: library)

      _ = try await library.perform(
        .updateList(id: work.id, name: "Focus", systemImage: "scope"),
        sortedBy: .manual
      )
      let editedAt = Date(timeIntervalSince1970: 300)
      _ = try await library.perform(
        .update(
          id: first.id,
          content: "Edited",
          attachmentURLs: nil,
          expectedUpdatedAt: first.updatedAt,
          now: editedAt
        ),
        sortedBy: .manual
      )
      _ = try await library.perform(
        .setDone(ids: [first.id, second.id], done: true),
        sortedBy: .manual
      )
      _ = try await library.perform(.setDone(ids: [second.id], done: false), sortedBy: .manual)
      _ = try await library.perform(
        .moveChronologically(ids: [first.id, second.id], to: later.id),
        sortedBy: .manual
      )
      _ = try await library.perform(
        .delete(ids: [second.id]),
        sortedBy: .manual
      )
      _ = try await library.perform(.restore(snips: [second]), sortedBy: .manual)

      let replacement = Snip(
        id: UUID(),
        requestID: UUID(),
        createdAt: Date(timeIntervalSince1970: 400),
        content: "Replacement",
        origin: .quickEntry,
        listID: later.id
      )
      let beforeReplacement = await library.snapshot(sortedBy: .manual)
      _ = try await library.perform(
        .delete(ids: Set(beforeReplacement.snips.map(\.id))),
        sortedBy: .manual
      )
      _ = try await library.perform(.restore(snips: [replacement]), sortedBy: .manual)

      let reopened = try open(in: directory)
      let snapshot = await reopened.snapshot(sortedBy: .manual)
      XCTAssertEqual(snapshot.lists.map(\.name), ["Inbox", "Focus", "Later"])
      XCTAssertEqual(snapshot.snips, [replacement])
    }
  }

  func testEmptyMovesAreNoOpsBeforeListValidation() async throws {
    try await withLibrary { _, library in
      let missingList = UUID()
      _ = try await library.perform(
        .moveChronologically(ids: [], to: missingList),
        sortedBy: .manual
      )
      _ = try await library.perform(
        .place(ids: [], in: missingList, before: nil, basedOn: .manual),
        sortedBy: .manual
      )
      let snapshot = await library.snapshot(sortedBy: .manual)
      XCTAssertEqual(snapshot.lists, [.inbox])
      XCTAssertTrue(snapshot.snips.isEmpty)
    }
  }

  func testRestoreRejectsMalformedSnipsWithoutTrapping() async throws {
    try await withLibrary { _, library in
      let original = try await add(
        "Original",
        requestID: UUID(),
        at: 100,
        to: SnipList.inboxID,
        in: library
      )
      let duplicateID = UUID()
      let duplicateSnips = [
        Snip(
          id: duplicateID,
          requestID: UUID(),
          createdAt: Date(timeIntervalSince1970: 200),
          content: "First duplicate",
          origin: .quickEntry
        ),
        Snip(
          id: duplicateID,
          requestID: UUID(),
          createdAt: Date(timeIntervalSince1970: 300),
          content: "Second duplicate",
          origin: .quickEntry
        ),
      ]
      await assertThrows(.invalidStore) {
        _ = try await library.perform(.restore(snips: duplicateSnips), sortedBy: .chronological)
      }

      let sharedAttachment = SnipAttachment(
        id: UUID(),
        fileName: "shared.txt",
        relativePath: "shared/shared.txt",
        contentType: "text/plain",
        byteCount: 6
      )
      let repeatedAttachment = Snip(
        requestID: UUID(),
        createdAt: Date(timeIntervalSince1970: 400),
        content: "Repeated attachment",
        origin: .quickEntry,
        attachments: [sharedAttachment, sharedAttachment]
      )
      await assertThrows(.invalidStore) {
        _ = try await library.perform(
          .restore(snips: [repeatedAttachment]),
          sortedBy: .chronological
        )
      }

      let sharedSnips = [
        Snip(
          requestID: UUID(),
          createdAt: Date(timeIntervalSince1970: 500),
          content: "Shares attachment one",
          origin: .quickEntry,
          attachments: [sharedAttachment]
        ),
        Snip(
          requestID: UUID(),
          createdAt: Date(timeIntervalSince1970: 600),
          content: "Shares attachment two",
          origin: .quickEntry,
          attachments: [sharedAttachment]
        ),
      ]
      let restored = try await library.perform(
        .restore(snips: sharedSnips),
        sortedBy: .chronological
      )
      XCTAssertEqual(restored.snapshot.snips.count, 3)
      XCTAssertEqual(
        restored.snapshot.snips.filter { $0.id != original.id }
          .flatMap(\.attachments).map(\.id),
        [sharedAttachment.id, sharedAttachment.id])
    }
  }

  func testDeletedRequestIDsAreRememberedAcrossReopen() async throws {
    try await withLibrary { directory, library in
      let requestID = UUID()
      let added = try await add(
        "One durable request",
        requestID: requestID,
        at: 100,
        to: SnipList.inboxID,
        in: library
      )
      _ = try await library.perform(.delete(ids: [added.id]), sortedBy: .chronological)

      let reopened = try open(in: directory)
      let retry = try await reopened.perform(
        .add(
          content: "Relaunch retry",
          origin: .quickEntry,
          source: nil,
          listID: SnipList.inboxID,
          attachmentURLs: [],
          requestID: requestID,
          now: Date(timeIntervalSince1970: 200)
        ),
        sortedBy: .chronological
      )
      XCTAssertEqual(retry.outcome, .add(.duplicate))
      XCTAssertTrue(retry.snapshot.snips.isEmpty)
    }
  }

  func testSelectionKeepsItsWhitespaceWhileQuickEntryIsTrimmed() async throws {
    try await withLibrary { directory, library in
      _ = try await add("  selected line\n", at: 100, origin: .selection, in: library)
      _ = try await add("  quick thought\n", at: 200, in: library)
      let snapshot = try await open(in: directory).checkedSnapshot(sortedBy: .chronological)
      XCTAssertEqual(snapshot.snips.map(\.content), ["quick thought", "  selected line\n"])
    }
  }

  func testBlankEntryIsRejectedAsEmptyContent() async throws {
    try await withLibrary { _, library in
      await assertThrows(.emptyContent) {
        _ = try await self.add("  \n ", at: 100, in: library)
      }
      let snapshot = try await library.checkedSnapshot(sortedBy: .chronological)
      XCTAssertTrue(snapshot.snips.isEmpty)
    }
  }

  func testMergeReplacesSnipsWithOldestFirstContentAndSourceContext() async throws {
    try await withLibrary { directory, library in
      let first = try await add("First thought", at: 100, in: library)
      let second = try await add(
        "Second snippet", at: 200, origin: .selection,
        source: SnipSource(applicationName: "Safari", windowTitle: "Docs", url: "https://example.com/docs"),
        in: library)
      let update = try await library.perform(
        .merge(ids: [second.id, first.id], now: Date(timeIntervalSince1970: 300)), sortedBy: .manual)
      guard case .merged(let merged) = update.outcome else { return XCTFail("Expected merged snip") }
      XCTAssertEqual(
        merged.content,
        "First thought\n\n---\n\nSecond snippet\nSource: Safari — Docs\nURL: https://example.com/docs"
      )
      let reopened = try await open(in: directory).checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(reopened.snips, [merged])
    }
  }

  func testMergeListsAttachmentsNewestSnipFirstAndKeepsTheirFiles() async throws {
    try await withLibrary { directory, library in
      let firstSource = directory.appendingPathComponent("first.md")
      let secondSource = directory.appendingPathComponent("second.md")
      try Data("First".utf8).write(to: firstSource)
      try Data("Second".utf8).write(to: secondSource)
      let first = try await add("First snip", at: 100, attachmentURLs: [firstSource], in: library)
      let second = try await add("Second snip", at: 200, attachmentURLs: [secondSource], in: library)

      let update = try await library.perform(
        .merge(ids: [first.id, second.id], now: Date(timeIntervalSince1970: 300)), sortedBy: .manual)
      guard case .merged(let merged) = update.outcome else { return XCTFail("Expected merged snip") }

      XCTAssertEqual(merged.attachments.map(\.id), second.attachments.map(\.id) + first.attachments.map(\.id))
      _ = try await library.perform(.pruneAttachments(retaining: []), sortedBy: .manual)
      let reopened = try await open(in: directory).checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(
        try merged.attachments.map { try Data(contentsOf: XCTUnwrap(reopened.attachmentURLs[$0.id])) },
        [Data("Second".utf8), Data("First".utf8)]
      )
    }
  }

  func testMergeKeepsTheHighestSelectedManualPlace() async throws {
    // Manual order matches creation order: the merge takes the top selected place.
    try await withLibrary { _, library in
      let first = try await add("First", at: 100, in: library)
      let middle = try await add("Middle", at: 200, in: library)
      let last = try await add("Last", at: 300, in: library)
      _ = try await library.perform(
        .place(ids: [first.id, middle.id, last.id], in: SnipList.inboxID, before: nil, basedOn: .manual),
        sortedBy: .manual)
      let update = try await library.perform(
        .merge(ids: [first.id, last.id], now: Date(timeIntervalSince1970: 400)), sortedBy: .manual)
      guard case .merged(let merged) = update.outcome else { return XCTFail("Expected merged snip") }
      XCTAssertEqual(update.snapshot.snips.map(\.id), [merged.id, middle.id])
    }
    // Manual order differs from creation order: the saved manual place still wins.
    try await withLibrary { _, library in
      let old = try await add("Old", at: 100, in: library)
      let middle = try await add("Middle", at: 200, in: library)
      let new = try await add("New", at: 300, in: library)
      _ = try await library.perform(
        .place(ids: [old.id, new.id, middle.id], in: SnipList.inboxID, before: nil, basedOn: .manual),
        sortedBy: .manual)
      let update = try await library.perform(
        .merge(ids: [new.id, middle.id], now: Date(timeIntervalSince1970: 400)), sortedBy: .manual)
      guard case .merged(let merged) = update.outcome else { return XCTFail("Expected merged snip") }
      XCTAssertEqual(update.snapshot.snips.map(\.id), [old.id, merged.id])
    }
  }

  func testDeletedSnipRestoresWithIdentityAndStateAcrossReopen() async throws {
    try await withLibrary { directory, library in
      let work = try await createList(named: "Work", in: library)
      let added = try await add(
        "Recover me", at: 100, to: work.id, origin: .selection,
        source: SnipSource(applicationName: "Safari", windowTitle: "Docs"), in: library)
      let done = try await library.perform(.setDone(ids: [added.id], done: true), sortedBy: .manual)
      let snip = try XCTUnwrap(done.snapshot.snips.first { $0.id == added.id })
      XCTAssertTrue(snip.isDone)

      let deleted = try await library.perform(.delete(ids: [snip.id]), sortedBy: .manual)
      XCTAssertTrue(deleted.snapshot.snips.isEmpty)
      _ = try await library.perform(.restore(snips: [snip]), sortedBy: .manual)

      let reopened = try await open(in: directory).checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(reopened.snips, [snip])
    }
  }

  func testSnipMoveToAMissingListFailsAndListRenameKeepsMembership() async throws {
    try await withLibrary { directory, library in
      let review = try await createList(named: "Review", in: library)
      let snip = try await add("Keep linked", at: 100, to: review.id, in: library)
      _ = try await library.perform(
        .updateList(id: review.id, name: "Agents", systemImage: "terminal"), sortedBy: .manual)

      let renamed = try await library.checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(renamed.snips.map(\.listID), [review.id])
      await assertThrows(.invalidList) {
        _ = try await library.perform(.moveChronologically(ids: [snip.id], to: UUID()), sortedBy: .manual)
      }
      let reopened = try await open(in: directory).checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(reopened, renamed)
      XCTAssertEqual(reopened.lists.map(\.name), ["Inbox", "Agents"])
    }
  }

  func testPlacingABatchBeforeASnipInAnotherListPersistsTheExactOrder() async throws {
    try await withLibrary { directory, library in
      let first = try await add("First", at: 100, in: library)
      let second = try await add("Second", at: 200, in: library)
      let target = try await add("Target", at: 300, in: library)
      let review = try await createList(named: "Review", in: library)
      _ = try await library.perform(.moveChronologically(ids: [target.id], to: review.id), sortedBy: .manual)

      _ = try await library.perform(
        .place(ids: [first.id, second.id], in: review.id, before: target.id, basedOn: .manual),
        sortedBy: .manual)

      let reopened = try await open(in: directory).checkedSnapshot(sortedBy: .manual)
      XCTAssertEqual(reopened.snips.filter { $0.listID == review.id }.map(\.id), [first.id, second.id, target.id])
    }
  }

  func testChronologicalMoveKeepsTheEditTokenAndPutsTheBatchAtTheManualTopInCallOrder() async throws {
    try await withLibrary { _, library in
      let review = try await createList(named: "Review", in: library)
      let existing = try await add("Existing", at: 100, in: library)
      _ = try await library.perform(.moveChronologically(ids: [existing.id], to: review.id), sortedBy: .manual)
      let first = try await add("First", at: 200, in: library)
      let second = try await add("Second", at: 300, in: library)

      let moved = try await library.perform(
        .moveChronologically(ids: [first.id, second.id], to: review.id), sortedBy: .manual)

      let manual = moved.snapshot.snips.filter { $0.listID == review.id }
      XCTAssertEqual(manual.map(\.id), [first.id, second.id, existing.id])
      XCTAssertEqual(manual.map(\.updatedAt), [first.updatedAt, second.updatedAt, existing.updatedAt])
    }
  }

  // `@nonobjc`: as an internal async XCTestCase method, emit-module rejects the non-escaping closure.
  @nonobjc func withLibrary(
    _ body: (URL, SwiftDataSnipLibrary) async throws -> Void
  ) async throws {
    let directory = temporaryDirectory()
    try await body(directory, open(in: directory))
  }

  func open(in directory: URL) throws -> SwiftDataSnipLibrary {
    try SwiftDataSnipLibrary(storeURL: directory.appendingPathComponent("snips.store"))
  }

  /// A fresh temporary folder, removed when the test ends.
  func temporaryDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("SnipLibraryBehaviorTests-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    return directory
  }

  private func createList(named name: String, in library: any SnipLibrary) async throws -> SnipList
  {
    let update = try await library.perform(
      .createList(name: name, systemImage: "briefcase"),
      sortedBy: .chronological
    )
    guard case .listCreated(let list) = update.outcome else {
      throw TestFailure.unexpectedOutcome
    }
    return list
  }

  func add(
    _ content: String,
    requestID: UUID = UUID(),
    at timestamp: TimeInterval,
    to listID: UUID = SnipList.inboxID,
    origin: SnipOrigin = .quickEntry,
    source: SnipSource? = nil,
    attachmentURLs: [URL] = [],
    in library: any SnipLibrary
  ) async throws -> Snip {
    let update = try await library.perform(
      .add(
        content: content,
        origin: origin,
        source: source,
        listID: listID,
        attachmentURLs: attachmentURLs,
        requestID: requestID,
        now: Date(timeIntervalSince1970: timestamp)
      ),
      sortedBy: .chronological
    )
    guard case .add(.added(let id)) = update.outcome,
      let snip = update.snapshot.snips.first(where: { $0.id == id })
    else {
      throw TestFailure.unexpectedOutcome
    }
    return snip
  }

  // `@nonobjc`: as an internal async XCTestCase method, emit-module rejects the non-escaping closure.
  @nonobjc func assertThrows(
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

  private enum TestFailure: Error {
    case unexpectedOutcome
  }
}
