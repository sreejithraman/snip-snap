import Foundation
import SnipSnapCore
import XCTest
@testable import SnipSnapiOS

@MainActor
final class IOSSnipEditorDraftTests: IOSModelTestCase {
    func testOpenPickerBlocksDismissSaveAndBeginningAnotherEdit() async throws {
        for source in [AttachmentSource.files, .photos, .camera] {
            let first = Snip(content: "First", origin: .quickEntry)
            let second = Snip(content: "Second", origin: .quickEntry)
            let model = makeModel(library: ModelTestLibrary(snips: [first, second]))
            await model.load()
            let draft = try beginEditing(first, in: model)
            XCTAssertTrue(draft.canDismiss)
            XCTAssertTrue(draft.canSave)

            draft.presentAttachmentPicker(source)

            XCTAssertFalse(draft.canDismiss, "\(source)")
            XCTAssertFalse(draft.canSave, "\(source)")
            XCTAssertFalse(model.beginInlineSnipEdit(second), "\(source)")
            XCTAssertFalse(model.beginInlineSnipEdit(first), "\(source)")
            model.cancelInlineSnipEdit()
            XCTAssertTrue(model.snipEditorDraft === draft, "\(source)")

            draft.dismissAttachmentPicker(source)

            XCTAssertTrue(draft.canDismiss, "\(source)")
            XCTAssertTrue(draft.canSave, "\(source)")
            XCTAssertTrue(model.beginInlineSnipEdit(first), "\(source)")
            XCTAssertTrue(model.snipEditorDraft === draft, "\(source)")
            model.cancelInlineSnipEdit()
            XCTAssertNil(model.snipEditorDraft, "\(source)")
        }
    }

    /// The camera can't redraw for a new size, so a layout swap rebuilds it. Other pickers and the draft stay.
    func testLayoutSwapRebuildsOnlyTheCamera() async throws {
        let snip = Snip(content: "Saved", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        draft.content = "Saved, edited"

        for source in [AttachmentSource.files, .photos] {
            draft.presentAttachmentPicker(source)
            let identity = draft.cameraIdentity
            draft.layoutDidSwap()
            XCTAssertEqual(draft.cameraIdentity, identity, "\(source)")
            XCTAssertEqual(draft.presentedPicker, source, "\(source)")
            draft.dismissAttachmentPicker(source)
        }

        draft.presentAttachmentPicker(.camera)
        let identity = draft.cameraIdentity
        draft.layoutDidSwap()
        XCTAssertNotEqual(draft.cameraIdentity, identity)
        XCTAssertEqual(draft.presentedPicker, .camera)
        XCTAssertEqual(draft.content, "Saved, edited")
        XCTAssertTrue(model.snipEditorDraft === draft)
    }

    func testUnchangedDraftGivesWayToAnotherSnipButEditedDraftStays() async throws {
        let first = Snip(content: "First", origin: .quickEntry)
        let second = Snip(content: "Second", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [first, second]))
        await model.load()
        let firstDraft = try beginEditing(first, in: model)
        let requests = model.snipEditorFocusRequest

        XCTAssertTrue(model.beginInlineSnipEdit(second))
        let secondDraft = try XCTUnwrap(model.snipEditorDraft)
        XCTAssertFalse(secondDraft === firstDraft)
        XCTAssertEqual(secondDraft.original.id, second.id)
        XCTAssertEqual(model.snipEditorFocusRequest, requests + 1)

        secondDraft.content += " edited"
        XCTAssertTrue(secondDraft.hasChanges)
        XCTAssertFalse(model.beginInlineSnipEdit(first))
        XCTAssertTrue(model.snipEditorDraft === secondDraft)

        XCTAssertTrue(model.beginInlineSnipEdit(second), "Reopening the same snip keeps its edits")
        XCTAssertTrue(model.snipEditorDraft === secondDraft)
        XCTAssertEqual(model.snipEditorFocusRequest, requests + 2)
        model.cancelInlineSnipEdit()
        XCTAssertNil(model.snipEditorDraft)
    }

    func testEditedSnipStaysVisibleWhenTheCompletionFilterHidesIt() async throws {
        let done = Snip(content: "Done snip", origin: .quickEntry, isDone: true)
        let open = Snip(content: "Open snip", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [done, open]))
        await model.load()
        model.completionFilter = .notDone
        XCTAssertFalse(model.visibleSnips.contains { $0.id == done.id })

        XCTAssertTrue(model.beginInlineSnipEditFromSearch(done))
        XCTAssertEqual(Set(model.visibleSnips.map(\.id)), [done.id, open.id])

        model.cancelInlineSnipEdit()
        XCTAssertEqual(model.visibleSnips.map(\.id), [open.id])
    }

    func testUnchangedEditGivesWayToListActionsButAnEditWithChangesHoldsThem() async throws {
        let first = Snip(content: "First", origin: .quickEntry)
        let second = Snip(content: "Second", origin: .agent)
        let model = makeModel(library: ModelTestLibrary(snips: [first, second]))
        await model.load()
        model.sortMode = .manual

        _ = try beginEditing(first, in: model)
        XCTAssertFalse(model.holdsSnipEdit)
        model.originFilter = .human
        XCTAssertEqual(model.originFilter, .human)
        XCTAssertNil(model.snipEditorDraft)
        model.originFilter = .all

        _ = try beginEditing(first, in: model)
        let limit = model.doneLimit == .ten ? SnipDoneLimit.fifty : .ten
        model.setDoneLimit(limit)
        XCTAssertEqual(model.doneLimit, limit)
        XCTAssertNil(model.snipEditorDraft)

        _ = try beginEditing(first, in: model)
        model.setDoneWindow(.today)
        XCTAssertEqual(model.doneWindow, .today)
        XCTAssertNil(model.snipEditorDraft)
        model.setDoneWindow(.anyTime)

        _ = try beginEditing(first, in: model)
        model.setDoneSectionCollapsed(true, in: SnipList.inboxID)
        XCTAssertNil(model.snipEditorDraft)
        model.setDoneSectionCollapsed(false, in: SnipList.inboxID)

        _ = try beginEditing(first, in: model)
        let order = model.visibleSnips.map(\.id)
        let reordered = await model.placeVisibleSnips(Array(order.reversed()))
        XCTAssertTrue(reordered)
        XCTAssertNil(model.snipEditorDraft)

        let draft = try beginEditing(first, in: model)
        draft.content = "First, edited"
        XCTAssertTrue(model.holdsSnipEdit)
        XCTAssertFalse(model.yieldUnchangedSnipEdit())
        model.originFilter = .agent
        XCTAssertEqual(model.originFilter, .all)
        XCTAssertTrue(model.snipEditorDraft === draft)
    }

    func testReplaceTargetSurvivesTheClosedPickerAndUsesTheFirstPickedFile() async throws {
        let existingID = UUID()
        let attachment = try testAttachment(id: existingID, fileName: "existing.txt")
        let snip = Snip(content: "Files", origin: .quickEntry, attachments: [attachment])
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        defer { draft.discard() }
        try await stage(makeSourceFile("added.txt"), in: draft, using: model)
        let added = try XCTUnwrap(draft.attachments.last)
        let addedURL = try XCTUnwrap(added.url)

        draft.presentAttachmentPicker(.files, replacing: existingID)
        draft.dismissAttachmentPicker(.files)
        let picked = try [makeSourceFile("first-pick.txt"), makeSourceFile("second-pick.txt")]
        draft.stage(.success(picked), using: model)
        await waitUntilStagingStops(draft)

        XCTAssertEqual(draft.attachments.map(\.id), [existingID, added.id])
        XCTAssertEqual(draft.attachments[0].source, .replacement(attachmentID: existingID))
        XCTAssertEqual(draft.attachments[0].fileName, "first-pick.txt")
        XCTAssertNotNil(draft.attachments[0].url)
        XCTAssertEqual(draft.attachments[1], added)
        XCTAssertFalse(draft.attachments.contains { $0.fileName == "second-pick.txt" })

        draft.presentAttachmentPicker(.files, replacing: added.id)
        draft.dismissAttachmentPicker(.files)
        let replacement = try makeSourceFile("replacement.txt")
        draft.stage(.success([replacement]), using: model)
        await waitUntilStagingStops(draft)

        XCTAssertEqual(draft.attachments.map(\.id), [existingID, added.id])
        XCTAssertEqual(draft.attachments[1].source, .added)
        XCTAssertEqual(draft.attachments[1].fileName, "replacement.txt")
        XCTAssertNotEqual(draft.attachments[1].url, addedURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: addedURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: addedURL.deletingLastPathComponent().path))
        XCTAssertTrue(draft.canDismiss)
    }

    func testCancelledFilesPickPresentsNoErrorAndAppendsTheNextFile() async throws {
        let existingID = UUID()
        let attachment = try testAttachment(id: existingID, fileName: "existing.txt")
        let snip = Snip(content: "Files", origin: .quickEntry, attachments: [attachment])
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        defer { draft.discard() }
        let existing = try XCTUnwrap(draft.attachments.first)

        draft.presentAttachmentPicker(.files, replacing: existingID)
        draft.dismissAttachmentPicker(.files)
        draft.stage(.failure(CocoaError(.userCancelled)), using: model)

        XCTAssertNil(model.latestFailure)
        XCTAssertTrue(draft.canDismiss)
        try await stage(makeSourceFile("appended.txt"), in: draft, using: model)
        XCTAssertEqual(draft.attachments.count, 2)
        XCTAssertEqual(draft.attachments[0], existing)
        XCTAssertEqual(draft.attachments[1].source, .added)
        XCTAssertEqual(draft.attachments[1].fileName, "appended.txt")
    }

    func testFailedFilesPickPresentsAnImportError() async throws {
        let snip = Snip(content: "Files", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        defer { draft.discard() }

        draft.presentAttachmentPicker(.files)
        draft.dismissAttachmentPicker(.files)
        draft.stage(.failure(CocoaError(.fileReadNoPermission)), using: model)

        XCTAssertEqual(model.latestFailure?.operation, "attachment.import_select")
        XCTAssertTrue(draft.attachments.isEmpty)
        XCTAssertTrue(draft.canDismiss)
    }

    func testStopImportAddsNothingAndRemovesItsBatch() async throws {
        let snip = Snip(content: "Files", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        defer { draft.discard() }
        try await stage(makeSourceFile("kept.txt"), in: draft, using: model)
        let kept = try XCTUnwrap(draft.attachments.first)
        let stagingDirectory = try draftStagingDirectory(of: kept)
        let keptBatches = try FileManager.default.contentsOfDirectory(atPath: stagingDirectory.path)

        // Staging runs on the main actor, so it can't start before the stop.
        let stopped = try makeSourceFile("stopped.txt")
        draft.stageMedia(.files([stopped]), using: model)
        XCTAssertTrue(draft.isStaging)
        XCTAssertFalse(draft.canDismiss)
        draft.stopImport()
        await waitUntilStagingStops(draft)

        XCTAssertEqual(draft.attachments, [kept])
        XCTAssertNil(model.latestFailure)
        XCTAssertTrue(draft.canDismiss)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stagingDirectory.path), keptBatches)
    }

    func testMultiItemPastePendsEachAttachmentAndStoppingItKeepsTheDraft() async throws {
        let snip = Snip(content: "Body", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        defer { draft.discard() }
        try await stage(makeSourceFile("kept.txt"), in: draft, using: model)
        let kept = try XCTUnwrap(draft.attachments.first)
        let stagingDirectory = try draftStagingDirectory(of: kept)
        let keptBatches = try FileManager.default.contentsOfDirectory(atPath: stagingDirectory.path)
        let photo = try makeSourceFile("photo.png")
        let held = HeldPastedPhoto(photo)
        addTeardownBlock { held.release() }

        draft.stagePastedAttachments(
            [NSItemProvider(object: "hello " as NSString), try XCTUnwrap(NSItemProvider(contentsOf: photo)), held.provider],
            at: NSRange(location: 4, length: 0), using: model
        )
        XCTAssertEqual(draft.pendingAttachments?.progress, [nil, nil], "Pasted text isn't pending")
        XCTAssertNil(draft.pendingReplacementID)

        await fulfillment(of: [held.didStart], timeout: TestReadiness.timeout)
        draft.stopImport()
        await waitUntilStagingStops(draft)
        XCTAssertNil(draft.pendingAttachments)
        XCTAssertEqual(draft.content, "Body")
        XCTAssertEqual(draft.attachments, [kept])
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: stagingDirectory.path), keptBatches,
            "The photo staged before the stop is removed"
        )
        XCTAssertNil(model.latestFailure, "Stopping isn't an error")
        XCTAssertTrue(draft.canDismiss)
    }

    func testPendingThumbnailShowsProgressThenBecomesTheStagedAttachment() async throws {
        let (draft, model, held) = try await beginHeldEditing()
        defer { draft.discard() }

        draft.stageMedia(.files([try makeSourceFile("added.txt")]), using: model)
        let holding = await TestReadiness.wait { held.isHolding }
        XCTAssertTrue(holding)
        let pending = try XCTUnwrap(draft.pendingAttachments)
        XCTAssertEqual(pending.progress, [nil])
        XCTAssertNil(draft.pendingReplacementID)
        XCTAssertTrue(draft.attachments.isEmpty)

        held.pending?.report(0.4, forItemAt: 0)
        XCTAssertEqual(pending.progress, [0.4])

        held.release()
        await waitUntilStagingStops(draft)
        XCTAssertNil(draft.pendingAttachments)
        XCTAssertEqual(draft.attachments.map(\.fileName), ["added.txt"])
        XCTAssertNil(model.latestFailure)
    }

    func testPendingReplacementStandsInForTheAttachmentItReplaces() async throws {
        let (draft, model, held) = try await beginHeldEditing()
        defer { draft.discard() }
        draft.stageMedia(.files([try makeSourceFile("original.txt")]), using: model)
        var holding = await TestReadiness.wait { held.isHolding }
        XCTAssertTrue(holding)
        held.release()
        await waitUntilStagingStops(draft)
        let original = try XCTUnwrap(draft.attachments.first)

        draft.presentAttachmentPicker(.files, replacing: original.id)
        draft.dismissAttachmentPicker(.files)
        draft.stageMedia(.files([try makeSourceFile("replacement.txt")]), using: model)
        holding = await TestReadiness.wait { held.isHolding }
        XCTAssertTrue(holding)
        XCTAssertEqual(draft.pendingReplacementID, original.id)
        XCTAssertEqual(draft.pendingAttachments?.progress.count, 1)

        held.release()
        await waitUntilStagingStops(draft)
        XCTAssertNil(draft.pendingReplacementID)
        XCTAssertEqual(draft.attachments.map(\.fileName), ["replacement.txt"])
    }

    func testStoppedOrFailedImportLeavesNoPendingThumbnail() async throws {
        let (draft, model, held) = try await beginHeldEditing()
        defer { draft.discard() }

        draft.stageMedia(.files([try makeSourceFile("stopped.txt")]), using: model)
        var holding = await TestReadiness.wait { held.isHolding }
        XCTAssertTrue(holding)
        draft.stopImport()
        await waitUntilStagingStops(draft)
        XCTAssertNil(draft.pendingAttachments)
        XCTAssertTrue(draft.attachments.isEmpty)
        XCTAssertNil(model.latestFailure, "Stopping isn't an error")

        draft.stageMedia(.files([try makeSourceFile("failing.txt")]), using: model)
        holding = await TestReadiness.wait { held.isHolding }
        XCTAssertTrue(holding)
        draft.stopImport()
        held.fail(CocoaError(.fileReadNoPermission))
        await waitUntilStagingStops(draft)
        XCTAssertNil(draft.pendingAttachments)
        XCTAssertTrue(draft.attachments.isEmpty)
        XCTAssertNil(model.latestFailure, "A pass that fails while stopping reports nothing")

        draft.stageMedia(.files([try makeSourceFile("failed.txt")]), using: model)
        holding = await TestReadiness.wait { held.isHolding }
        XCTAssertTrue(holding)
        held.fail(CocoaError(.fileReadNoPermission))
        await waitUntilStagingStops(draft)
        XCTAssertNil(draft.pendingAttachments)
        XCTAssertTrue(draft.attachments.isEmpty)
        XCTAssertEqual(model.latestFailure?.operation, "attachment.import_stage")
    }

    func testStagingThatFinishesAfterStopAddsNothingAndRemovesItsFiles() async throws {
        let snip = Snip(content: "Files", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        defer { draft.discard() }
        try await stage(makeSourceFile("kept.txt"), in: draft, using: model)
        let kept = try XCTUnwrap(draft.attachments.first)
        let stagingDirectory = try draftStagingDirectory(of: kept)
        let keptBatches = try FileManager.default.contentsOfDirectory(atPath: stagingDirectory.path)

        draft.mediaStager = { input, root, pending in
            let staged = try await AttachmentMediaStager.stage(input, in: root, reportingTo: pending)
            // Stop lands during the last copy, which can't be interrupted.
            withUnsafeCurrentTask { $0?.cancel() }
            return staged
        }
        try await stage(makeSourceFile("late.txt"), in: draft, using: model)

        XCTAssertNil(draft.pendingAttachments)
        XCTAssertEqual(draft.attachments, [kept])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stagingDirectory.path), keptBatches)
        XCTAssertNil(model.latestFailure)
    }

    func testDiscardDuringStagingAppliesNothingAndRemovesStagedFilesWhenStagingStops() async throws {
        let snip = Snip(content: "Files", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        try await stage(makeSourceFile("kept.txt"), in: draft, using: model)
        let kept = try XCTUnwrap(draft.attachments.first)
        let stagingDirectory = try draftStagingDirectory(of: kept)

        let discarded = try makeSourceFile("discarded.txt")
        draft.stageMedia(.files([discarded]), using: model)
        model.finishInlineSnipEdit(draft)

        XCTAssertNil(model.snipEditorDraft)
        XCTAssertFalse(draft.canDismiss)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingDirectory.path))
        await waitUntilStagingStops(draft)
        XCTAssertEqual(draft.attachments, [kept])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDirectory.path))
    }

    func testDiscardWhileIdleRemovesStagedFilesAtOnce() async throws {
        let snip = Snip(content: "Files", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        try await stage(makeSourceFile("staged.txt"), in: draft, using: model)
        let stagingDirectory = try draftStagingDirectory(of: XCTUnwrap(draft.attachments.first))

        model.cancelInlineSnipEdit()

        XCTAssertNil(model.snipEditorDraft)
        XCTAssertFalse(draft.canDismiss)
        XCTAssertFalse(draft.canSave)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDirectory.path))
    }

    func testDiscardDuringSaveKeepsStagedFilesUntilTheSaveEnds() async throws {
        let snip = Snip(content: "Files", origin: .quickEntry)
        let library = ModelTestLibrary(snips: [snip], suspendsFirstCommand: true)
        let model = makeModel(library: library)
        await model.load()
        let draft = try beginEditing(snip, in: model)
        try await stage(makeSourceFile("saving.txt"), in: draft, using: model)
        let stagedURL = try XCTUnwrap(draft.attachments.first?.url)
        let stagingDirectory = try draftStagingDirectory(of: XCTUnwrap(draft.attachments.first))

        let save = Task { await draft.save(using: model) }
        await library.waitUntilFirstCommandStarts()
        XCTAssertTrue(draft.isSaving)
        model.finishInlineSnipEdit(draft)

        XCTAssertNil(model.snipEditorDraft)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))
        await library.resumeFirstCommand()
        _ = await save.value
        XCTAssertFalse(draft.isSaving)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDirectory.path))
    }

    func testSuccessfulSaveRemovesTheStagingDirectory() async throws {
        let snip = Snip(content: "Files", origin: .quickEntry)
        let library = ModelTestLibrary(snips: [snip])
        let model = makeModel(library: library)
        await model.load()
        let draft = try beginEditing(snip, in: model)
        defer { draft.discard() }
        try await stage(makeSourceFile("saved.txt"), in: draft, using: model)
        let stagedURL = try XCTUnwrap(draft.attachments.first?.url)
        let stagingDirectory = try draftStagingDirectory(of: XCTUnwrap(draft.attachments.first))

        let saved = await draft.save(using: model)

        XCTAssertTrue(saved)
        XCTAssertFalse(draft.isSaving)
        let edit = await library.lastAttachmentEdit
        XCTAssertEqual(edit?.edits, [.added(sourceURL: stagedURL)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDirectory.path))
    }

    func testFailedSaveKeepsStagedFilesForARetry() async throws {
        let snip = Snip(content: "Files", origin: .quickEntry)
        let library = ModelTestLibrary(snips: [snip])
        let model = makeModel(library: library)
        await model.load()
        let draft = try beginEditing(snip, in: model)
        defer { draft.discard() }
        try await stage(makeSourceFile("retry.txt"), in: draft, using: model)
        let stagedURL = try XCTUnwrap(draft.attachments.first?.url)
        // The model still shows the snip, so its save reaches a library that no longer has it.
        _ = try await library.perform(.delete(ids: [snip.id]), sortedBy: .chronological)

        let saved = await draft.save(using: model)

        XCTAssertFalse(saved)
        XCTAssertFalse(draft.isSaving)
        XCTAssertEqual(model.latestFailure?.operation, "snip.edit_attachments")
        XCTAssertTrue(model.snipEditorDraft === draft)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))
        XCTAssertTrue(draft.canSave)
    }

    func testAddedAttachmentPreviewBlocksDismissUntilItCloses() async throws {
        let snip = Snip(content: "Files", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        defer { draft.discard() }
        try await stage(makeSourceFile("first.txt"), in: draft, using: model)
        try await stage(makeSourceFile("second.txt"), in: draft, using: model)
        let first = draft.attachments[0]
        let secondURL = try XCTUnwrap(draft.attachments[1].url)

        draft.previewAttachment(first, using: model)
        XCTAssertFalse(draft.canDismiss)
        _ = await TestReadiness.wait { draft.previewURL != nil }

        XCTAssertEqual(draft.previewURL, first.url)
        XCTAssertFalse(draft.canDismiss)
        XCTAssertFalse(draft.canSave)
        XCTAssertFalse(model.beginInlineSnipEdit(snip))

        draft.pageAttachmentPreview(to: secondURL)
        XCTAssertEqual(draft.previewURL, secondURL)
        XCTAssertFalse(draft.canDismiss)

        draft.dismissAttachmentPreview()
        XCTAssertNil(draft.previewURL)
        XCTAssertTrue(draft.canDismiss)
        XCTAssertTrue(draft.canSave)
    }

    func testPreviewOfARemovedAttachmentShowsNothing() async throws {
        let (model, handler, draft, existing) = try await makeExistingAttachmentEditor()
        defer { draft.discard() }

        draft.previewAttachment(existing, using: model)
        await handler.waitUntilPrepareStarts()
        draft.removeAttachment(id: existing.id)
        await handler.finishPrepare(with: .success(URL(fileURLWithPath: "/tmp/removed-preview.txt")))
        _ = await TestReadiness.wait { draft.canDismiss }

        XCTAssertTrue(draft.canDismiss)
        XCTAssertNil(draft.previewURL)
    }

    func testPreviewOfAReplacedAttachmentShowsNothing() async throws {
        let (model, handler, draft, existing) = try await makeExistingAttachmentEditor()
        defer { draft.discard() }

        draft.presentAttachmentPicker(.files, replacing: existing.id)
        draft.dismissAttachmentPicker(.files)
        draft.previewAttachment(existing, using: model)
        await handler.waitUntilPrepareStarts()
        let replacement = try makeSourceFile("replacement.txt")
        draft.stage(.success([replacement]), using: model)
        await waitUntilStagingStops(draft)
        XCTAssertEqual(draft.attachments.map(\.id), [existing.id])
        XCTAssertEqual(draft.attachments.first?.source, .replacement(attachmentID: existing.id))
        XCTAssertFalse(draft.canDismiss, "The preview is still preparing")
        await handler.finishPrepare(with: .success(URL(fileURLWithPath: "/tmp/replaced-preview.txt")))
        _ = await TestReadiness.wait { draft.canDismiss }

        XCTAssertTrue(draft.canDismiss)
        XCTAssertNil(draft.previewURL)
    }

    func testPreviewOfADiscardedDraftShowsNothing() async throws {
        let (model, handler, draft, existing) = try await makeExistingAttachmentEditor()
        let prepared = URL(fileURLWithPath: "/tmp/discarded-preview.txt")

        draft.previewAttachment(existing, using: model)
        await handler.waitUntilPrepareStarts()
        model.finishInlineSnipEdit(draft)
        await handler.finishPrepare(with: .success(prepared))
        // The preview resumes in the same main-actor job that records the prepared file.
        _ = await TestReadiness.wait { model.attachmentURL(for: existing.id) == prepared }
        await Task.yield()

        XCTAssertEqual(model.attachmentURL(for: existing.id), prepared)
        XCTAssertNil(draft.previewURL)
    }

    func testSecondPreviewWhilePreparingIsIgnored() async throws {
        let (model, handler, draft, existing) = try await makeExistingAttachmentEditor()
        defer { draft.discard() }
        let prepared = URL(fileURLWithPath: "/tmp/first-preview.txt")

        draft.previewAttachment(existing, using: model)
        await handler.waitUntilPrepareStarts()
        draft.previewAttachment(existing, using: model)
        await handler.finishPrepare(with: .success(prepared))
        _ = await TestReadiness.wait { draft.previewURL != nil }

        XCTAssertEqual(draft.previewURL, prepared)
        let prepareCount = await handler.prepareCount()
        XCTAssertEqual(prepareCount, 1)
        draft.dismissAttachmentPreview()
        XCTAssertTrue(draft.canDismiss)
    }

    func testPickedMediaForADiscardedDraftAddsNothing() async throws {
        let snip = Snip(content: "Files", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        try await stage(makeSourceFile("staged.txt"), in: draft, using: model)
        let staged = try XCTUnwrap(draft.attachments.first)
        let stagingDirectory = try draftStagingDirectory(of: staged)
        model.cancelInlineSnipEdit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDirectory.path))

        let lateFiles = try makeSourceFile("late-files.txt")
        let lateMedia = try makeSourceFile("late-media.txt")
        draft.stage(.success([lateFiles]), using: model)
        await waitUntilStagingStops(draft)
        draft.stageMedia(.files([lateMedia]), using: model)
        await waitUntilStagingStops(draft)

        XCTAssertEqual(draft.attachments, [staged])
        XCTAssertNil(model.latestFailure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDirectory.path))
    }

    // MARK: - Helpers

    private func beginHeldEditing() async throws -> (SnipEditorDraft, IOSAppModel, HeldMediaStaging) {
        let snip = Snip(content: "Pending", origin: .quickEntry)
        let model = makeModel(library: ModelTestLibrary(snips: [snip]))
        await model.load()
        let draft = try beginEditing(snip, in: model)
        let held = HeldMediaStaging()
        draft.mediaStager = held.stage(_:in:reportingTo:)
        return (draft, model, held)
    }

    private func beginEditing(_ snip: Snip, in model: IOSAppModel) throws -> SnipEditorDraft {
        XCTAssertTrue(model.beginInlineSnipEdit(snip))
        return try XCTUnwrap(model.snipEditorDraft)
    }

    /// An editor whose only attachment is an existing one that prepares through iCloud and waits.
    private func makeExistingAttachmentEditor() async throws -> (
        IOSAppModel, IOSCloudSyncHandlerProbe, SnipEditorDraft, AttachmentDraft
    ) {
        let attachmentID = UUID()
        let attachment = try testAttachment(id: attachmentID, fileName: "existing.txt")
        let snip = Snip(content: "Files", origin: .quickEntry, attachments: [attachment])
        let handler = IOSCloudSyncHandlerProbe(states: [attachmentID: .waiting])
        let model = IOSAppModel(library: ModelTestLibrary(snips: [snip]), attachmentHandler: handler)
        await model.load()
        let draft = try beginEditing(snip, in: model)
        let existing = try XCTUnwrap(draft.attachments.first)
        XCTAssertEqual(existing.source, .existing(attachmentID: attachmentID))
        return (model, handler, draft, existing)
    }

    private func makeSourceFile(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("IOSSnipEditorDraftTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    /// Staged files sit at `<staging directory>/<batch>/<item>/<file name>`.
    private func draftStagingDirectory(of attachment: AttachmentDraft) throws -> URL {
        let directory = try XCTUnwrap(attachment.url)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func stage(_ url: URL, in draft: SnipEditorDraft, using model: IOSAppModel) async {
        draft.stageMedia(.files([url]), using: model)
        await waitUntilStagingStops(draft)
    }

    private func waitUntilStagingStops(_ draft: SnipEditorDraft) async {
        _ = await TestReadiness.wait { !draft.isStaging }
        XCTAssertFalse(draft.isStaging)
    }
}
