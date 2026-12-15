import Foundation
import SnipSnapCore
import XCTest

final class ClipboardHistoryStateTests: XCTestCase {
    func testEditingAPinKeepsItsIdentityWhenAnOlderCopyArrives() throws {
        let early = entry("old", time: 1)
        let late = entry("old", time: 2)
        var state = ClipboardHistoryState(entries: [early, late])
        let original = try XCTUnwrap(state.entries.first)
        let alias = original.id == early.id ? late : early
        let modified = entry("edited", id: original.id, time: 4, duplicates: original.duplicateIDs)
        state.replace(modified)
        let edited = state
        let stale = ClipboardHistoryState(entries: [alias])
        state.merge(stale)
        XCTAssertEqual(state.entries, [modified])
        var other = stale
        other.merge(edited)
        XCTAssertEqual(other, state)
        state.merge(ClipboardHistoryState(entries: [early, late]))
        XCTAssertEqual(state.entries, [modified])

        // A genuine new copy of the old text still creates its own entry.
        let fresh = entry("old", time: 5)
        state.insert(fresh)
        XCTAssertEqual(state.entries, [fresh, modified])
        state.delete(id: alias.id)
        state.merge(edited)
        XCTAssertEqual(state.entries, [fresh])
    }

    func testOverlappingAliasSetsResolveToTheLatestEditInEitherOrder() throws {
        let shared = UUID()
        let left = entry("first edit", time: 3, duplicates: [shared])
        let right = entry("latest edit", time: 4, duplicates: [shared])
        let first = ClipboardHistoryState(entries: [left, right])
        let second = ClipboardHistoryState(entries: [right, left])
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.entries.map(\.text), ["latest edit"])
        let merged = try XCTUnwrap(first.entries.first)
        XCTAssertEqual(Set(merged.duplicateIDs), [left.id, right.id, shared])
        XCTAssertEqual(merged.pinnedAt, right.pinnedAt)
    }

    func testDeletionOfAnOverlappingAliasSurvivesReplayingTheOriginalAfterAnEdit() {
        let shared = UUID()
        let left = entry("earlier edit", time: 3, duplicates: [shared])
        let right = entry("later edit", time: 4, duplicates: [shared])
        var a = ClipboardHistoryState(entries: [left])
        var b = ClipboardHistoryState(entries: [right])
        a.delete(id: right.id)
        let snapshot = a
        a.merge(b)
        b.merge(snapshot)
        XCTAssertEqual(a, b)
        XCTAssertTrue(a.entries.isEmpty)

        let offline = ClipboardHistoryState(entries: [entry("original", id: left.id, time: 1)])
        a.merge(offline)
        XCTAssertTrue(a.entries.isEmpty)
    }

    func testAnOfflineCopyAndPinDoNotUndoAnEditAndAnExplicitUnpinStillWorks() throws {
        var original = entry("original", time: 1)
        original.pinnedAt = nil
        var edited = ClipboardHistoryState(entries: [original])
        var offline = edited
        try edited.editText(of: original, to: "revised", at: Date(timeIntervalSince1970: 2))
        let pinDate = Date(timeIntervalSince1970: 4)
        offline.setPinned(true, id: original.id, at: pinDate)
        let oldCopy = entry("original", time: 5)
        offline.insert(oldCopy)
        let saved = edited
        edited.merge(offline)
        offline.merge(saved)
        XCTAssertEqual(edited, offline)
        let merged = try XCTUnwrap(edited.entries.first)
        XCTAssertEqual(merged.text, "revised")
        XCTAssertEqual(merged.pinnedAt, pinDate)
        XCTAssertEqual(merged.capturedAt, oldCopy.capturedAt)
        XCTAssertEqual(merged.textEditedAt, Date(timeIntervalSince1970: 2))

        let data = try JSONEncoder().encode(edited)
        var reloaded = try JSONDecoder().decode(ClipboardHistoryState.self, from: data)
        reloaded.setPinned(false, id: original.id, at: Date(timeIntervalSince1970: 6))
        reloaded.merge(offline)
        XCTAssertEqual(reloaded.entries.map(\.text), ["revised"])
        XCTAssertFalse(try XCTUnwrap(reloaded.entries.first).isPinned)
    }

    func testLatestExplicitEditWinsEvenWhenOlderTextWasCopiedMoreRecently() throws {
        let original = entry("before", time: 1)
        var first = ClipboardHistoryState(entries: [original])
        var second = first
        try first.editText(of: original, to: "first edit", at: Date(timeIntervalSince1970: 2))
        try second.editText(of: original, to: "second edit", at: Date(timeIntervalSince1970: 3))
        first.insert(entry("first edit", time: 4))
        let before = first
        first.merge(second)
        second.merge(before)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.entries.map(\.text), ["second edit"])
    }

    func testSimultaneousPinsAndEditsConvergeRegardlessOfReplayOrder() throws {
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let original = entry("text", id: ids[0], time: 1)
        let alias = entry("text", id: ids[1], time: 2)
        var first = ClipboardHistoryState(entries: [original, alias])
        var second = ClipboardHistoryState(entries: [entry("text", id: ids[0], time: 2)])
        let date = Date(timeIntervalSince1970: 3)
        try first.editText(of: original, to: "first", at: date)
        try second.editText(of: original, to: "second", at: date)
        let snapshot = first
        first.merge(second)
        second.merge(snapshot)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.entries.count, 1)
        XCTAssertTrue(try XCTUnwrap(first.entries.first).isPinned)
        second.merge(snapshot)
        XCTAssertEqual(first, second)
    }

    func testUneditedLegacyPayloadDecodesAndMultipleTextItemsCanMerge() throws {
        var text = entry("first", time: 1)
        text.items.append(ClipboardEntry.textPayload("second"))
        text.plainText = "first\nsecond"
        XCTAssertTrue(text.containsOnlyText)
        XCTAssertFalse(text.canEditClipboardText)
        let bytes = try JSONEncoder().encode(text)
        XCTAssertNil(bytes.range(of: Data("textEditedAt".utf8)))
        XCTAssertEqual(try JSONDecoder().decode(ClipboardEntry.self, from: bytes), text)
    }

    private func entry(_ text: String, id: UUID = UUID(), time: TimeInterval, duplicates: [UUID] = []) -> ClipboardEntry {
        let date = Date(timeIntervalSince1970: time)
        return ClipboardEntry(id: id, capturedAt: date, items: [.init(representations: [
            .init(type: "public.utf8-plain-text", data: Data(text.utf8))
        ])], pinnedAt: date, duplicateIDs: duplicates)
    }
}
