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

    private func entry(_ text: String, id: UUID = UUID(), time: TimeInterval, duplicates: [UUID] = []) -> ClipboardEntry {
        let date = Date(timeIntervalSince1970: time)
        return ClipboardEntry(id: id, capturedAt: date, items: [.init(representations: [
            .init(type: "public.utf8-plain-text", data: Data(text.utf8))
        ])], pinnedAt: date, duplicateIDs: duplicates)
    }
}
