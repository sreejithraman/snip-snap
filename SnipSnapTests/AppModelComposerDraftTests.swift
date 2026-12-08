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
    func testCancelledScreenCaptureRemovesTheTemporaryFile() throws {
        let store = ComposerDraftStore(defaults: defaults(), textDefaultsKey: "capture-draft")
        let url = store.stageScreenCapture()
        try Data("partial".utf8).write(to: url)

        store.finishScreenCapture(url, in: SnipList.inboxID, succeeded: false)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(store.draft(for: SnipList.inboxID).attachments.isEmpty)
    }

    @MainActor
    func testCompletedScreenCaptureJoinsTheDraftAndClearsWithIt() throws {
        let store = ComposerDraftStore(defaults: defaults(), textDefaultsKey: "capture-draft")
        let url = store.stageScreenCapture()
        try Data("image".utf8).write(to: url)

        store.finishScreenCapture(url, in: SnipList.inboxID, succeeded: true)
        XCTAssertEqual(store.draft(for: SnipList.inboxID).attachments, [url])

        store.clear(listID: SnipList.inboxID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor
    func testComposerDraftKeepsNewAttachmentsWhenAnEarlierSaveFinishes() throws {
        let store = ComposerDraftStore(defaults: defaults(), textDefaultsKey: "drafts")
        let listID = UUID()
        let first = URL(fileURLWithPath: "/tmp/first.md")
        let second = URL(fileURLWithPath: "/tmp/second.md")
        store.setText("First draft", for: listID)
        store.add([first], to: listID)
        let snapshot = store.beginSave(listID: listID)

        store.setText("New draft", for: listID)
        store.add([second], to: listID)
        store.finishSave(snapshot, saved: true)

        XCTAssertEqual(
            store.draft(for: listID),
            ComposerDraft(text: "New draft", attachments: [second])
        )
    }

    @MainActor
    func testComposerDraftFlushPersistsTheCurrentInMemoryText() throws {
        let defaults = defaults()
        let listID = UUID()
        let firstStore = ComposerDraftStore(defaults: defaults, textDefaultsKey: "drafts")
        firstStore.setText("Current draft", for: listID)

        firstStore.flushText()

        let reopenedStore = ComposerDraftStore(defaults: defaults, textDefaultsKey: "drafts")
        XCTAssertEqual(reopenedStore.draft(for: listID).text, "Current draft")
    }

    @MainActor
    func testComposerDraftScopesKeepInboxTextSeparateAcrossReopen() {
        let defaults = defaults()
        let first = ComposerDraftStore(
            defaults: defaults, textDefaultsKey: "drafts", scope: "account-a"
        )
        first.setText("Account A", for: SnipList.inboxID)
        first.switchScope(to: "account-b")
        XCTAssertEqual(first.draft(for: SnipList.inboxID).text, "")
        first.setText("Account B", for: SnipList.inboxID)
        first.flushText()
        first.switchScope(to: "account-a")
        XCTAssertEqual(first.draft(for: SnipList.inboxID).text, "Account A")

        let reopened = ComposerDraftStore(
            defaults: defaults, textDefaultsKey: "drafts", scope: "account-b"
        )
        XCTAssertEqual(reopened.draft(for: SnipList.inboxID).text, "Account B")
    }

    /// Builds before 0.6.0 beta 112 kept drafts under the unscoped key, and 0.6.0 moved them on
    /// launch. A dictionary still there is ignored and left in place.
    @MainActor
    func testComposerDraftStoreIgnoresAndKeepsAnUnscopedDraftDictionary() {
        let defaults = defaults()
        let unscoped = [SnipList.inboxID.uuidString: "Existing draft"]
        defaults.set(unscoped, forKey: "drafts")
        let store = ComposerDraftStore(
            defaults: defaults, textDefaultsKey: "drafts", scope: "account-a"
        )
        XCTAssertEqual(store.draft(for: SnipList.inboxID).text, "")
        XCTAssertTrue(store.unattributedLegacyDrafts().isEmpty)
        XCTAssertEqual(defaults.dictionary(forKey: "drafts") as? [String: String], unscoped)
    }

    @MainActor
    func testUnattributedLegacyDraftCanBeMovedToCurrentInboxExplicitly() async {
        let defaults = defaults()
        let formerListID = UUID()
        // 0.6.0 moved unscoped drafts into this scope; they stay until the user moves them.
        let legacyDrafts = ComposerDraftStore(
            defaults: defaults, textDefaultsKey: AppModel.listDraftsDefaultsKey,
            scope: ComposerDraftStore.unattributedLegacyScope
        )
        legacyDrafts.setText("Old unsent idea", for: formerListID)
        legacyDrafts.flushText()
        let model = AppModel(
            library: InMemorySnipLibrary(snips: []), defaults: defaults,
            recoveryScope: SnipRecoveryScope("current-account")
        )
        await model.reload()

        XCTAssertEqual(model.needsAttentionCount, 1)
        XCTAssertEqual(model.unattributedLegacyDrafts.first?.text, "Old unsent idea")
        XCTAssertEqual(model.composerDraft(for: SnipList.inboxID).text, "")

        model.moveUnattributedLegacyDraftToInbox(formerListID)
        XCTAssertEqual(model.composerDraft(for: SnipList.inboxID).text, "Old unsent idea")
        XCTAssertEqual(model.needsAttentionCount, 0)
        XCTAssertTrue(model.unattributedLegacyDrafts.isEmpty)
    }

    @MainActor
    func testCheckedStartupReloadRecoversScopedDraftForDeletedList() async {
        let defaults = defaults()
        let missingListID = UUID()
        let draftStore = ComposerDraftStore(
            defaults: defaults, textDefaultsKey: AppModel.listDraftsDefaultsKey,
            scope: "account-a"
        )
        draftStore.setText("Draft from deleted list", for: missingListID)
        draftStore.flushText()
        let model = AppModel(
            library: InMemorySnipLibrary(snips: []), defaults: defaults,
            recoveryScope: SnipRecoveryScope("account-a")
        )
        await model.reload()
        XCTAssertEqual(model.composerDraft(for: missingListID).text, "")
        XCTAssertEqual(model.composerDraft(for: SnipList.inboxID).text,
                       "Draft from deleted list")
        let reopenedDrafts = ComposerDraftStore(
            defaults: defaults, textDefaultsKey: AppModel.listDraftsDefaultsKey,
            scope: "account-a"
        )
        XCTAssertEqual(reopenedDrafts.draft(for: SnipList.inboxID).text,
                       "Draft from deleted list")
    }

    @MainActor
    func testDeletedListComposerKeepsTheDraftAnAgentMovedToInbox() async throws {
        let research = SnipList(id: UUID(), name: "Research", systemImage: "folder", position: 1)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [], lists: [.inbox, research]),
            defaults: defaults()
        )
        await model.reload()
        model.saveComposerText("Moved by an agent", for: research.id)
        let researchRevision = try await cliDraftRevision("Research", in: model)
        let inboxRevision = try await cliDraftRevision("Inbox", in: model)
        _ = try await model.handleCLIRequest(SnipCLIRequest(
            action: .extended(.data(.moveDraft(
                list: "Research", destination: "Inbox",
                expectedRevision: researchRevision,
                expectedDestinationRevision: inboxRevision
            ))),
            scopeToken: model.cliScopeToken
        ))
        XCTAssertEqual(model.composerDraft(for: SnipList.inboxID).text, "Moved by an agent")

        await model.deleteList(research)
        XCTAssertFalse(model.lists.contains(where: { $0.id == research.id }))
        model.saveComposerText("Typed after the deletion", for: research.id)

        XCTAssertEqual(model.composerDraft(for: SnipList.inboxID).text,
                       "Moved by an agent\n\nTyped after the deletion")
    }

    @MainActor
    func testListThatLeavesAgainDoesNotReplaceItsEarlierInboxRedirection() async {
        let research = SnipList(id: UUID(), name: "Research", systemImage: "folder", position: 1)
        let scope = SnipRecoveryScope("same-account")
        let withResearch = InMemorySnipLibrary(snips: [], lists: [.inbox, research])
        let withoutResearch = InMemorySnipLibrary(snips: [], lists: [.inbox])
        let model = AppModel(library: withResearch, defaults: defaults(), recoveryScope: scope)
        await model.reload()
        model.saveComposerText("Research draft", for: research.id)

        await model.replaceLibrary(withoutResearch, recoveryScope: scope)
        XCTAssertEqual(model.composerDraft(for: SnipList.inboxID).text, "Research draft")
        await model.replaceLibrary(withResearch, recoveryScope: scope)
        XCTAssertTrue(model.lists.contains(where: { $0.id == research.id }))
        XCTAssertEqual(model.composerDraft(for: research.id).text, "")
        await model.replaceLibrary(withoutResearch, recoveryScope: scope)
        model.saveComposerText("Typed after it left again", for: research.id)

        XCTAssertEqual(model.composerDraft(for: SnipList.inboxID).text,
                       "Research draft\n\nTyped after it left again")
    }

    @MainActor
    private func cliDraftRevision(_ list: String, in model: AppModel) async throws -> String {
        let receipt = try await model.handleCLIRequest(SnipCLIRequest(
            action: .extended(.data(.showDraft(list: list))),
            scopeToken: model.cliScopeToken
        ))
        guard case .data(let result) = receipt.extendedResult else {
            XCTFail("Expected a draft result")
            return ""
        }
        return try XCTUnwrap(result.drafts?.first?.revision)
    }

    @MainActor
    func testComposerRejectsQueuedSendAfterSameScopeLibraryReplacement() async throws {
        let root = try storeURL().deletingLastPathComponent()
        let original = try JSONSnipLibrary(fileURL: root.appendingPathComponent("original.json"))
        let workUpdate = try await original.perform(
            .createList(name: "Work", systemImage: "folder", color: nil), sortedBy: .chronological
        )
        let work = try XCTUnwrap(workUpdate.snapshot.lists.first { $0.name == "Work" })
        // The replacement starts as a copy of the library with Work, so the list ID matches.
        let replacementURL = root.appendingPathComponent("replacement.json")
        try FileManager.default.copyItem(at: root.appendingPathComponent("original.json"), to: replacementURL)
        let added = try await original.add(content: "Pending delete", origin: .quickEntry)
        let snip = try XCTUnwrap(added)
        let replacement = try JSONSnipLibrary(fileURL: replacementURL)
        let gatedActions = GatedDiscardUserActions(base: userActions(for: original))
        let model = AppModel(library: original, defaults: defaults(), userActions: gatedActions)
        await model.reload()
        model.selection = [snip.id]
        await model.deleteSelectionNow()
        model.saveComposerText("Queued Inbox draft", for: SnipList.inboxID)
        let revision = model.libraryRevision
        let replace = Task { @MainActor in await model.replaceLibrary(replacement, recoveryScope: nil) }
        await gatedActions.waitUntilDiscardStarts()
        var didStartSend = false
        let send = Task { @MainActor in
            didStartSend = true
            return await model.saveComposerDraft(
                content: "Queued Inbox draft", listID: SnipList.inboxID,
                destinationListID: work.id, expectedLibraryRevision: revision
            )
        }
        let started = await waitUntil { didStartSend }
        XCTAssertTrue(started)
        await gatedActions.resumeDiscard()
        await replace.value
        let saved = await send.value
        XCTAssertFalse(saved)
        XCTAssertTrue(model.snips.isEmpty)
        XCTAssertEqual(model.composerDraftScope, "local")
        XCTAssertEqual(model.composerDraft(for: SnipList.inboxID).text, "Queued Inbox draft")
    }

    @MainActor
    func testComposerRejectsOpeningRevisionAfterSameScopeReplacementWithRetainedLists() async {
        let work = SnipList(id: UUID(), name: "Work", systemImage: "folder", position: 1)
        let lists: [SnipList] = [.inbox, work]
        let model = AppModel(library: InMemorySnipLibrary(snips: [], lists: lists), defaults: defaults())
        await model.reload()
        model.saveComposerText("Old Inbox draft", for: SnipList.inboxID)
        let revision = model.libraryRevision
        await model.replaceLibrary(InMemorySnipLibrary(snips: [], lists: lists), recoveryScope: nil)

        let staleSaved = await model.saveComposerDraft(
            content: "Old Inbox draft", listID: SnipList.inboxID, destinationListID: work.id,
            expectedLibraryRevision: revision
        )
        XCTAssertFalse(staleSaved)
        XCTAssertTrue(model.snips.isEmpty)
        XCTAssertEqual(model.composerDraft(for: SnipList.inboxID).text, "Old Inbox draft")
        let currentSaved = await model.saveComposerDraft(
            content: "Old Inbox draft", listID: SnipList.inboxID, destinationListID: work.id,
            expectedLibraryRevision: model.libraryRevision
        )
        XCTAssertTrue(currentSaved)
        XCTAssertEqual(model.snips.first?.listID, work.id)
    }

    @MainActor
    func testComposerCanSendToAnotherListWithoutReplacingItsDraftOrChangingLists() async throws {
        let url = try storeURL()
        let model = AppModel(library: try JSONSnipLibrary(fileURL: url), defaults: defaults())
        await model.reload()
        let created = await model.createList(name: "Work", systemImage: "list.bullet")
        XCTAssertTrue(created)
        let work = try XCTUnwrap(model.lists.first { $0.name == "Work" })
        model.saveComposerText("Work draft to keep", for: work.id)
        model.selectList(.inbox)
        model.saveComposerText("Route this draft", for: SnipList.inboxID)
        let attachment = url.deletingLastPathComponent().appendingPathComponent("draft.txt")
        try Data("Attached text".utf8).write(to: attachment)
        model.addDraftAttachments([attachment], to: SnipList.inboxID)

        let saved = await model.saveComposerDraft(
            content: "Route this draft", listID: SnipList.inboxID, destinationListID: work.id
        )

        XCTAssertTrue(saved)
        let snip = try XCTUnwrap(model.snips.first { $0.content == "Route this draft" })
        XCTAssertEqual(snip.listID, work.id)
        XCTAssertEqual(snip.attachments.map(\.fileName), ["draft.txt"])
        XCTAssertEqual(model.activeListID, SnipList.inboxID)
        XCTAssertEqual(model.composerDraft(for: SnipList.inboxID), ComposerDraft())
        XCTAssertEqual(model.composerDraft(for: work.id).text, "Work draft to keep")
    }

    @MainActor
    func testComposerDraftReplacementKeepsTemporaryFilesReferencedByOtherDraftsAndActiveSaves() throws {
        let directory = try storeURL().deletingLastPathComponent()
        let retained = directory.appendingPathComponent("retained.txt")
        let shared = directory.appendingPathComponent("shared.txt")
        let saving = directory.appendingPathComponent("saving.txt")
        let omitted = directory.appendingPathComponent("omitted.txt")
        let bytes = Data("Temporary draft bytes".utf8)
        for url in [retained, shared, saving, omitted] {
            try bytes.write(to: url)
        }
        let store = ComposerDraftStore(defaults: defaults(), textDefaultsKey: "drafts")
        let listID = UUID()
        let otherListID = UUID()
        store.addTemporary(saving, to: listID)
        let snapshot = store.beginSave(listID: listID)
        for url in [retained, shared, omitted] {
            store.addTemporary(url, to: listID)
        }
        store.add([shared], to: otherListID)

        store.replaceAttachments([retained], for: listID)

        XCTAssertEqual(store.draft(for: listID).attachments, [retained])
        XCTAssertFalse(FileManager.default.fileExists(atPath: omitted.path))
        for url in [retained, shared, saving] {
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        store.finishSave(snapshot, saved: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saving.path))
        store.clear(listID: otherListID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.path))
        XCTAssertEqual(try Data(contentsOf: retained), bytes)
        store.clear(listID: listID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: retained.path))
    }

    @MainActor
    func testComposerDraftRetainsTemporaryFilesUntilAnActiveSaveFinishes() throws {
        let directory = try storeURL().deletingLastPathComponent()
        let temporary = directory.appendingPathComponent("capture.png")
        try Data([1, 2, 3]).write(to: temporary)
        let store = ComposerDraftStore(defaults: defaults(), textDefaultsKey: "drafts")
        let listID = UUID()
        store.addTemporary(temporary, to: listID)
        let snapshot = store.beginSave(listID: listID)

        store.clear(listID: listID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporary.path))

        store.finishSave(snapshot, saved: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
    }
}
