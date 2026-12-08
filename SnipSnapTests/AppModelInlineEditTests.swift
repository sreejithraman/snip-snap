import XCTest
import SnipSnapCore
import Foundation
import AppKit
import Combine
import UniformTypeIdentifiers
@testable import SnipSnap
@testable import SnipSnapPersistence

extension AppModelTests {
    @MainActor
    func testInlineEditAttachmentsJoinOnlyTheirOwnSession() async throws {
        let file = try storeURL().deletingLastPathComponent().appendingPathComponent("dropped.txt")
        try Data("Dropped".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let snip = Snip(content: "Draft", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.waitForInitialLoad()
        let opened = await model.beginEditing(snip.id)
        XCTAssertTrue(opened)
        let firstSession = try XCTUnwrap(model.inlineEditSessionID)

        model.addInlineEditAttachments([file], to: firstSession)
        model.addInlineEditAttachments([file], to: firstSession)
        XCTAssertEqual(model.inlineEditAttachments, [file])

        model.cancelEditing()
        XCTAssertNil(model.inlineEditSessionID)
        XCTAssertEqual(model.inlineEditAttachments, [])
        let reopened = await model.beginEditing(snip.id)
        XCTAssertTrue(reopened)
        let secondSession = try XCTUnwrap(model.inlineEditSessionID)
        XCTAssertNotEqual(secondSession, firstSession)
        XCTAssertEqual(model.inlineEditAttachments, [], "A new edit starts from the snip's saved attachments.")

        model.addInlineEditAttachments([file], to: firstSession)
        XCTAssertEqual(model.inlineEditAttachments, [])
        model.addInlineEditAttachments([file], to: secondSession)
        XCTAssertEqual(model.inlineEditAttachments, [file])
        model.removeInlineEditAttachment(file, from: secondSession)
        XCTAssertEqual(model.inlineEditAttachments, [])
    }

    @MainActor
    func testSavingInlineEditIgnoresCancelAndNewAttachments() async throws {
        let file = try storeURL().deletingLastPathComponent().appendingPathComponent("late.txt")
        try Data("Late".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let snip = Snip(content: "Draft", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [snip], suspendsFirstCommand: true)
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        let opened = await model.beginEditing(snip.id)
        XCTAssertTrue(opened)
        let session = try XCTUnwrap(model.inlineEditSessionID)

        let save = Task { @MainActor in await model.saveInlineEdit(content: "Saved", in: session) }
        await library.waitUntilFirstCommandStarts()
        XCTAssertTrue(model.isSavingInlineEdit)
        model.cancelEditing()
        model.addInlineEditAttachments([file], to: session)
        XCTAssertEqual(model.editingID, snip.id)
        XCTAssertEqual(model.inlineEditSessionID, session)
        XCTAssertEqual(model.inlineEditAttachments, [])

        await library.resumeFirstCommand()
        let saved = await save.value
        XCTAssertTrue(saved)
        XCTAssertNil(model.editingID)
        XCTAssertFalse(model.isSavingInlineEdit)
        XCTAssertEqual(model.snips.first?.content, "Saved")
    }

    @MainActor
    func testFailedInlineSaveKeepsTheEditOpen() async throws {
        let file = try storeURL().deletingLastPathComponent().appendingPathComponent("kept.txt")
        try Data("Kept".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let snip = Snip(content: "Draft", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [snip])
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        let opened = await model.beginEditing(snip.id)
        XCTAssertTrue(opened)
        let session = try XCTUnwrap(model.inlineEditSessionID)
        model.addInlineEditAttachments([file], to: session)
        await library.failBeforeNextWriteAndRecoveryRead()

        let saved = await model.saveInlineEdit(content: "Not saved", in: session)

        XCTAssertFalse(saved)
        XCTAssertEqual(model.editingID, snip.id)
        XCTAssertEqual(model.inlineEditSessionID, session)
        XCTAssertFalse(model.isSavingInlineEdit)
        XCTAssertEqual(model.inlineEditAttachments, [file])
    }

    @MainActor
    func testSaveFromAnEndedEditSessionLeavesTheNewEditOpen() async throws {
        let snip = Snip(content: "Draft", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.waitForInitialLoad()
        let opened = await model.beginEditing(snip.id)
        XCTAssertTrue(opened)
        let oldSession = try XCTUnwrap(model.inlineEditSessionID)
        model.cancelEditing()
        let reopened = await model.beginEditing(snip.id)
        XCTAssertTrue(reopened)
        let newSession = try XCTUnwrap(model.inlineEditSessionID)

        let saved = await model.saveInlineEdit(content: "Stale text", in: oldSession)

        XCTAssertFalse(saved)
        XCTAssertEqual(model.editingID, snip.id)
        XCTAssertEqual(model.inlineEditSessionID, newSession)
        XCTAssertFalse(model.isSavingInlineEdit)
        XCTAssertEqual(model.snips.first?.content, "Draft")
    }

    @MainActor
    func testAccessibilityActionsPreserveAnInlineEditUnderNotDoneFilter() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let addedEdited = try await repository.add(content: "Keep my draft", origin: .quickEntry)
        let addedOther = try await repository.add(content: "Other snip", origin: .quickEntry)
        let edited = try XCTUnwrap(addedEdited)
        let other = try XCTUnwrap(addedOther)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.completionFilter = .notDone
        let opened = await model.beginEditing(edited.id)
        XCTAssertTrue(opened)
        let commands = SnipCommandDispatcher(model: model)
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-accessibility-done-\(UUID())"))
        pasteboard.clearContents()
        pasteboard.setString("Existing clipboard", forType: .string)

        await model.toggleDoneNow(id: edited.id, to: pasteboard)
        await commands.performNow(.toggleDone, on: [edited.id])
        XCTAssertEqual(pasteboard.string(forType: .string), "Existing clipboard")
        XCTAssertEqual(model.snips.first { $0.id == edited.id }?.isDone, false)
        XCTAssertEqual(model.editingID, edited.id)
        await model.togglePinned(id: edited.id)
        XCTAssertEqual(model.snips.first { $0.id == edited.id }?.isPinned, false)
        await commands.performNow(.delete, on: [edited.id])

        XCTAssertEqual(model.editingID, edited.id)
        XCTAssertEqual(model.filteredSnips.map(\.id).contains(edited.id), true)
        XCTAssertEqual(model.snips.first { $0.id == edited.id }?.isDone, false)
        XCTAssertEqual(model.snips.first { $0.id == edited.id }?.content, "Keep my draft")
        XCTAssertNotNil(model.snips.first { $0.id == other.id })
    }

    @MainActor
    func testVisibilityChangesStayUnavailableDuringInlineEdit() async throws {
        let edited = Snip(content: "Draft", origin: .quickEntry)
        let otherList = SnipList(id: UUID(), name: "Other", systemImage: "folder", position: 1)
        let library = InMemorySnipLibrary(snips: [edited], lists: [.inbox, otherList])
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        model.completionFilter = .notDone
        let opened = await model.beginEditing(edited.id)
        XCTAssertTrue(opened)

        model.query = "No match"
        model.completionFilter = .done
        model.enterSearch()
        model.selectList(otherList)
        model.showClipboard()

        XCTAssertEqual(model.query, "")
        XCTAssertEqual(model.completionFilter, .notDone)
        XCTAssertFalse(model.isSearchExpanded)
        XCTAssertEqual(model.activeListID, SnipList.inboxID)
        XCTAssertFalse(model.isShowingClipboard)
        XCTAssertEqual(model.editingID, edited.id)
        XCTAssertTrue(model.filteredSnips.contains { $0.id == edited.id })

        model.cancelEditing()
        model.selectList(otherList)
        XCTAssertEqual(model.activeListID, otherList.id)
    }

    @MainActor
    func testSearchModeCannotCloseOverAnInlineEdit() async throws {
        let edited = Snip(content: "Draft", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [edited])
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        model.enterSearch()
        model.query = "Draft"
        let opened = await model.beginEditing(edited.id)
        XCTAssertTrue(opened)

        model.exitSearch()

        XCTAssertTrue(model.isSearchExpanded)
        XCTAssertEqual(model.query, "Draft")
        XCTAssertEqual(model.editingID, edited.id)
        XCTAssertTrue(model.filteredSnips.contains { $0.id == edited.id })
    }

    @MainActor
    func testListRenamesRemainUnavailableDuringInlineEdit() async throws {
        let source = SnipList(id: UUID(), name: "Project", systemImage: "folder", position: 1)
        let other = SnipList(id: UUID(), name: "Other", systemImage: "folder", position: 2)
        let edited = Snip(content: "Draft", origin: .quickEntry, listID: source.id)
        let library = InMemorySnipLibrary(snips: [edited], lists: [.inbox, source, other])
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        model.selectList(source)
        model.query = "Project"
        let opened = await model.beginEditing(edited.id)
        XCTAssertTrue(opened)

        let hidden = await model.updateList(source, name: "Archive", systemImage: "folder")
        XCTAssertFalse(hidden)
        let indirect = await model.updateList(other, name: "Archive", systemImage: "folder")
        XCTAssertFalse(indirect)
        XCTAssertEqual(model.editingID, edited.id)
        XCTAssertEqual(model.lists.first { $0.id == source.id }?.name, "Project")
        XCTAssertEqual(model.lists.first { $0.id == other.id }?.name, "Other")
        XCTAssertTrue(model.filteredSnips.contains { $0.id == edited.id })

        model.cancelEditing()
        let visible = await model.updateList(source, name: "Project Archive", systemImage: "folder")
        XCTAssertTrue(visible)
        XCTAssertNil(model.editingID)
        XCTAssertEqual(model.lists.first { $0.id == source.id }?.name, "Project Archive")
        XCTAssertTrue(model.filteredSnips.contains { $0.id == edited.id })
    }

    @MainActor
    func testBatchDeleteKeepsEditedSnipAndDeletesOtherTargets() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let addedEdited = try await repository.add(content: "Draft", origin: .quickEntry)
        let addedOther = try await repository.add(content: "Delete me", origin: .quickEntry)
        let edited = try XCTUnwrap(addedEdited)
        let other = try XCTUnwrap(addedOther)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        let opened = await model.beginEditing(edited.id)
        XCTAssertTrue(opened)

        await model.deleteSelectionNow(ids: [edited.id, other.id])

        XCTAssertEqual(model.editingID, edited.id)
        XCTAssertTrue(model.snips.contains { $0.id == edited.id })
        XCTAssertFalse(model.snips.contains { $0.id == other.id })
    }

    @MainActor
    func testBatchDoneToggleUsesOnlySnipsOutsideTheInlineEdit() async throws {
        let edited = Snip(content: "Draft", origin: .quickEntry)
        let done = Snip(content: "Done", origin: .quickEntry, isDone: true)
        let library = InMemorySnipLibrary(snips: [edited, done])
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        let opened = await model.beginEditing(edited.id)
        XCTAssertTrue(opened)

        await model.toggleDoneNow(ids: [edited.id, done.id])

        XCTAssertEqual(model.editingID, edited.id)
        XCTAssertEqual(model.snips.first { $0.id == edited.id }?.isDone, false)
        XCTAssertEqual(model.snips.first { $0.id == done.id }?.isDone, false)
    }

    @MainActor
    func testSuspendedListMoveFinishesBeforeInlineEditCanOpen() async throws {
        let edited = Snip(content: "Keep my draft", origin: .quickEntry)
        let destination = SnipList(
            id: UUID(), name: "Archive", systemImage: "folder", position: 1
        )
        let library = InMemorySnipLibrary(
            snips: [edited], lists: [.inbox, destination], suspendsFirstCommand: true
        )
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()

        let move = Task { @MainActor in
            await model.moveChronologically(ids: [edited.id], to: destination.id)
        }
        await library.waitUntilFirstCommandStarts()
        let editRequested = expectation(description: "Edit requested during suspended move")
        var editFinished = false
        let edit = Task { @MainActor in
            editRequested.fulfill()
            let opened = await model.beginEditing(edited.id)
            editFinished = true
            return opened
        }
        await fulfillment(of: [editRequested], timeout: 1)
        await Task.yield()
        XCTAssertFalse(editFinished)
        await library.resumeFirstCommand()

        let moved = await move.value
        let opened = await edit.value
        XCTAssertTrue(moved)
        XCTAssertFalse(opened)
        XCTAssertNil(model.editingID)
        XCTAssertEqual(model.snips.first?.listID, destination.id)
        XCTAssertFalse(model.filteredSnips.contains { $0.id == edited.id })
    }

    @MainActor
    func testMovingOrDeletingTheEditedSnipsListLeavesTheEditorOpen() async throws {
        let source = SnipList(id: UUID(), name: "Source", systemImage: "folder", position: 1)
        let destination = SnipList(id: UUID(), name: "Destination", systemImage: "folder", position: 2)
        let edited = Snip(content: "Draft", origin: .quickEntry, listID: source.id)
        let library = InMemorySnipLibrary(snips: [edited], lists: [.inbox, source, destination])
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        model.selectList(source)
        let opened = await model.beginEditing(edited.id)
        XCTAssertTrue(opened)

        let moved = await model.moveChronologically(ids: [edited.id], to: destination.id)
        await model.deleteList(source)

        XCTAssertFalse(moved)
        XCTAssertEqual(model.editingID, edited.id)
        XCTAssertEqual(model.snips.first?.listID, source.id)
        XCTAssertTrue(model.lists.contains(source))
        XCTAssertTrue(model.filteredSnips.contains { $0.id == edited.id })
    }

    @MainActor
    func testDeletingSelectedListCannotUnmountAnEditedSearchResultFromAnotherList() async throws {
        let selected = SnipList(id: UUID(), name: "Selected", systemImage: "folder", position: 1)
        let source = SnipList(id: UUID(), name: "Source", systemImage: "folder", position: 2)
        let edited = Snip(content: "Draft", origin: .quickEntry, listID: source.id)
        let library = InMemorySnipLibrary(snips: [edited], lists: [.inbox, selected, source])
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        model.selectList(selected)
        model.enterSearch()
        model.query = "Draft"
        let opened = await model.beginEditing(edited.id)
        XCTAssertTrue(opened)

        await model.deleteList(selected)

        XCTAssertEqual(model.activeListID, selected.id)
        XCTAssertTrue(model.lists.contains(selected))
        XCTAssertEqual(model.editingID, edited.id)
        XCTAssertTrue(model.filteredSnips.contains { $0.id == edited.id })
    }

    @MainActor
    func testSuspendedListDeletionCancelsPendingInlineEdit() async throws {
        let source = SnipList(id: UUID(), name: "Source", systemImage: "folder", position: 1)
        let edited = Snip(content: "Draft", origin: .quickEntry, listID: source.id)
        let library = InMemorySnipLibrary(
            snips: [edited], lists: [.inbox, source], suspendsFirstCommand: true
        )
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        model.selectList(source)

        let deletion = Task { @MainActor in await model.deleteList(source) }
        await library.waitUntilFirstCommandStarts()
        let editRequested = expectation(description: "Edit requested during suspended deletion")
        var editFinished = false
        let edit = Task { @MainActor in
            editRequested.fulfill()
            let opened = await model.beginEditing(edited.id)
            editFinished = true
            return opened
        }
        await fulfillment(of: [editRequested], timeout: 1)
        await Task.yield()
        XCTAssertNil(model.editingID)
        XCTAssertFalse(editFinished)
        await library.resumeFirstCommand()

        await deletion.value
        let opened = await edit.value
        XCTAssertFalse(opened)
        XCTAssertNil(model.editingID)
        XCTAssertEqual(model.activeListID, SnipList.inboxID)
        XCTAssertEqual(model.snips.first?.listID, SnipList.inboxID)
        XCTAssertTrue(model.filteredSnips.contains { $0.id == edited.id })
    }

    @MainActor
    func testCreatingListAndMovingSnipCancelPendingInlineEdit() async throws {
        let edited = Snip(content: "Draft", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [edited], suspendsFirstCommand: true)
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        model.query = "Draft"

        let creation = Task { @MainActor in
            await model.createList(
                name: "Destination", systemImage: "folder", movingIDs: [edited.id]
            )
        }
        await library.waitUntilFirstCommandStarts()
        let editRequested = expectation(description: "Edit requested during list creation")
        let edit = Task { @MainActor in
            editRequested.fulfill()
            return await model.beginEditing(edited.id)
        }
        await fulfillment(of: [editRequested], timeout: 1)
        await Task.yield()
        XCTAssertNil(model.editingID)
        await library.resumeFirstCommand()

        let createdAndMoved = await creation.value
        let opened = await edit.value
        XCTAssertTrue(createdAndMoved)
        XCTAssertFalse(opened)
        XCTAssertNil(model.editingID)
        XCTAssertEqual(model.snips.first?.listID, model.activeListID)
        XCTAssertEqual(model.activeList.name, "Destination")
    }

    @MainActor
    func testCompletionFilterCannotHideAnActiveEdit() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let addedResult = try await repository.add(
            content: "Draft",
            origin: .quickEntry
        )
        let added = try XCTUnwrap(addedResult)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.enterSearch()
        model.query = "Draft"
        let opened = await model.beginEditing(added.id)
        XCTAssertTrue(opened)

        model.completionFilter = .done

        XCTAssertEqual(model.completionFilter, .all)
        XCTAssertEqual(model.filteredSnips.map(\.id), [added.id])
    }

    @MainActor
    func testTabNavigationKeepsThePageOfAnActiveEdit() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let added = try await repository.add(content: "Unsaved draft", origin: .quickEntry)
        let snip = try XCTUnwrap(added)
        let review = try await repository.createList(name: "Review", systemImage: "star")
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        let opened = await model.beginEditing(snip.id)
        XCTAssertTrue(opened)

        model.selectList(review)
        model.showClipboard()

        XCTAssertEqual(model.activeListID, SnipList.inboxID)
        XCTAssertFalse(model.isShowingClipboard)
        XCTAssertEqual(model.editingID, snip.id)

        model.cancelEditing()
        model.selectList(review)
        XCTAssertEqual(model.activeListID, review.id)
        model.showClipboard()
        XCTAssertTrue(model.isShowingClipboard)
    }

    @MainActor
    func testListMutationsCannotMoveOrDeleteAnActiveEdit() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let review = try await repository.createList(name: "Review", systemImage: "star")
        let added = try await repository.add(
            content: "Unsaved draft", origin: .quickEntry, listID: review.id
        )
        let snip = try XCTUnwrap(added)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.selectList(review)
        let opened = await model.beginEditing(snip.id)
        XCTAssertTrue(opened)

        let movedByTabDrop = await model.moveToList(ids: [snip.id], listID: SnipList.inboxID)
        let movedManually = await model.move(
            ids: [snip.id], to: SnipList.inboxID, before: nil
        )
        await model.deleteList(review)
        let created = await model.createList(name: "Later", systemImage: "star")

        XCTAssertFalse(movedByTabDrop)
        XCTAssertFalse(movedManually)
        XCTAssertFalse(created)
        XCTAssertEqual(model.activeListID, review.id)
        XCTAssertEqual(model.snips.first { $0.id == snip.id }?.listID, review.id)
        XCTAssertTrue(model.lists.contains { $0.id == review.id })
        XCTAssertFalse(model.lists.contains { $0.name == "Later" })
        XCTAssertEqual(model.editingID, snip.id)
    }

    @MainActor
    func testDetachedEditCannotOverwriteANewerEdit() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let addedOriginal = try await repository.add(content: "Original", origin: .quickEntry)
        let original = try XCTUnwrap(addedOriginal)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()

        let savedNewerEdit = await model.update(id: original.id, content: "Newer inline edit")
        let savedStaleEdit = await model.update(
            id: original.id,
            content: "Stale detached edit",
            expectedUpdatedAt: original.updatedAt
        )
        XCTAssertTrue(savedNewerEdit)
        XCTAssertFalse(savedStaleEdit)

        let saved = try XCTUnwrap(model.snips.first(where: { $0.id == original.id }))
        XCTAssertEqual(saved.content, "Newer inline edit")
        XCTAssertEqual(model.presentedError, SnipLibraryError.snipChanged.localizedDescription)
    }

    @MainActor
    func testAppModelDoesNotSelectNewlyAddedInlineItem() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let model = AppModel(library: repository, defaults: defaults())

        let saved = await model.add(
            content: "Inline focus handoff",
            origin: .quickEntry
        )

        XCTAssertTrue(saved)
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertEqual(model.latestAddedSnipID, model.snips.first?.id)
    }

    @MainActor
    func testPendingAttachmentEditDoesNotOpenAfterSearchHidesItsRow() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("search-edit.md")
        try Data("Attachment".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let addedResult = try await repository.add(
            content: "Edit me",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let added = try XCTUnwrap(addedResult)
        let attachment = try XCTUnwrap(added.attachments.first)
        try FileManager.default.removeItem(at: repository.attachmentURL(for: attachment))
        let handler = GatedMacAttachmentHandler(url: source)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [added]),
            defaults: defaults(),
            cloudSyncHandler: handler
        )
        await model.reload()

        let pendingEdit = Task { @MainActor in await model.beginEditing(added.id) }
        await handler.waitUntilPreparationStarts()
        model.enterSearch()
        await handler.releasePreparation()

        let didBeginEditing = await pendingEdit.value
        XCTAssertFalse(didBeginEditing)
        XCTAssertNil(model.editingID)
        XCTAssertTrue(model.isSearchExpanded)
    }

    @MainActor
    func testSupersededEditOpeningStaysClosedAfterTheLaterEditEnds() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("superseded-edit.md")
        try Data("Attachment".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let addedResult = try await repository.add(
            content: "Edit me first",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let a = try XCTUnwrap(addedResult)
        let attachment = try XCTUnwrap(a.attachments.first)
        try FileManager.default.removeItem(at: repository.attachmentURL(for: attachment))
        let b = Snip(content: "Text only", origin: .quickEntry)
        let handler = GatedMacAttachmentHandler(url: source)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [a, b]),
            defaults: defaults(),
            cloudSyncHandler: handler
        )
        await model.reload()

        let pendingA = Task { @MainActor in await model.beginEditing(a.id) }
        await handler.waitUntilPreparationStarts()
        let openedB = await model.beginEditing(b.id)
        XCTAssertTrue(openedB)
        model.cancelEditing()
        await handler.releasePreparation()

        let openedA = await pendingA.value
        XCTAssertFalse(openedA)
        XCTAssertNil(model.editingID)
    }

    @MainActor
    func testRepeatedOpeningOfTheSameSnipOpensItOnce() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("repeated-edit.md")
        try Data("Attachment".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let addedResult = try await repository.add(
            content: "Edit me",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let a = try XCTUnwrap(addedResult)
        let attachment = try XCTUnwrap(a.attachments.first)
        try FileManager.default.removeItem(at: repository.attachmentURL(for: attachment))
        let handler = GatedMacAttachmentHandler(url: source)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [a]),
            defaults: defaults(),
            cloudSyncHandler: handler
        )
        await model.reload()

        let first = Task { @MainActor in await model.beginEditing(a.id) }
        await handler.waitUntilPreparationStarts()
        let second = Task { @MainActor in await model.beginEditing(a.id) }
        await handler.waitUntilPreparationStarts(count: 2)
        await handler.releasePreparation()

        let openedFirst = await first.value
        let openedSecond = await second.value
        XCTAssertTrue(openedFirst)
        XCTAssertTrue(openedSecond)
        XCTAssertEqual(model.editingID, a.id)
    }

    @MainActor
    func testRetryingAnEditAfterTheViewChangedOpensIt() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("retried-edit.md")
        try Data("Attachment".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let addedResult = try await repository.add(
            content: "Edit me",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let a = try XCTUnwrap(addedResult)
        let attachment = try XCTUnwrap(a.attachments.first)
        try FileManager.default.removeItem(at: repository.attachmentURL(for: attachment))
        let handler = GatedMacAttachmentHandler(url: source)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [a]),
            defaults: defaults(),
            cloudSyncHandler: handler
        )
        await model.reload()
        model.enterSearch()
        model.query = "Edit"

        let first = Task { @MainActor in await model.beginEditing(a.id) }
        await handler.waitUntilPreparationStarts()
        model.query = "Edit me"
        let second = Task { @MainActor in await model.beginEditing(a.id) }
        await handler.waitUntilPreparationStarts(count: 2)

        await handler.releaseNextPreparation()
        let openedFirst = await first.value
        XCTAssertFalse(openedFirst)
        await handler.releaseNextPreparation()
        let openedSecond = await second.value
        XCTAssertTrue(openedSecond)
        XCTAssertEqual(model.editingID, a.id)
    }

    @MainActor
    func testSupersededOpeningFailureLeavesTheNewerEditAlone() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("failed-edit.md")
        try Data("Attachment".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let addedResult = try await repository.add(
            content: "Edit me first",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let a = try XCTUnwrap(addedResult)
        let attachment = try XCTUnwrap(a.attachments.first)
        try FileManager.default.removeItem(at: repository.attachmentURL(for: attachment))
        let b = Snip(content: "Text only", origin: .quickEntry)
        let handler = GatedMacAttachmentHandler(url: source)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [a, b]),
            defaults: defaults(),
            cloudSyncHandler: handler
        )
        await model.reload()

        let pendingA = Task { @MainActor in await model.beginEditing(a.id) }
        await handler.waitUntilPreparationStarts()
        let openedB = await model.beginEditing(b.id)
        XCTAssertTrue(openedB)
        await handler.failPreparation(CocoaError(.fileReadUnknown))

        let openedA = await pendingA.value
        XCTAssertFalse(openedA)
        XCTAssertEqual(model.editingID, b.id)
        XCTAssertNil(model.presentedError)
        XCTAssertNil(model.latestFailure)
        XCTAssertNil(model.dialogFailure)
    }

    @MainActor
    func testSaveWhoseEditEndedWhileWaitingWritesNothing() async throws {
        let edited = Snip(content: "Draft", origin: .quickEntry)
        var finished = Snip(content: "Finished", origin: .quickEntry)
        finished.isDone = true
        let library = InMemorySnipLibrary(snips: [edited, finished], suspendsFirstCommand: true)
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        let opened = await model.beginEditing(edited.id)
        XCTAssertTrue(opened)
        let session = try XCTUnwrap(model.inlineEditSessionID)

        let holder = Task { @MainActor in await model.setDoneNow(false, ids: [finished.id]) }
        await library.waitUntilFirstCommandStarts()
        let save = Task { @MainActor in await model.saveInlineEdit(content: "Late", in: session) }
        while !model.isSavingInlineEdit { await Task.yield() }
        // Stands in for a refresh that ends the edit while the save waits for the command lock.
        model.apply(SnipLibrarySnapshot(
            snips: model.snips.filter { $0.id != edited.id },
            lists: model.lists
        ))
        XCTAssertNil(model.editingID)

        await library.resumeFirstCommand()
        await holder.value
        let saved = await save.value
        XCTAssertFalse(saved)
        let content = await library.snapshot(sortedBy: .chronological).snips
            .first { $0.id == edited.id }?.content
        XCTAssertEqual(content, "Draft")
    }
}

private actor GatedMacAttachmentHandler: OptionalCloudSyncHandling {
    private let url: URL
    private var preparationCount = 0
    private var preparationContinuations: [CheckedContinuation<URL, Error>] = []

    init(url: URL) { self.url = url }

    func syncWhenPossible() async {}
    func isCloudSyncActive() async throws -> Bool { true }
    func syncedAttachmentStates() async throws -> [UUID: SyncedAttachmentTransferState] { [:] }

    func prepareSyncedAttachment(
        _ id: UUID,
        for use: SyncedAttachmentUse
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            preparationContinuations.append(continuation)
            preparationCount += 1
        }
    }


    func waitUntilPreparationStarts(count: Int = 1) async {
        while preparationCount < count { await Task.yield() }
    }

    func releasePreparation() {
        preparationContinuations.forEach { $0.resume(returning: url) }
        preparationContinuations.removeAll()
    }

    func releaseNextPreparation() {
        guard !preparationContinuations.isEmpty else { return }
        preparationContinuations.removeFirst().resume(returning: url)
    }

    func failPreparation(_ error: any Error) {
        preparationContinuations.forEach { $0.resume(throwing: error) }
        preparationContinuations.removeAll()
    }
}
