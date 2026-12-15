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
        XCTAssertEqual(merged.capturedAt, original.capturedAt)
        XCTAssertEqual(merged.textEditedAt, Date(timeIntervalSince1970: 2))
        XCTAssertEqual(edited.entries.map(\.text), ["revised", "original"])
        let copied = try XCTUnwrap(edited.entries.last)
        XCTAssertEqual(copied.capturedAt, oldCopy.capturedAt)
        XCTAssertNotEqual(copied.id, original.id)
        XCTAssertFalse(copied.isPinned)

        let data = try JSONEncoder().encode(edited)
        var reloaded = try JSONDecoder().decode(ClipboardHistoryState.self, from: data)
        reloaded.delete(id: copied.id, at: Date(timeIntervalSince1970: 6))
        reloaded.merge(offline)
        XCTAssertEqual(reloaded.entries.map(\.id), [original.id])
        XCTAssertTrue(try XCTUnwrap(reloaded.entries.first).isPinned)
        reloaded.setPinned(false, id: original.id, at: Date(timeIntervalSince1970: 7))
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
        XCTAssertEqual(first.entries.map(\.text), ["second edit", "first edit"])
        let copy = try XCTUnwrap(first.entries.last)
        XCTAssertFalse(copy.isPinned)
        XCTAssertNil(copy.textEditedAt)
        XCTAssertEqual(copy.capturedAt, Date(timeIntervalSince1970: 4))
        first.merge(before)
        XCTAssertEqual(first, second)
        first.clearUnpinned(at: Date(timeIntervalSince1970: 5))
        first.merge(before)
        XCTAssertEqual(first.entries.map(\.text), ["second edit"])
    }

    func testEarlierVersionsDoNotCreateACopyAndAnEditedRecaptureStaysEdited() throws {
        let pin = entry("original", time: 1)
        var a = ClipboardHistoryState(entries: [pin])
        var b = a
        try a.editText(of: pin, to: "revised", at: Date(timeIntervalSince1970: 3))
        b.insert(entry("original", time: 2))
        a.merge(b)
        XCTAssertEqual(a.entries.map(\.text), ["revised"])
        b.insert(entry("original", time: 4))
        a.merge(b)
        let copy = try XCTUnwrap(a.entries.last)
        XCTAssertNotEqual(copy.id, pin.id)
        try a.editText(of: copy, to: "separate", at: Date(timeIntervalSince1970: 5))
        a.merge(b)
        XCTAssertEqual(a.entries.map(\.text), ["revised", "separate"])
        XCTAssertEqual(a.entries.map(\.id), [pin.id, copy.id])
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

    func testSimultaneousCopiesOfTheOriginalKeepTheSameSourceInEitherOrder() throws {
        let left = entry("old", time: 1)
        let right = entry("old", time: 2)
        var state = ClipboardHistoryState(entries: [left, right])
        let pin = try XCTUnwrap(state.entries.first)
        try state.editText(of: pin, to: "new", at: Date(timeIntervalSince1970: 3))
        let edited = try XCTUnwrap(state.entries.first)
        var first = entry("old", id: left.id, time: 4)
        first.sourceApplication = "Notes"
        var second = entry("old", id: right.id, time: 4)
        second.sourceApplication = "Messages"

        let forward = ClipboardHistoryState(entries: [edited, first, second])
        let reverse = ClipboardHistoryState(entries: [edited, second, first])
        XCTAssertEqual(Set(forward.entries.map(\.text)), ["old", "new"])
        XCTAssertEqual(forward, reverse)
    }

    func testLegacyUnpinBeatsTheObservedPinButNotARecaptureOrANewPin() throws {
        // The newer pin is inherited from the noncanonical copy.
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let original = ClipboardHistoryState(entries: [
            entry("old", id: ids[0], time: 1), entry("old", id: ids[1], time: 2)
        ])
        let pin = try XCTUnwrap(original.entries.first)
        XCTAssertEqual(pin.id, ids[0])
        XCTAssertEqual(pin.pinnedAt, Date(timeIntervalSince1970: 2))
        var oldClient = pin
        oldClient.pinnedAt = nil
        oldClient.modifiedAt = Date(timeIntervalSince1970: 3)
        // Before pin withdrawals, only an unpin could advance modifiedAt on unpinned text.
        struct LegacyHistory: Encodable { let entries: [ClipboardEntry] }
        let data = try JSONEncoder().encode(LegacyHistory(entries: [oldClient]))
        let legacy = try JSONDecoder().decode(ClipboardHistoryState.self, from: data)
        var a = original
        var b = legacy
        a.merge(legacy)
        b.merge(original)
        XCTAssertEqual(a, b)
        a.merge(original)
        XCTAssertFalse(try XCTUnwrap(a.entries.first).isPinned)
        b.clearUnpinned(at: Date(timeIntervalSince1970: 4))
        b.merge(original)
        XCTAssertTrue(b.entries.isEmpty)
        a.setPinned(true, id: pin.id, at: Date(timeIntervalSince1970: 5))
        a.merge(legacy)
        XCTAssertTrue(try XCTUnwrap(a.entries.first).isPinned)

        oldClient.capturedAt = oldClient.modifiedAt
        let copied = try JSONEncoder().encode(LegacyHistory(entries: [oldClient]))
        var replay = try JSONDecoder().decode(ClipboardHistoryState.self, from: copied)
        replay.merge(original)
        XCTAssertTrue(try XCTUnwrap(replay.entries.first).isPinned)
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
