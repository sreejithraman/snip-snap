import Foundation
import SwiftData
import XCTest
@testable import SnipSnapCore
@testable import SnipSnapPersistence

final class SnipDoneDateTests: XCTestCase {
  private func run(_ command: SnipLibraryCommand, on state: inout SnipLibraryState) throws {
    _ = try state.perform(command, prepareAttachments: { _, _ in [] }, pruneAttachments: { _, _ in })
  }

  func testMarkingDoneRecordsTheTimeAndNotDoneOrPinningClearsIt() throws {
    let snip = Snip(content: "Task", origin: .quickEntry)
    var state = SnipLibraryState(snips: [snip], lists: [.inbox], seenRequestIDs: [])
    let before = Date()
    try run(.setDone(ids: [snip.id], done: true), on: &state)
    let doneAt = try XCTUnwrap(state.snips[0].doneAt)
    XCTAssertGreaterThanOrEqual(doneAt, before)
    XCTAssertEqual(state.snips[0].completedAt, doneAt)

    try run(.setDone(ids: [snip.id], done: true), on: &state)
    XCTAssertEqual(state.snips[0].doneAt, doneAt, "Marking an already Done snip keeps its first Done time")

    try run(.setDone(ids: [snip.id], done: false), on: &state)
    XCTAssertNil(state.snips[0].doneAt)
    XCTAssertNil(state.snips[0].completedAt)

    try run(.setDone(ids: [snip.id], done: true), on: &state)
    try run(.setPinned(ids: [snip.id], pinned: true), on: &state)
    XCTAssertFalse(state.snips[0].isDone)
    XCTAssertNil(state.snips[0].doneAt)
  }

  func testLegacyDoneSnipFallsBackToUpdatedAt() throws {
    let updatedAt = Date(timeIntervalSince1970: 500)
    let legacy = Snip(createdAt: Date(timeIntervalSince1970: 100), updatedAt: updatedAt, content: "Old", origin: .quickEntry, isDone: true)
    XCTAssertNil(legacy.doneAt)
    XCTAssertEqual(legacy.completedAt, updatedAt)
    XCTAssertNil(Snip(content: "Open", origin: .quickEntry, doneAt: updatedAt).doneAt, "Not Done snips never keep a Done time")
    var pinned = Snip(content: "Pinned", origin: .quickEntry, pinnedAt: updatedAt)
    pinned.isDone = true
    pinned.doneAt = updatedAt
    XCTAssertNil(pinned.doneAt, "A pinned snip cannot take a Done time")
  }

  func testTransferDigestTracksTheDoneTime() {
    let snip = Snip(content: "Task", origin: .quickEntry, isDone: true, doneAt: Date(timeIntervalSince1970: 1))
    var redone = snip
    redone.doneAt = Date(timeIntervalSince1970: 2)
    XCTAssertNotEqual(
      SnipLibraryTransferPlanner.digest(snip: snip, attachmentData: [:]),
      SnipLibraryTransferPlanner.digest(snip: redone, attachmentData: [:])
    )
  }

  func testDoneTimeSurvivesArchiveRoundTripAndOldArchivesDecode() throws {
    let doneAt = Date(timeIntervalSinceReferenceDate: 12_345.678)
    let snip = Snip(content: "Task", origin: .quickEntry, isDone: true, doneAt: doneAt)
    let data = try JSONEncoder().encode(snip)
    XCTAssertEqual(try JSONDecoder().decode(Snip.self, from: data).doneAt, doneAt)

    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    json.removeValue(forKey: "doneAt")
    let legacy = try JSONDecoder().decode(Snip.self, from: JSONSerialization.data(withJSONObject: json))
    XCTAssertTrue(legacy.isDone)
    XCTAssertNil(legacy.doneAt)
  }

  func testDoneTimeSurvivesReopenAndClearsOnNotDone() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("snips.store")
    let library = try SwiftDataSnipLibrary(storeURL: url)
    let added = try await library.perform(.add(content: "Finish me", origin: .quickEntry, source: nil, listID: SnipList.inboxID, attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .chronological)
    let id = try XCTUnwrap(added.snapshot.snips.first?.id)
    let done = try await library.perform(.setDone(ids: [id], done: true), sortedBy: .chronological)
    let doneAt = try XCTUnwrap(done.snapshot.snips.first?.doneAt)

    let reopened = try SwiftDataSnipLibrary(storeURL: url)
    let reopenedSnapshot = await reopened.snapshot(sortedBy: .chronological)
    XCTAssertEqual(reopenedSnapshot.snips.first?.doneAt, doneAt)
    _ = try await reopened.perform(.setDone(ids: [id], done: false), sortedBy: .chronological)

    let again = try SwiftDataSnipLibrary(storeURL: url)
    let againSnapshot = await again.snapshot(sortedBy: .chronological)
    XCTAssertNil(againSnapshot.snips.first?.doneAt)
  }
}
