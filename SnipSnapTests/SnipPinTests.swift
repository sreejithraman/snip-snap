import SnipSnapCore
import XCTest
@testable import SnipSnap

final class SnipPinTests: StoreBackedTestCase {
    @MainActor
    func testPinningDoneSnipMakesItUndoneAndPersistsAcrossRelaunch() async throws {
        let url = try storeURL()
        let repository = try JSONSnipLibrary(fileURL: url)
        let added = try await repository.add(content: "Reusable", origin: .quickEntry)
        let snip = try XCTUnwrap(added)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        await model.toggleDoneNow(id: snip.id)
        XCTAssertTrue(try XCTUnwrap(model.snips.first).isDone)

        await model.togglePinned(id: snip.id)

        let pinned = try XCTUnwrap(model.snips.first)
        XCTAssertTrue(pinned.isPinned)
        XCTAssertFalse(pinned.isDone)
        await model.toggleDoneNow(id: snip.id)
        XCTAssertFalse(try XCTUnwrap(model.snips.first).isDone)

        let reopened = AppModel(library: try JSONSnipLibrary(fileURL: url), defaults: defaults())
        await reopened.reload()
        XCTAssertEqual(reopened.snips.first?.pinnedAt, pinned.pinnedAt)
        XCTAssertFalse(try XCTUnwrap(reopened.snips.first).isDone)
        await reopened.togglePinned(id: snip.id)
        XCTAssertFalse(try XCTUnwrap(reopened.snips.first).isPinned)
        XCTAssertFalse(try XCTUnwrap(reopened.snips.first).isDone)
    }

    @MainActor
    func testBulkPinPreservesSelectionAndMakesDoneSnipsUndone() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let firstResult = try await repository.add(content: "First", origin: .quickEntry)
        let secondResult = try await repository.add(content: "Second", origin: .quickEntry)
        let first = try XCTUnwrap(firstResult)
        let second = try XCTUnwrap(secondResult)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.selection = [first.id, second.id]
        await model.toggleDoneNow(id: first.id)

        await model.setPinned(ids: model.selection, pinned: true)

        XCTAssertEqual(model.selection, [first.id, second.id])
        XCTAssertEqual(model.snips.count, 2)
        XCTAssertTrue(model.snips.allSatisfy { $0.isPinned && !$0.isDone })
    }
}
