import XCTest
import AppKit
import SnipSnapCore
@testable import SnipSnap
@testable import SnipSnapPersistence

extension AppModelTests {
    @MainActor
    func testDoneLimitAppliesAfterListAndOriginFiltersWithoutChangingSortedOrder() async {
        let work = SnipList(id: UUID(), name: "Work", systemImage: "folder", position: 1)
        let done = (1...12).map {
            Snip(createdAt: Date(timeIntervalSince1970: Double($0)), content: "Done \($0)", origin: .agent, isDone: true)
        }
        let elsewhere = (1...12).map { Snip(content: "Elsewhere \($0)", origin: .agent, listID: work.id, isDone: true) }
        let human = (1...12).map { Snip(content: "Human \($0)", origin: .quickEntry, isDone: true) }
        let pinned = Snip(content: "Pinned", origin: .agent, pinnedAt: Date(timeIntervalSince1970: 1))
        let pending = Snip(content: "Not Done", origin: .agent)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: done + elsewhere + human + [pinned, pending], lists: [.inbox, work]),
            defaults: defaults()
        )
        await model.waitForInitialLoad()
        model.originFilter = .agent
        XCTAssertEqual(model.filteredSnips.map(\.id), [pinned.id, pending.id] + done[2...].reversed().map(\.id))
        XCTAssertEqual(model.filteredSnips(in: work.id).count, 10)
        model.query = "Done"
        XCTAssertEqual(model.filteredSnips.map(\.id), [pending.id] + done.reversed().map(\.id))
    }

    @MainActor
    func testDoneStatusBrowsesAllDoneWhileKeepingTheAllStatusLimitAndOldestSort() async {
        let settings = defaults()
        let done = (1...12).map {
            Snip(createdAt: Date(timeIntervalSince1970: Double($0)), content: "Done \($0)", origin: .agent, isDone: true)
        }
        let model = AppModel(library: InMemorySnipLibrary(snips: done), defaults: settings)
        await model.waitForInitialLoad()
        model.setSortMode(.oldestFirst)
        XCTAssertEqual(model.filteredSnips.map(\.id), Array(done.prefix(10)).map(\.id))
        model.completionFilter = .done
        XCTAssertEqual(model.filteredSnips.map(\.id), done.map(\.id))
        model.selection = [done[11].id]
        XCTAssertEqual(model.doneLimit, .ten)
        XCTAssertEqual(SnipDoneLimit.load(from: settings), .ten)
        model.completionFilter = .notDone
        XCTAssertTrue(model.filteredSnips.isEmpty)
        model.completionFilter = .all
        XCTAssertEqual(model.filteredSnips.count, 10)
        XCTAssertTrue(model.selection.isEmpty)
    }

    @MainActor
    func testDoneLimitPersistsUnlimitedAndReconcilesSelectionWhenReduced() async {
        let settings = defaults()
        let done = (1...12).map {
            Snip(createdAt: Date(timeIntervalSince1970: Double($0)), content: "Done \($0)", origin: .agent, isDone: true)
        }
        let library = InMemorySnipLibrary(snips: done)
        let model = AppModel(library: library, defaults: settings)
        await model.waitForInitialLoad()
        XCTAssertEqual(model.doneLimit, .ten)
        model.setDoneLimit(.unlimited)
        XCTAssertEqual(model.filteredSnips.count, 12)
        let reopened = AppModel(library: library, defaults: settings)
        await reopened.waitForInitialLoad()
        XCTAssertEqual(reopened.doneLimit, .unlimited)
        XCTAssertEqual(reopened.filteredSnips.count, 12)
        model.selection = [done[0].id, done[11].id]
        model.setDoneLimit(.ten)
        XCTAssertEqual(model.selection, [done[11].id])
        XCTAssertFalse(model.canReorder(ids: [done[11].id]))
        let before = model.snips
        await model.moveSelectionNow(by: 1, ids: [done[11].id])
        XCTAssertEqual(model.snips, before)
        model.setDoneLimit(.unlimited)
        XCTAssertTrue(model.canReorder(ids: [done[11].id]))
    }

    @MainActor
    func testDoneSectionAppliesTheAgeLimitCollapsesAndRevealsPerList() async {
        let settings = defaults()
        let work = SnipList(id: UUID(), name: "Work", systemImage: "folder", position: 1)
        let recent = Snip(content: "Recent", origin: .agent, isDone: true, doneAt: Date())
        let old = Snip(content: "Old", origin: .agent, isDone: true, doneAt: Date(timeIntervalSinceNow: -40 * 86_400))
        let pending = Snip(content: "Open", origin: .agent)
        let elsewhere = Snip(content: "Elsewhere", origin: .agent, listID: work.id, isDone: true, doneAt: Date())
        let library = InMemorySnipLibrary(snips: [recent, old, pending, elsewhere], lists: [.inbox, work])
        let model = AppModel(library: library, defaults: settings)
        await model.waitForInitialLoad()
        XCTAssertEqual(model.doneWindow, .anyTime)
        XCTAssertEqual(model.doneSection(in: SnipList.inboxID), SnipDoneSection(doneCount: 2, hiddenCount: 0, isCollapsed: false))

        model.setDoneWindow(.pastMonth)
        XCTAssertEqual(Set(model.filteredSnips.map(\.id)), [recent.id, pending.id])
        XCTAssertEqual(model.doneSection(in: SnipList.inboxID)?.hiddenCount, 1)
        XCTAssertTrue(model.canReorder(ids: [pending.id]), "Hidden Done snips never sit between open ones")
        XCTAssertFalse(model.canReorder(ids: [recent.id]), "Moving a Done snip needs every Done snip shown")
        model.revealHiddenDone(in: SnipList.inboxID)
        XCTAssertEqual(Set(model.filteredSnips.map(\.id)), [recent.id, old.id, pending.id])
        XCTAssertEqual(model.doneSection(in: SnipList.inboxID)?.hiddenCount, 0)

        model.selection = [recent.id, pending.id]
        model.setDoneSectionCollapsed(true, in: SnipList.inboxID)
        XCTAssertEqual(model.filteredSnips.map(\.id), [pending.id])
        XCTAssertEqual(model.selection, [pending.id])
        XCTAssertTrue(model.canReorder(ids: [pending.id]))
        XCTAssertEqual(model.filteredSnips(in: work.id).map(\.id), [elsewhere.id], "Collapse belongs to one list")

        model.query = "Old"
        XCTAssertEqual(model.filteredSnips.map(\.id), [old.id], "Search finds collapsed and hidden Done snips")
        XCTAssertNil(model.doneSection(in: SnipList.inboxID))
        model.query = ""

        let reopened = AppModel(library: library, defaults: settings)
        await reopened.waitForInitialLoad()
        XCTAssertEqual(reopened.doneWindow, .pastMonth)
        XCTAssertEqual(reopened.doneSection(in: SnipList.inboxID)?.isCollapsed, true)
        reopened.setDoneSectionCollapsed(false, in: SnipList.inboxID)
        XCTAssertEqual(Set(reopened.filteredSnips.map(\.id)), [recent.id, pending.id], "A reveal lasts only until the section collapses")
    }

    @MainActor
    func testDoneLimitCannotUnmountAnEditorAndManualSortKeepsValidSelection() async {
        let done = (1...12).map {
            Snip(createdAt: Date(timeIntervalSince1970: Double($0)), content: "Done \($0)", origin: .agent,
                 isDone: true, manualPosition: Int64($0))
        }
        let model = AppModel(library: InMemorySnipLibrary(snips: done), defaults: defaults())
        await model.waitForInitialLoad()
        model.setDoneLimit(.unlimited)
        let opened = await model.beginEditing(done[0].id)
        XCTAssertTrue(opened)
        model.setDoneLimit(.ten)
        XCTAssertEqual(model.doneLimit, .unlimited)
        model.setDoneSectionCollapsed(true, in: SnipList.inboxID)
        XCTAssertEqual(model.doneSection(in: SnipList.inboxID)?.isCollapsed, false)
        XCTAssertEqual(model.editingID, done[0].id)
        XCTAssertTrue(model.filteredSnips.contains { $0.id == done[0].id })
        model.cancelEditing()
        model.setDoneLimit(.ten)
        model.selection = [done[11].id]
        model.setSortMode(.manual)
        XCTAssertEqual(model.filteredSnips.map(\.id), Array(done.prefix(10)).map(\.id))
        XCTAssertTrue(model.selection.isEmpty)
    }

    @MainActor
    func testCancellingCapDisplacedEditorClearsHiddenSelection() async throws {
        try await checkClosingCapDisplacedEditor(save: false)
    }

    @MainActor
    func testSavingCapDisplacedEditorClearsHiddenSelection() async throws {
        try await checkClosingCapDisplacedEditor(save: true)
    }

    @MainActor
    private func checkClosingCapDisplacedEditor(save: Bool) async throws {
        let done = (1...12).map {
            Snip(createdAt: Date(timeIntervalSince1970: Double($0)), content: "Done \($0)", origin: .agent, isDone: true)
        }
        let newer = Snip(createdAt: Date(timeIntervalSince1970: 100), content: "Next Done", origin: .agent)
        let model = AppModel(library: InMemorySnipLibrary(snips: done + [newer]), defaults: defaults())
        await model.waitForInitialLoad()
        let edited = done[2]
        XCTAssertEqual(model.filteredSnips.last?.id, edited.id)
        model.selection = [edited.id]
        let opened = await model.beginEditing(edited.id)
        XCTAssertTrue(opened)
        let sessionID = try XCTUnwrap(model.inlineEditSessionID)
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-editor-displacement-\(UUID())"))

        await model.toggleDoneNow(id: newer.id, to: pasteboard)
        await model.reload()

        XCTAssertEqual(model.snips.first { $0.id == newer.id }?.isDone, true)
        XCTAssertEqual(model.editingID, edited.id)
        XCTAssertEqual(model.inlineEditSessionID, sessionID)
        XCTAssertTrue(model.filteredSnips.contains { $0.id == edited.id })
        XCTAssertEqual(model.selectionState, .init(only: edited.id))

        if save {
            let saved = await model.saveInlineEdit(content: "Saved draft", in: sessionID)
            XCTAssertTrue(saved)
        } else {
            model.cancelEditing()
        }

        XCTAssertNil(model.editingID)
        XCTAssertFalse(model.filteredSnips.contains { $0.id == edited.id })
        XCTAssertEqual(model.filteredSnips.count, 10)
        XCTAssertEqual(model.selectionState, .empty)
        XCTAssertTrue(model.selectedSnips.isEmpty)
        XCTAssertEqual(model.snips.count, 13)
        XCTAssertEqual(model.snips.first { $0.id == edited.id }?.content, save ? "Saved draft" : edited.content)
    }

    @MainActor
    func testReorderEligibilityUsesTheWholeSelectionAcrossListsAndPins() async {
        let review = SnipList(id: UUID(), name: "Review", systemImage: "star", position: 1)
        let first = Snip(content: "First", origin: .quickEntry)
        let second = Snip(content: "Second", origin: .quickEntry)
        let otherList = Snip(content: "Review", origin: .quickEntry, listID: review.id)
        let pinned = Snip(content: "Pinned", origin: .quickEntry, pinnedAt: Date(timeIntervalSince1970: 400))
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [first, second, otherList, pinned], lists: [.inbox, review]),
            defaults: defaults()
        )
        await model.waitForInitialLoad()

        XCTAssertTrue(model.canReorder(ids: [first.id, second.id]))
        XCTAssertTrue(model.canReorder(ids: [first.id]))
        XCTAssertTrue(model.canReorder(ids: [second.id]))
        XCTAssertTrue(model.canReorder(ids: [otherList.id]))
        XCTAssertFalse(model.canReorder(ids: [first.id, otherList.id]))
        XCTAssertFalse(model.canReorder(ids: [first.id, pinned.id]))
        XCTAssertFalse(model.canReorder(ids: [pinned.id]))
        XCTAssertFalse(model.canReorder(ids: []))
    }

    @MainActor
    func testOriginFilterComposesWithCompletionListAndSearch() async {
        let work = SnipList(id: UUID(), name: "Work", systemImage: "folder", position: 1)
        let manual = Snip(content: "Review manual", origin: .quickEntry)
        let agent = Snip(content: "Review agent", origin: .agent, pinnedAt: Date(timeIntervalSince1970: 1))
        let done = Snip(content: "Review done", origin: .agent, isDone: true)
        let elsewhere = Snip(content: "Review elsewhere", origin: .agent, listID: work.id)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [manual, agent, done, elsewhere], lists: [.inbox, work]),
            defaults: defaults()
        )
        await model.waitForInitialLoad()
        XCTAssertEqual(model.originFilter, .all)
        let originalOrder = model.filteredSnips.map(\.id)
        model.selection = [manual.id, agent.id]

        model.originFilter = .agent

        XCTAssertEqual(Set(model.filteredSnips.map(\.id)), [agent.id, done.id])
        XCTAssertEqual(model.selection, [agent.id])
        model.completionFilter = .notDone
        XCTAssertEqual(model.filteredSnips.map(\.id), [agent.id])
        model.query = "Review"
        // Mac search spans lists and includes Done snips regardless of the completion filter.
        XCTAssertEqual(Set(model.filteredSnips.map(\.id)), [agent.id, done.id, elsewhere.id])
        model.query = "elsewhere"
        XCTAssertEqual(model.filteredSnips.map(\.id), [elsewhere.id])
        model.exitSearch()
        model.completionFilter = .all
        model.originFilter = .human
        XCTAssertEqual(model.filteredSnips.map(\.id), [manual.id])
        model.selection = [manual.id]
        model.originFilter = .agent
        XCTAssertTrue(model.selection.isEmpty)
        model.originFilter = .human
        model.query = "Review"
        XCTAssertEqual(model.filteredSnips.map(\.id), [manual.id])
        model.exitSearch()
        model.completionFilter = .done
        XCTAssertTrue(model.filteredSnips.isEmpty)
        model.completionFilter = .all
        model.originFilter = .all
        XCTAssertEqual(model.filteredSnips.map(\.id), originalOrder)
    }

    @MainActor
    func testOriginFilterCannotHideInlineEditorOrReorderFilteredSubset() async throws {
        let manual = Snip(content: "Manual draft", origin: .quickEntry)
        let agent = Snip(content: "Agent", origin: .agent)
        let model = AppModel(library: InMemorySnipLibrary(snips: [manual, agent]), defaults: defaults())
        await model.waitForInitialLoad()
        let opened = await model.beginEditing(manual.id)
        XCTAssertTrue(opened)
        model.originFilter = .agent
        model.originFilter = .human
        XCTAssertEqual(model.originFilter, .all)
        XCTAssertTrue(model.filteredSnips.contains { $0.id == manual.id })
        model.cancelEditing()
        let before = model.snips
        for filter in [SnipOriginFilter.agent, .human] {
            model.originFilter = filter
            XCTAssertFalse(model.canReorder(ids: [agent.id]))
            await model.moveSelectionNow(by: -1, ids: [agent.id])
            XCTAssertEqual(model.snips, before)
            XCTAssertEqual(model.sortMode, .chronological)
        }
    }

    @MainActor
    func testTargetedCommandsPreserveCommandClickSelectionAndShiftAnchor() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        for label in ["First", "Second", "Third", "Fourth"] {
            _ = try await repository.add(content: label, origin: .quickEntry)
        }
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        let ids = model.filteredSnips.map(\.id)
        model.selectSnip(ids[0], modifiers: .command)
        model.selectSnip(ids[1], modifiers: .command)
        let selectedState = model.selectionState
        let commands = SnipCommandDispatcher(model: model)
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-targeted-commands-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        let expectedCopy = try XCTUnwrap(model.snips.first { $0.id == ids[3] }).content

        await commands.performNow(.edit, on: [ids[3]], to: pasteboard)
        XCTAssertEqual(model.editingID, ids[3])
        XCTAssertEqual(model.selectionState, selectedState)
        model.cancelEditing()
        await commands.performNow(.toggleDone, on: [ids[3]], to: pasteboard)
        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == ids[3] }).isDone)
        XCTAssertEqual(pasteboard.string(forType: .string), expectedCopy)
        XCTAssertEqual(model.selectionState, selectedState)
        await commands.performNow(.delete, on: [ids[3]], to: pasteboard)
        XCTAssertFalse(model.snips.contains { $0.id == ids[3] })
        XCTAssertEqual(model.selectionState, selectedState)

        model.selectSnip(ids[2], modifiers: .shift)
        XCTAssertEqual(model.selection, [ids[1], ids[2]])
        model.selectSnip(ids[0], modifiers: .command)
        XCTAssertEqual(model.selection, [ids[0], ids[1], ids[2]])
        XCTAssertEqual(model.orderedSelectedSnips.map(\.id), [ids[1], ids[2], ids[0]])
        model.selectSnip(ids[1], modifiers: [])
        XCTAssertEqual(model.selection, [ids[1]], "A plain click selects one snip")
        XCTAssertEqual(model.selectionState.anchor, ids[1])
    }

    @MainActor
    func testTargetedCopyUsesTheRequestedPasteboard() async throws {
        let snip = Snip(content: "Copy to this command's clipboard", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-targeted-copy-\(UUID())"))
        defer { pasteboard.releaseGlobally() }

        await SnipCommandDispatcher(model: model).performNow(.copy, on: [snip.id], to: pasteboard)

        XCTAssertEqual(pasteboard.string(forType: .string), snip.content)
        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == snip.id }).isDone)
    }

    @MainActor
    func testGlobalSearchIncludesDoneSnipsAndRestoresTheListFilterOnClose() async throws {
        let pending = Snip(content: "Matching pending", origin: .quickEntry)
        let done = Snip(content: "Matching done", origin: .quickEntry, isDone: true)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [pending, done]),
            defaults: defaults()
        )
        await model.reload()
        model.completionFilter = .notDone
        XCTAssertEqual(model.filteredSnips.map(\.id), [pending.id])

        model.enterSearch()
        model.query = "Matching"
        XCTAssertEqual(Set(model.filteredSnips.map(\.id)), [pending.id, done.id])

        model.exitSearch()
        XCTAssertEqual(model.completionFilter, .notDone)
        XCTAssertEqual(model.filteredSnips.map(\.id), [pending.id])
    }

    @MainActor
    func testMixedListSearchSelectionFollowsDisplayedOrderAfterSortChange() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let review = try await repository.createList(name: "Review", systemImage: "star")
        let start = Date(timeIntervalSince1970: 1_000)
        let inboxOldResult = try await repository.add(
            content: "shared old", origin: .quickEntry, now: start
        )
        let reviewMiddleResult = try await repository.add(
            content: "shared review", origin: .quickEntry,
            listID: review.id, now: start.addingTimeInterval(1)
        )
        let inboxNewResult = try await repository.add(
            content: "shared new", origin: .quickEntry,
            now: start.addingTimeInterval(2)
        )
        let inboxOld = try XCTUnwrap(inboxOldResult)
        let reviewMiddle = try XCTUnwrap(reviewMiddleResult)
        let inboxNew = try XCTUnwrap(inboxNewResult)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.setSortMode(.manual)
        model.setSortMode(.chronological)
        model.query = "shared"

        XCTAssertEqual(model.snips.map(\.id), [inboxNew.id, reviewMiddle.id, inboxOld.id])
        let visibleIDs = model.filteredSnips.map(\.id)
        XCTAssertEqual(visibleIDs, [inboxNew.id, inboxOld.id, reviewMiddle.id])
        let snapshot = SnipListSnapshot(
            visibleSnips: model.filteredSnips,
            allSnips: model.snips,
            lists: model.lists,
            selection: []
        )
        XCTAssertEqual(snapshot.orderedVisibleIDs, visibleIDs)

        model.selectSnip(inboxNew.id, modifiers: .command)
        model.selectSnip(inboxOld.id, modifiers: .shift)
        XCTAssertEqual(model.selection, [inboxNew.id, inboxOld.id])

        model.applySelection(.init(only: inboxNew.id))
        let moved = SnipSelection.move(
            by: 1,
            orderedIDs: visibleIDs,
            current: model.selectionState,
            extending: false
        )
        XCTAssertEqual(moved.focus, inboxOld.id)
    }

    @MainActor
    func testFilteringPrunesSelectionAndItsAnchorTogether() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        _ = try await repository.add(content: "Keep", origin: .quickEntry)
        _ = try await repository.add(content: "Hide", origin: .quickEntry)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        let keep = try XCTUnwrap(model.snips.first { $0.content == "Keep" })
        let hide = try XCTUnwrap(model.snips.first { $0.content == "Hide" })
        model.enterSearch()
        model.query = "e"
        model.selectSnip(keep.id, modifiers: .command)
        model.selectSnip(hide.id, modifiers: .command)
        XCTAssertEqual(model.selection, [keep.id, hide.id])
        model.query = "Keep"
        XCTAssertEqual(model.selection, [keep.id])
        XCTAssertEqual(model.selectionState.anchor, keep.id)
        XCTAssertEqual(model.selectionState.focus, keep.id)
    }

    @MainActor
    func testQueryWhileSearchIsClosedOpensSearchAndClearsSelection() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let added = try await repository.add(content: "Keep", origin: .quickEntry)
        let snip = try XCTUnwrap(added)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.selection = [snip.id]

        model.query = "   "
        XCTAssertFalse(model.isSearchExpanded)
        XCTAssertEqual(model.query, "")
        XCTAssertEqual(model.selection, [snip.id])

        model.query = "Keep"
        XCTAssertTrue(model.isSearchExpanded)
        XCTAssertEqual(model.query, "Keep")
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertEqual(model.filteredSnips.map(\.id), [snip.id])
    }

    @MainActor
    func testShowingClipboardOrSelectingAListClosesSearch() async throws {
        let other = SnipList(id: UUID(), name: "Other", systemImage: "folder", position: 1)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [Snip(content: "Draft", origin: .quickEntry)], lists: [.inbox, other]),
            defaults: defaults()
        )
        await model.reload()

        model.enterSearch()
        model.query = "Draft"
        model.showClipboard()
        XCTAssertTrue(model.isShowingClipboard)
        XCTAssertFalse(model.isSearchExpanded)
        XCTAssertEqual(model.query, "")

        model.enterSearch()
        model.query = "Draft"
        model.selectList(other)
        XCTAssertFalse(model.isShowingClipboard)
        XCTAssertFalse(model.isSearchExpanded)
        XCTAssertEqual(model.query, "")
        XCTAssertEqual(model.activeListID, other.id)
    }

    @MainActor
    func testMovingSearchSelectionToANewListKeepsSearchOpen() async throws {
        let snip = Snip(content: "Draft", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.reload()
        model.enterSearch()
        model.query = "Draft"
        model.selection = [snip.id]

        let moved = await model.createList(name: "Destination", systemImage: "folder", movingIDs: [snip.id])

        XCTAssertTrue(moved)
        XCTAssertEqual(model.activeList.name, "Destination")
        XCTAssertTrue(model.isSearchExpanded)
        XCTAssertEqual(model.query, "Draft")
        XCTAssertEqual(model.filteredSnips.map(\.id), [snip.id])
    }

    @MainActor
    func testFailedMoveToANewListKeepsTheListAndReportsTheMove() async throws {
        let snip = Snip(content: "Draft", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.reload()
        // The in-memory library makes lists but refuses manual placement, so only the move fails.
        model.setSortMode(.manual)
        model.selection = [snip.id]

        let created = await model.createList(name: "Destination", systemImage: "folder", movingIDs: [snip.id])

        XCTAssertTrue(created, "Retrying the request would make a second list")
        XCTAssertEqual(model.lists.filter { $0.name == "Destination" }.count, 1)
        XCTAssertEqual(model.snips.first?.listID, SnipList.inboxID)
        XCTAssertEqual(model.latestFailure?.operation, "snip.move")
    }

    @MainActor
    func testEmptySearchCannotKeepAnInvisibleSnipSelected() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let added = try await repository.add(content: "Keep", origin: .quickEntry)
        let snip = try XCTUnwrap(added)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.selection = [snip.id]

        model.enterSearch()
        XCTAssertTrue(model.selection.isEmpty)

        model.query = "Keep"
        model.selection = [snip.id]
        model.query = ""
        XCTAssertTrue(model.selection.isEmpty)

        model.exitSearch()
        XCTAssertFalse(model.isSearchExpanded)
    }

    @MainActor
    func testSelectAllDoesNotSelectHiddenSnipsOnClipboard() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let addedResult = try await repository.add(content: "Visible in search", origin: .quickEntry)
        let added = try XCTUnwrap(addedResult)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.showClipboard()

        XCTAssertFalse(model.canSelectVisibleSnips)
        model.selectAllVisible()
        XCTAssertTrue(model.selection.isEmpty)

        model.enterSearch()
        model.query = "Visible in search"
        XCTAssertTrue(model.canSelectVisibleSnips)
        model.selectAllVisible()
        XCTAssertEqual(model.selection, [added.id])
    }

    @MainActor
    func testSelectingAListCanPreserveTheCurrentSelectionDuringDrag() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let addedItem = try await repository.add(content: "Snip", origin: .quickEntry)
        let snip = try XCTUnwrap(addedItem)
        let list = try await repository.createList(name: "Review", systemImage: "star")
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.selection = [snip.id]

        model.selectList(list, preservingSelection: true)

        XCTAssertEqual(model.activeListID, list.id)
        XCTAssertEqual(model.selection, [snip.id])
    }

    @MainActor
    func testFilteredSnipsCanRenderAnInactiveList() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let review = try await repository.createList(name: "Review", systemImage: "star")
        let inboxSnip = try await repository.add(content: "Inbox", origin: .quickEntry)
        let reviewSnip = try await repository.add(
            content: "Review",
            origin: .quickEntry,
            listID: review.id
        )
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()

        XCTAssertEqual(model.activeListID, SnipList.inboxID)
        XCTAssertEqual(model.filteredSnips.map(\.id), [try XCTUnwrap(inboxSnip).id])
        XCTAssertEqual(
            model.filteredSnips(in: review.id).map(\.id),
            [try XCTUnwrap(reviewSnip).id]
        )
    }
}
