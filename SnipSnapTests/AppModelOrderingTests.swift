import XCTest
import SnipSnapCore
@testable import SnipSnap
@testable import SnipSnapPersistence

extension AppModelTests {
    @MainActor
    func testMovingAListChangesTheSavedOrder() async throws {
        let library = try JSONSnipLibrary(fileURL: storeURL())
        let model = AppModel(library: library, defaults: defaults())
        await model.waitForInitialLoad()
        for name in ["First", "Second"] {
            let created = await model.createList(name: name, systemImage: "folder")
            XCTAssertTrue(created)
        }
        let first = try XCTUnwrap(model.lists.first { $0.name == "First" })
        let second = try XCTUnwrap(model.lists.first { $0.name == "Second" })
        XCTAssertEqual(model.lists.map(\.id), [SnipList.inboxID, first.id, second.id])

        let moved = await model.moveList(id: second.id, before: first.id)
        XCTAssertTrue(moved)
        XCTAssertEqual(model.lists.map(\.id), [SnipList.inboxID, second.id, first.id])

        let returned = await model.moveList(id: second.id, before: nil)
        XCTAssertTrue(returned)
        XCTAssertEqual(model.lists.map(\.id), [SnipList.inboxID, first.id, second.id])
    }

    @MainActor
    func testSortModePersistsAndRestoresManualOrder() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let olderResult = try await repository.add(
            content: "Older", origin: .quickEntry, now: Date(timeIntervalSince1970: 100)
        )
        let newerResult = try await repository.add(
            content: "Newer", origin: .quickEntry, now: Date(timeIntervalSince1970: 200)
        )
        let older = try XCTUnwrap(olderResult)
        let newer = try XCTUnwrap(newerResult)
        let settings = defaults()
        let model = AppModel(
            library: repository,
            defaults: settings,
            previewBackupImport: previewBackupImport
        )
        await model.reload()

        let didMove = await model.move(ids: [older.id], to: SnipList.inboxID, before: newer.id)
        XCTAssertTrue(didMove)
        XCTAssertEqual(model.sortMode, .manual)
        XCTAssertEqual(model.snips.map(\.content), ["Older", "Newer"])
        model.setSortMode(.chronological)
        XCTAssertEqual(model.snips.map(\.content), ["Newer", "Older"])
        model.setSortMode(.manual)
        XCTAssertEqual(model.snips.map(\.content), ["Older", "Newer"])

        let reopenedModel = AppModel(library: repository, defaults: settings)
        await reopenedModel.reload()
        XCTAssertEqual(reopenedModel.sortMode, .manual)
        XCTAssertEqual(reopenedModel.snips.map(\.content), ["Older", "Newer"])
    }

    @MainActor
    func testMoveKeepsEditorToken() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let firstResult = try await repository.add(content: "First", origin: .quickEntry)
        let secondResult = try await repository.add(content: "Second", origin: .quickEntry)
        let first = try XCTUnwrap(firstResult)
        let second = try XCTUnwrap(secondResult)
        let review = try await repository.createList(name: "Review", systemImage: "star")
        let model = try await loadedModel(over: repository)
        let token = first.updatedAt

        let movedFirst = await model.moveChronologically(ids: [first.id], to: review.id)
        let movedSecond = await model.moveChronologically(ids: [second.id], to: review.id)
        XCTAssertTrue(movedFirst)
        XCTAssertTrue(movedSecond)
        XCTAssertEqual(model.snips.first { $0.id == first.id }?.updatedAt, token)
        XCTAssertEqual(Set(model.snips.filter { $0.listID == review.id }.map(\.id)), [first.id, second.id])
    }

    @MainActor
    func testMoveUpUsesManualOrder() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let firstResult = try await repository.add(content: "First", origin: .quickEntry)
        let secondResult = try await repository.add(content: "Second", origin: .quickEntry)
        let first = try XCTUnwrap(firstResult)
        let second = try XCTUnwrap(secondResult)
        let model = try await loadedModel(over: repository)
        model.setSortMode(.manual)
        XCTAssertEqual(model.snips.map(\.id), [second.id, first.id])
        model.selection = [first.id]

        await model.moveSelectionNow(by: -1)
        XCTAssertEqual(model.snips.map(\.id), [first.id, second.id])
    }

    @MainActor
    func testExactMoveFromChronologicalUsesVisibleOrderAsManualSeed() async throws {
        let (old, middle, new, model) = try await chronologicalModelOverAnotherManualOrder()
        XCTAssertEqual(model.snips.map(\.id), [new.id, middle.id, old.id])

        let moved = await model.move(
            ids: [middle.id],
            to: SnipList.inboxID,
            before: new.id
        )

        XCTAssertTrue(moved)
        XCTAssertEqual(model.sortMode, .manual)
        XCTAssertEqual(model.snips.map(\.id), [middle.id, new.id, old.id])
    }

    @MainActor
    func testMovingAnUnselectedItemDoesNotReplaceSelection() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let movedResult = try await repository.add(content: "Moved", origin: .quickEntry)
        let selectedResult = try await repository.add(content: "Selected", origin: .quickEntry)
        let moved = try XCTUnwrap(movedResult)
        let selected = try XCTUnwrap(selectedResult)
        let review = try await repository.createList(name: "Review", systemImage: "star")
        let model = try await loadedModel(over: repository)
        model.selection = [selected.id]

        let didMove = await model.moveChronologically(
            ids: [moved.id],
            to: review.id
        )

        XCTAssertTrue(didMove)
        XCTAssertEqual(model.selection, [selected.id])
        XCTAssertEqual(model.snips.first { $0.id == moved.id }?.listID, review.id)
    }

    @MainActor
    func testMoveUpFromChronologicalUsesVisibleOrder() async throws {
        let (old, middle, new, model) = try await chronologicalModelOverAnotherManualOrder()
        model.selection = [middle.id]

        await model.moveSelectionNow(by: -1)

        XCTAssertEqual(model.sortMode, .manual)
        XCTAssertEqual(model.snips.map(\.id), [middle.id, new.id, old.id])
    }

    @MainActor
    func testMoveUpStopsAtPinnedBoundary() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let pinnedResult = try await repository.add(content: "Pin", origin: .quickEntry)
        let ordinaryResult = try await repository.add(content: "Task", origin: .quickEntry)
        let pinned = try XCTUnwrap(pinnedResult)
        let ordinary = try XCTUnwrap(ordinaryResult)
        let model = AppModel(library: repository, defaults: defaults(), previewBackupImport: previewBackupImport)
        await model.reload()
        await model.togglePinned(id: pinned.id)
        let before = model.snips
        await model.moveSelectionNow(by: -1, ids: [ordinary.id])
        XCTAssertEqual(model.snips, before)
    }

    @MainActor
    func testMoveUpDoesNothingWhileAFilterIsActive() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let firstResult = try await repository.add(content: "First", origin: .quickEntry)
        let secondResult = try await repository.add(content: "Second", origin: .quickEntry)
        let first = try XCTUnwrap(firstResult)
        let second = try XCTUnwrap(secondResult)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.selection = [first.id]
        let originalIDs = model.snips.map(\.id)
        XCTAssertTrue(model.canReorder(ids: [first.id]))

        model.query = "First"
        model.selection = [first.id]
        XCTAssertEqual(model.selection, [first.id])
        XCTAssertFalse(model.canReorder(ids: model.selection))
        XCTAssertFalse(model.canReorder(ids: [first.id]))
        await model.moveSelectionNow(by: -1)
        XCTAssertEqual(model.snips.map(\.id), originalIDs)
        XCTAssertEqual(model.sortMode, .chronological)

        model.exitSearch()
        model.selection = [first.id]
        model.completionFilter = .done
        XCTAssertFalse(model.canReorder(ids: model.selection))
        XCTAssertFalse(model.canReorder(ids: [first.id]))
        await model.moveSelectionNow(by: -1)
        XCTAssertEqual(model.snips.map(\.id), originalIDs)
        XCTAssertEqual(model.sortMode, .chronological)
        XCTAssertEqual(Set(originalIDs), [first.id, second.id])
    }

    @MainActor
    func testCreatingListKeepsCurrentSelectionWhereItIs() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let addedSelection = try await repository.add(content: "Move me", origin: .quickEntry)
        let selected = try XCTUnwrap(addedSelection)
        _ = try await repository.add(content: "Leave me", origin: .quickEntry)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.selection = [selected.id]

        let didCreate = await model.createList(name: "Agents", systemImage: "terminal.fill")
        XCTAssertTrue(didCreate)

        XCTAssertEqual(model.activeList.name, "Agents")
        XCTAssertEqual(model.snips.first { $0.id == selected.id }?.listID, SnipList.inboxID)
    }

    @MainActor
    func testCreatingListForMoveMovesTheCurrentSelection() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let addedSelection = try await repository.add(content: "Move me", origin: .quickEntry)
        let selected = try XCTUnwrap(addedSelection)
        _ = try await repository.add(content: "Leave me", origin: .quickEntry)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.selection = [selected.id]

        let didCreate = await model.createList(
            name: "Agents",
            systemImage: "terminal.fill",
            movingIDs: model.selection
        )
        let activeListID = model.activeListID
        let activeListName = model.activeList.name
        let movedListID = model.snips.first { $0.id == selected.id }?.listID
        let selection = model.selection

        XCTAssertTrue(didCreate)
        XCTAssertEqual(activeListName, "Agents")
        XCTAssertEqual(movedListID, activeListID)
        XCTAssertEqual(selection, [selected.id])
    }

    @MainActor
    func testDeletingTheActiveListPersistsInboxAsActive() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let settings = defaults()
        let list = try await repository.createList(name: "Review", systemImage: "star")
        let model = AppModel(library: repository, defaults: settings)
        await model.reload()
        model.selectList(list)

        await model.deleteList(list)

        XCTAssertEqual(model.activeListID, SnipList.inboxID)
        XCTAssertEqual(
            settings.string(forKey: AppModel.activeListDefaultsKey),
            SnipList.inboxID.uuidString
        )
    }

    /// Loads Old, Middle and New under the default chronological sort, which shows them newest first,
    /// over a saved manual order of Old, New, Middle.
    @MainActor
    private func chronologicalModelOverAnotherManualOrder() async throws
        -> (old: Snip, middle: Snip, new: Snip, model: AppModel)
    {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let oldResult = try await repository.add(
            content: "Old", origin: .quickEntry, now: Date(timeIntervalSince1970: 100)
        )
        let middleResult = try await repository.add(
            content: "Middle", origin: .quickEntry, now: Date(timeIntervalSince1970: 200)
        )
        let newResult = try await repository.add(
            content: "New", origin: .quickEntry, now: Date(timeIntervalSince1970: 300)
        )
        let old = try XCTUnwrap(oldResult)
        let middle = try XCTUnwrap(middleResult)
        let new = try XCTUnwrap(newResult)
        try await repository.place(
            ids: [old.id, new.id, middle.id],
            in: SnipList.inboxID,
            before: nil
        )
        let model = try await loadedModel(over: repository)
        return (old, middle, new, model)
    }
}
