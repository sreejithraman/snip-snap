import XCTest
import AppKit
import Combine
import SnipSnapCore
import SnipSnapTestSupport
@testable import SnipSnap
@testable import SnipSnapPersistence

extension AppModelTests {
    /// iCloud waits for some deletes until Undo ends, so ending it must start a sync.
    @MainActor
    func testDismissingUndoSyncsADeleteThatWaited() async throws {
        let library = HoldingLibrary(base: try JSONSnipLibrary(fileURL: storeURL()))
        let added = try await library.perform(
            .add(content: "Synced", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
                 attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
        let snip = try XCTUnwrap(added.snapshot.snips.first)
        let (syncs, continuation) = AsyncStream.makeStream(of: Void.self)
        let model = AppModel(
            library: library, defaults: defaults(),
            librarySync: MacOptionalCloudSyncHandlerProbe(onSchedule: { continuation.yield() }))
        await model.waitForInitialLoad()
        _ = await model.deleteSavedSnips(ids: [snip.id])
        var synced = syncs.makeAsyncIterator()
        await synced.next()
        let toast = try XCTUnwrap(model.toast)
        let held = await library.held
        XCTAssertEqual(held, [toast.id])

        model.closeSnackbar(toast)
        model.dismissToast(toast)

        await synced.next()
        let remaining = await library.held
        XCTAssertEqual(remaining, [])
    }

    /// Undo for deleted clipboard entries replaces the snips' Undo, so their delete stops waiting.
    @MainActor
    func testReplacingTheUndoToastSyncsADeleteThatWaited() async throws {
        let library = HoldingLibrary(base: try JSONSnipLibrary(fileURL: storeURL()))
        let added = try await library.perform(
            .add(content: "Synced", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
                 attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
        let snip = try XCTUnwrap(added.snapshot.snips.first)
        let (syncs, continuation) = AsyncStream.makeStream(of: Void.self)
        let model = AppModel(
            library: library, defaults: defaults(),
            librarySync: MacOptionalCloudSyncHandlerProbe(onSchedule: { continuation.yield() }))
        await model.waitForInitialLoad()
        _ = await model.deleteSavedSnips(ids: [snip.id])
        var synced = syncs.makeAsyncIterator()
        await synced.next()

        model.showSnackbarUnlessActionable(.copied(count: 1))
        let stillHeld = await library.held
        XCTAssertEqual(stillHeld.count, 1, "A confirmation doesn't replace Undo")
        model.showSnackbar(.deletedClipboardEntries(count: 1))

        await synced.next()
        let remaining = await library.held
        XCTAssertEqual(remaining, [])
    }

    /// The app can open the same library again, such as after a command-line request.
    @MainActor
    func testReloadingTheLibrarySyncsADeleteThatWaited() async throws {
        let library = HoldingLibrary(base: try JSONSnipLibrary(fileURL: storeURL()))
        let added = try await library.perform(
            .add(content: "Synced", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
                 attachmentURLs: [], requestID: UUID(), now: Date()), sortedBy: .manual)
        let snip = try XCTUnwrap(added.snapshot.snips.first)
        let (syncs, continuation) = AsyncStream.makeStream(of: Void.self)
        let model = AppModel(
            library: library, defaults: defaults(),
            librarySync: MacOptionalCloudSyncHandlerProbe(onSchedule: { continuation.yield() }))
        await model.waitForInitialLoad()
        _ = await model.deleteSavedSnips(ids: [snip.id])
        var synced = syncs.makeAsyncIterator()
        await synced.next()

        await model.replaceLibrary(library, recoveryScope: nil)

        await synced.next()
        let remaining = await library.held
        XCTAssertEqual(remaining, [])
        XCTAssertNil(model.toast)
    }

    @MainActor
    func testToggleDoneItemChangesOnlyThatItemAndKeepsSelection() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let firstResult = try await repository.add(content: "First", origin: .quickEntry)
        let secondResult = try await repository.add(content: "Second", origin: .quickEntry)
        let first = try XCTUnwrap(firstResult)
        let second = try XCTUnwrap(secondResult)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.selection = [first.id, second.id]

        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-check-copy-\(UUID())"))
        await model.toggleDoneNow(id: first.id, to: pasteboard)

        XCTAssertEqual(model.selection, [first.id, second.id])
        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == first.id }).isDone)
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == second.id }).isDone)
        XCTAssertEqual(pasteboard.string(forType: .string), "First")
    }

    @MainActor
    func testDoneSnackbarUndoReopensOnlyNewlyDoneSnipsAndKeepsClipboard() async throws {
        let first = Snip(content: "First", origin: .quickEntry)
        let second = Snip(content: "Second", origin: .quickEntry)
        let done = Snip(content: "Already done", origin: .quickEntry, isDone: true)
        let pinned = Snip(content: "Pinned", origin: .quickEntry, pinnedAt: Date())
        let model = AppModel(library: InMemorySnipLibrary(snips: [first, second, done, pinned]), defaults: defaults())
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-done-undo-\(UUID())"))

        await model.setDoneNow(true, ids: [first.id, second.id, done.id, pinned.id], to: pasteboard)

        let toast = try XCTUnwrap(model.toast)
        XCTAssertEqual(toast.action, .undoDone)
        XCTAssertEqual(toast.message, "2 snips snapped")
        let copied = pasteboard.string(forType: .string)
        XCTAssertNotNil(copied)
        model.closeSnackbar(toast)
        await model.performToastActionNow(toast)
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == first.id }).isDone)
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == second.id }).isDone)
        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == done.id }).isDone)
        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == pinned.id }).isPinned)
        XCTAssertEqual(pasteboard.string(forType: .string), copied)
        XCTAssertNil(model.toast)
    }

    @MainActor
    func testExternalDropDoneOffersUndoWithoutCopyFeedback() async throws {
        let snip = Snip(content: "Dragged", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.reload()

        await model.setDoneAfterExternalDropNow(versions: [snip.id: snip.updatedAt])

        let toast = try XCTUnwrap(model.toast)
        XCTAssertEqual(toast.message, "Marked Done")
        XCTAssertEqual(toast.action, .undoDone)
        await model.performToastActionNow(toast)
        XCTAssertFalse(try XCTUnwrap(model.snips.first).isDone)
    }

    @MainActor
    func testFailedCopyKeepsDoneAndDeleteUndoAvailable() async throws {
        for deleting in [false, true] {
            let library = try JSONSnipLibrary(fileURL: storeURL())
            let added = try await library.add(content: "Preserve Undo", origin: .quickEntry)
            let snip = try XCTUnwrap(added)
            let model = AppModel(library: library, defaults: defaults())
            await model.reload()
            if deleting {
                await model.deleteSelectionNow(ids: [snip.id])
            } else {
                let pasteboard = NSPasteboard(name: .init("SnipSnapTests-preserve-undo-\(UUID())"))
                await model.setDoneNow(true, ids: [snip.id], to: pasteboard)
            }
            let undo = try XCTUnwrap(model.toast)

            model.presentError(SnipLibraryError.attachmentCopyFailed, operation: "clipboard.write")

            XCTAssertEqual(undo.action, deleting ? .undoDelete : .undoDone)
            XCTAssertEqual(model.toast?.id, undo.id,
                           "deleting=\(deleting), original=\(String(describing: undo.action)), current=\(String(describing: model.toast?.action))")
            XCTAssertEqual(model.inlineFailure?.operation, "clipboard.write")
            await model.performToastActionNow(undo)
            XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == snip.id }).isDone)
        }
    }

    @MainActor
    func testSuccessfulCopyOnlyRetryResolvesItsFailureAndPreservesUndo() async throws {
        let operations: [StaticString] = ["attachment.prepare", "clipboard.export", "clipboard.write"]
        for protectsUndo in [false, true] {
            for operation in operations {
                for directPlacement in [false, true] {
                    let unfinished = Snip(content: "Earlier Done", origin: .quickEntry)
                    let pinned = Snip(content: "Retry copy", origin: .quickEntry, pinnedAt: Date())
                    let model = AppModel(library: InMemorySnipLibrary(snips: [unfinished, pinned]), defaults: defaults())
                    await model.reload()
                    let pasteboard = NSPasteboard(name: .init("SnipSnapTests-copy-retry-\(UUID())"))
                    if protectsUndo { await model.setDoneNow(true, ids: [unfinished.id], to: pasteboard) }
                    let undo = model.toast
                    XCTAssertEqual(undo?.action, protectsUndo ? .undoDone : nil)
                    model.presentError(SnipLibraryError.attachmentCopyFailed, operation: operation)
                    let incident = try XCTUnwrap(model.latestFailure)

                    let copied: Bool
                    if directPlacement {
                        copied = await model.placeOnClipboardNow(.snips([pinned]), to: pasteboard)
                    } else {
                        copied = await model.copySnipsAndMarkDoneNow([pinned], to: pasteboard)
                    }

                    XCTAssertTrue(copied)
                    XCTAssertEqual(pasteboard.string(forType: .string), pinned.content)
                    XCTAssertNil(model.presentedError)
                    XCTAssertNil(model.inlineFailure)
                    XCTAssertEqual(model.latestFailure?.id, incident.id)
                    if let undo {
                        XCTAssertEqual(model.toast?.id, undo.id)
                        let clipboardWrites = pasteboard.changeCount
                        await model.performToastActionNow(undo)
                        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == unfinished.id }).isDone)
                        XCTAssertEqual(pasteboard.changeCount, clipboardWrites)
                    } else {
                        XCTAssertEqual(model.toast?.message, "Snapped")
                        XCTAssertNil(model.toast?.action)
                    }
                }
            }
        }
    }

    @MainActor
    func testSuccessfulClipboardEntryRetryResolvesItsFailureAndKeepsUndo() async throws {
        for protectsUndo in [false, true] {
            let pasteboard = NSPasteboard(name: .init("SnipSnapTests-entry-retry-\(UUID())"))
            let history = ClipboardHistory(pasteboard: pasteboard, defaults: defaults(), storeURL: try storeURL())
            let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults(), clipboardHistory: history)
            let undo = protectsUndo ? AppToast.deleted(count: 1, id: UUID()) : nil
            if let undo { model.showSnackbar(undo) }
            model.presentError(SnipLibraryError.attachmentCopyFailed, operation: "clipboard.write")
            let incident = try XCTUnwrap(model.latestFailure)
            let entry = ClipboardEntry(sourceApplication: "Tests", items: [
                ClipboardPayloadItem(representations: [
                    ClipboardRepresentation(type: NSPasteboard.PasteboardType.string.rawValue, data: Data("Restored entry".utf8))
                ])
            ])

            XCTAssertTrue(model.placeClipboardEntry(entry))

            XCTAssertEqual(pasteboard.string(forType: .string), "Restored entry")
            XCTAssertNil(model.presentedError)
            XCTAssertNil(model.inlineFailure)
            XCTAssertEqual(model.latestFailure?.id, incident.id)
            XCTAssertEqual(model.toast?.id, undo?.id)
            XCTAssertEqual(model.clipboardCopyPulse?.entryID, entry.id)
        }
    }

    @MainActor
    func testSuccessfulCopyDoesNotClearANewerFailureDuringExport() async throws {
        let snip = Snip(content: "Copy finishes", origin: .quickEntry, pinnedAt: Date())
        let gate = PausingPasteboardExportPreparer()
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]), defaults: defaults(),
            preparePasteboardExport: gate.prepare
        )
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-newer-copy-failure-\(UUID())"))
        model.presentError(CocoaError(.fileReadUnknown), operation: "clipboard.export")
        let copying = Task { @MainActor in await model.copySnipsAndMarkDoneNow([snip], to: pasteboard) }
        await gate.waitUntilPreparationStarts()
        model.presentError(CocoaError(.fileReadNoPermission), operation: "clipboard.export")
        let newer = try XCTUnwrap(model.latestFailure)
        await gate.release()

        let copied = await copying.value

        XCTAssertTrue(copied)
        XCTAssertEqual(pasteboard.string(forType: .string), snip.content)
        XCTAssertEqual(model.presentedError, newer.message)
        XCTAssertEqual(model.toast?.action, .showErrorDetails(newer.id))
    }

    @MainActor
    func testSuccessfulCopyRetryKeepsUnrelatedUndoDetailsOpen() async throws {
        let snip = Snip(content: "Retained inverse", origin: .quickEntry)
        let copy = Snip(content: "Copy retry", origin: .quickEntry, pinnedAt: Date())
        let library = InMemorySnipLibrary(snips: [snip, copy])
        let gate = PausingPasteboardExportPreparer()
        let model = AppModel(library: library, defaults: defaults(), preparePasteboardExport: gate.prepare)
        await model.reload()
        await model.setDoneAfterExternalDropNow(versions: [snip.id: snip.updatedAt])
        let undo = try XCTUnwrap(model.toast)
        model.closeSnackbar(undo)
        await library.failNextCheckedRead()
        await model.performToastActionNow(undo)
        let inverseFailure = try XCTUnwrap(model.dialogFailure)
        model.presentError(CocoaError(.fileReadUnknown), operation: "clipboard.export")
        let copyFailure = try XCTUnwrap(model.latestFailure)
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-retained-details-copy-\(UUID())"))
        let copying = Task { @MainActor in
            await model.placeOnClipboardNow(.snips([copy]), to: pasteboard)
        }
        await gate.waitUntilPreparationStarts()
        model.showErrorDetails(inverseFailure)
        await gate.release()

        let copied = await copying.value

        XCTAssertTrue(copied)
        XCTAssertEqual(pasteboard.string(forType: .string), copy.content)
        XCTAssertNil(model.presentedError, "Successful retry resolves its copy failure.")
        XCTAssertEqual(model.latestFailure?.id, copyFailure.id)
        XCTAssertEqual(model.errorDetails?.id, inverseFailure.id)
        XCTAssertTrue(model.canRetryErrorAction)
        let clipboardWrites = pasteboard.changeCount
        await model.retryPendingUndoNow(inverseFailure)
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == snip.id }).isDone)
        XCTAssertEqual(pasteboard.changeCount, clipboardWrites)
        XCTAssertEqual(pasteboard.string(forType: .string), copy.content)
    }

    @MainActor
    func testSuccessfulListRetryKeepsUnrelatedDetailsOpen() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        model.presentError(SnipLibraryError.storeUnavailable, operation: "app.user_action")
        model.showLatestErrorDetails()
        let retained = try XCTUnwrap(model.errorDetails)
        model.presentError(SnipLibraryError.duplicateList, operation: "list.create")

        let created = await model.createList(name: "Corrected name", systemImage: "folder")

        XCTAssertTrue(created)
        XCTAssertNil(model.presentedError)
        XCTAssertEqual(model.errorDetails?.id, retained.id)
    }

    @MainActor
    func testDetailsOnlyFailureKeepsUnrelatedDetailsOpen() throws {
        let captures: [(AppModel) -> Void] = [
            { $0.presentError(SelectionCaptureFailure.sourceUnavailable,
                              operation: "selection.capture", presentation: .detailsOnly) },
            { $0.presentError("Capture failed", operation: "capture.screen",
                              diagnosticCode: "capture.failed", presentation: .detailsOnly) }
        ]
        for capture in captures {
            let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
            model.presentError(SnipLibraryError.storeUnavailable, operation: "app.user_action")
            model.showLatestErrorDetails()
            let retained = try XCTUnwrap(model.errorDetails)

            capture(model)

            XCTAssertNil(model.presentedError)
            XCTAssertNotEqual(model.latestFailure?.id, retained.id)
            XCTAssertEqual(model.errorDetails?.id, retained.id)
        }
    }

    @MainActor
    func testSameListMovePreservesDoneUndoAndItsFailedRetry() async throws {
        for failingUndo in [false, true] {
            let snip = Snip(content: "Keep this inverse", origin: .quickEntry)
            let library = InMemorySnipLibrary(snips: [snip])
            let model = AppModel(library: library, defaults: defaults())
            await model.reload()
            await model.setDoneAfterExternalDropNow(versions: [snip.id: snip.updatedAt])
            let undo = try XCTUnwrap(model.toast)
            if failingUndo {
                model.closeSnackbar(undo)
                await library.failNextCheckedRead()
                await model.performToastActionNow(undo)
            }
            let failure = model.latestFailure

            let moved = await model.moveChronologically(ids: [snip.id], to: SnipList.inboxID)

            XCTAssertTrue(moved)
            if failingUndo {
                XCTAssertTrue(model.canRetryErrorAction)
                XCTAssertEqual(model.latestFailure?.id, failure?.id)
                await model.retryPendingUndoNow(try XCTUnwrap(failure))
            } else {
                XCTAssertEqual(model.toast?.id, undo.id)
                await model.performToastActionNow(undo)
            }
            XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == snip.id }).isDone)
        }
    }

    @MainActor
    func testOlderDetailsRetryCannotUndoANewerFailedInverse() async throws {
        let first = Snip(content: "First inverse", origin: .quickEntry)
        let second = Snip(content: "Newer inverse", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [first, second])
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        await model.setDoneAfterExternalDropNow(versions: [first.id: first.updatedAt])
        let firstUndo = try XCTUnwrap(model.toast)
        model.closeSnackbar(firstUndo)
        await library.failNextCheckedRead()
        await model.performToastActionNow(firstUndo)
        let olderRetry = try XCTUnwrap(model.errorRetryAction)
        await model.setDoneAfterExternalDropNow(versions: [second.id: second.updatedAt])
        let secondUndo = try XCTUnwrap(model.toast)
        model.closeSnackbar(secondUndo)
        await library.failNextCheckedRead()
        await model.performToastActionNow(secondUndo)
        let newerFailure = try XCTUnwrap(model.dialogFailure)
        let mustNotReopen = expectation(description: "An old Details callback must not reopen the newer snip")
        mustNotReopen.isInverted = true
        let subscription = model.$snips.sink { snips in
            if snips.first(where: { $0.id == second.id })?.isDone == false {
                mustNotReopen.fulfill()
            }
        }

        olderRetry()

        await fulfillment(of: [mustNotReopen], timeout: 1)
        subscription.cancel()
        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == second.id }).isDone)
        XCTAssertEqual(model.dialogFailure?.id, newerFailure.id)
        await model.retryPendingUndoNow(newerFailure)
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == second.id }).isDone)
        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == first.id }).isDone)
    }

    @MainActor
    func testClosingRetainedDetailsDoesNotAcknowledgeANewerDialogFailure() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        model.presentError(CocoaError(.fileReadUnknown), operation: "snip.undo_done")
        model.showLatestErrorDetails()
        let retained = try XCTUnwrap(model.errorDetails)
        model.presentError(CocoaError(.fileWriteNoPermission), operation: "app.user_action")
        let newer = try XCTUnwrap(model.latestFailure)
        XCTAssertEqual(model.dialogFailure?.id, retained.id)

        model.dismissErrorDetails()

        XCTAssertNil(model.errorDetails)
        XCTAssertEqual(model.dialogFailure?.id, newer.id)
        XCTAssertEqual(model.presentedError, newer.message)
        model.dismissErrorDetails()
        XCTAssertNil(model.dialogFailure)
    }

    @MainActor
    func testLaterCopyFailureKeepsFailedDoneUndoReachable() async throws {
        let snip = Snip(content: "Done can still be undone", origin: .quickEntry)
        let copy = Snip(content: "Pending copy", origin: .quickEntry, pinnedAt: Date())
        let library = InMemorySnipLibrary(snips: [snip, copy])
        let gate = PausingPasteboardExportPreparer(throwsAfterRelease: true)
        let model = AppModel(library: library, defaults: defaults(), preparePasteboardExport: gate.prepare)
        await model.reload()
        await model.setDoneAfterExternalDropNow(versions: [snip.id: snip.updatedAt])
        let undo = try XCTUnwrap(model.toast)
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-later-copy-failure-\(UUID())"))
        let clipboardWrites = pasteboard.changeCount
        let copying = Task { @MainActor in await model.copySnipsAndMarkDoneNow([copy], to: pasteboard) }
        await gate.waitUntilPreparationStarts()
        model.closeSnackbar(undo)
        await library.failNextCheckedRead()
        await model.performToastActionNow(undo)
        XCTAssertTrue(model.canRetryErrorAction)
        let inverseFailure = try XCTUnwrap(model.dialogFailure)

        await gate.release()
        let copied = await copying.value

        XCTAssertFalse(copied)
        let recovery = try XCTUnwrap(model.pendingUndoFailure)
        XCTAssertEqual(recovery.id, inverseFailure.id)
        XCTAssertEqual(model.latestFailure?.operation, "clipboard.export")
        model.showErrorDetails(recovery)
        XCTAssertTrue(model.canRetryErrorAction)
        XCTAssertNil(model.pendingUndoFailure, "Details must own the inverse failure while open.")
        model.dismissErrorDetails()
        XCTAssertEqual(model.pendingUndoFailure?.id, recovery.id)
        await model.retryPendingUndoNow(recovery)
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == snip.id }).isDone)
        XCTAssertNil(model.pendingUndoFailure)
        XCTAssertEqual(model.latestFailure?.operation, "clipboard.export")
        XCTAssertNotNil(model.presentedError, "Undo recovery must not resolve the failed copy.")
        XCTAssertEqual(pasteboard.changeCount, clipboardWrites)
    }

    @MainActor
    func testFailedDoneUndoCanRetryWithoutWritingToClipboardAgain() async throws {
        let snip = Snip(content: "Keep copied content", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [snip])
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-retry-done-undo-\(UUID())"))
        await model.setDoneNow(true, ids: [snip.id], to: pasteboard)
        let toast = try XCTUnwrap(model.toast)
        let copied = pasteboard.string(forType: .string)
        model.closeSnackbar(toast)
        await library.failNextCheckedRead()

        await model.performToastActionNow(toast)

        XCTAssertTrue(try XCTUnwrap(model.snips.first).isDone)
        XCTAssertTrue(model.canRetryErrorAction)
        XCTAssertEqual(model.dialogFailure?.surface, .dialog)
        model.showLatestErrorDetails()
        await library.failNextCheckedRead()
        await model.retryPendingUndoNow(try XCTUnwrap(model.dialogFailure))
        XCTAssertEqual(model.errorDetails?.id, model.latestFailure?.id)
        XCTAssertTrue(model.canRetryErrorAction)
        await model.retryPendingUndoNow(try XCTUnwrap(model.dialogFailure))
        XCTAssertFalse(try XCTUnwrap(model.snips.first).isDone)
        XCTAssertFalse(model.canRetryErrorAction)
        XCTAssertNil(model.presentedError)
        XCTAssertEqual(pasteboard.string(forType: .string), copied)
    }

    @MainActor
    func testCLICopyOnlyAndNoOpDonePreserveFailedUndoRetry() async throws {
        let snip = Snip(content: "Completed", origin: .quickEntry)
        let pinned = Snip(content: "Pinned copy", origin: .quickEntry, pinnedAt: Date())
        let library = InMemorySnipLibrary(snips: [snip, pinned])
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-cli-undo-retry-\(UUID())"))
        await model.setDoneNow(true, ids: [snip.id], to: pasteboard)
        let undo = try XCTUnwrap(model.toast)
        model.closeSnackbar(undo)
        await library.failNextCheckedRead()
        await model.performToastActionNow(undo)
        XCTAssertTrue(model.canRetryErrorAction)
        let completed = try XCTUnwrap(model.snips.first { $0.id == snip.id })
        let doneReference = SnipCLISnipReference(id: completed.id, revision: SnipCLIItemRevision.token(snip: completed))
        let pinnedReference = SnipCLISnipReference(id: pinned.id, revision: SnipCLIItemRevision.token(snip: pinned))
        let actions: [SnipCLILibraryAction] = [
            .copy(snips: [doneReference], markDone: false),
            .copy(snips: [pinnedReference], markDone: true),
            .copy(snips: [doneReference], markDone: true),
            .setDone(snips: [doneReference], done: true)
        ]
        for action in actions {
            _ = try await model.handleCLILibraryRequest(.init(action: .extended(.library(action))), action: action, to: pasteboard)
            XCTAssertTrue(model.canRetryErrorAction)
        }
        let clipboardWrites = pasteboard.changeCount
        await model.retryPendingUndoNow(try XCTUnwrap(model.dialogFailure))
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == snip.id }).isDone)
        XCTAssertEqual(pasteboard.changeCount, clipboardWrites)
    }

    @MainActor
    func testQueuedCLINoOpKeepsUndoFromPendingUIDone() async throws {
        let snip = Snip(content: "Pending Done", origin: .quickEntry)
        let pinned = Snip(content: "Pinned", origin: .quickEntry, pinnedAt: Date())
        let library = InMemorySnipLibrary(snips: [snip, pinned], suspendsFirstCommand: true)
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-cli-queued-noop-\(UUID())"))
        let pendingDone = Task { @MainActor in
            await model.setDoneNow(true, ids: [snip.id], to: pasteboard)
        }
        await library.waitUntilFirstCommandStarts()
        let requested = expectation(description: "CLI no-op requested during pending Done")
        let noOp = Task { @MainActor in
            requested.fulfill()
            let action = SnipCLILibraryAction.setDone(snips: [
                .init(id: pinned.id, revision: SnipCLIItemRevision.token(snip: pinned))
            ], done: true)
            return try await model.handleCLILibraryRequest(
                .init(action: .extended(.library(action))), action: action, to: pasteboard
            )
        }
        await fulfillment(of: [requested], timeout: 2)
        await library.resumeFirstCommand()
        await pendingDone.value
        _ = try await noOp.value

        let undo = try XCTUnwrap(model.toast)
        XCTAssertEqual(undo.action, .undoDone)
        await model.performToastActionNow(undo)
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == snip.id }).isDone)
        XCTAssertEqual(pasteboard.string(forType: .string), snip.content)
    }

    @MainActor
    func testSuccessfulExternalDropMarksEveryDraggedSnipDone() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let firstResult = try await repository.add(content: "First", origin: .quickEntry)
        let secondResult = try await repository.add(content: "Second", origin: .quickEntry)
        let first = try XCTUnwrap(firstResult)
        let second = try XCTUnwrap(secondResult)
        try await repository.setDone(ids: [second.id], done: true)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()

        await model.setDoneAfterExternalDropNow(versions: [
            first.id: first.updatedAt,
            second.id: second.updatedAt,
        ])

        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == first.id }).isDone)
        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == second.id }).isDone)
    }

    @MainActor
    func testExternalDropDoesNotFinishASnipEditedAfterDragStarted() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let added = try await repository.add(content: "Original", origin: .quickEntry)
        let original = try XCTUnwrap(added)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        let versions = [original.id: original.updatedAt]

        let edited = await model.update(id: original.id, content: "Edited")
        XCTAssertTrue(edited)
        await model.setDoneAfterExternalDropNow(versions: versions)

        let current = try XCTUnwrap(model.snips.first { $0.id == original.id })
        XCTAssertEqual(current.content, "Edited")
        XCTAssertFalse(current.isDone)
    }

    @MainActor
    func testExternalDropRechecksVersionAfterWaitingForLibraryLock() async throws {
        let original = Snip(content: "Original", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [original], suspendsFirstCommand: true)
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        let versions = [original.id: original.updatedAt]
        let editTask = Task { @MainActor in
            await model.update(id: original.id, content: "Edited")
        }
        await library.waitUntilFirstCommandStarts()
        let dropTask = Task { @MainActor in
            await model.setDoneAfterExternalDropNow(versions: versions)
        }

        await library.resumeFirstCommand()
        let editSucceeded = await editTask.value
        XCTAssertTrue(editSucceeded)
        await dropTask.value

        let current = try XCTUnwrap(model.snips.first { $0.id == original.id })
        XCTAssertEqual(current.content, "Edited")
        XCTAssertFalse(current.isDone)
    }

    @MainActor
    func testDeleteToastRestoresSnipsWithoutKeepingSelectionHistory() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let addedFirst = try await repository.add(content: "First", origin: .quickEntry)
        let addedSecond = try await repository.add(content: "Second", origin: .quickEntry)
        let first = try XCTUnwrap(addedFirst)
        let second = try XCTUnwrap(addedSecond)
        let model = AppModel(library: repository, defaults: defaults(), previewBackupImport: previewBackupImport)
        await model.reload()
        model.selection = [first.id, second.id]

        await model.deleteSelectionNow()
        XCTAssertTrue(model.snips.isEmpty)
        XCTAssertEqual(model.toast?.message, "2 snips deleted")
        XCTAssertEqual(model.toast?.action, .undoDelete)

        let toast = try XCTUnwrap(model.toast)
        await model.performToastActionNow(toast)
        XCTAssertEqual(Set(model.snips.map(\.id)), [first.id, second.id])
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertNil(model.toast)
    }

    @MainActor
    func testAddResultKeepsStoreFailureDistinctFromDuplicate() async {
        let model = AppModel(library: JSONSnipLibrary.unavailable(), defaults: defaults())

        let result = await model.addResult(content: "Keep me", origin: .selection)

        guard case .failure(let error) = result else {
            return XCTFail("An unavailable store must return a failure.")
        }
        XCTAssertEqual(error as? SnipLibraryError, .storeUnavailable)
    }

    @MainActor
    func testAddResultReturnsTheCreatedSnipIdentity() async throws {
        let model = AppModel(library: try JSONSnipLibrary(fileURL: storeURL()), defaults: defaults())

        let result = await model.addResult(content: "Created", origin: .quickEntry)

        guard case .success(.added(let id)) = result else {
            return XCTFail("A new snip must return its own identity.")
        }
        XCTAssertEqual(model.snips.first?.id, id)
        XCTAssertEqual(model.latestAddedSnipID, id)
    }
}

/// Holds every delete, as a synced library does when a file is only in iCloud.
actor HoldingLibrary: SnipLibrary {
    private let base: JSONSnipLibrary
    private(set) var held: Set<UUID> = []
    private var failsUndo = false

    init(base: JSONSnipLibrary) { self.base = base }

    func snapshot(sortedBy sortMode: SnipSortMode) async -> SnipLibrarySnapshot {
        await base.snapshot(sortedBy: sortMode)
    }

    func checkedSnapshot(sortedBy sortMode: SnipSortMode) async throws -> SnipLibrarySnapshot {
        try await base.checkedSnapshot(sortedBy: sortMode)
    }

    func perform(_ command: SnipLibraryCommand, sortedBy sortMode: SnipSortMode) async throws -> SnipLibraryUpdate {
        if failsUndo, case .undoDelete = command { throw SnipLibraryError.storeUnavailable }
        return try await base.perform(command, sortedBy: sortMode)
    }

    func failUndo() { failsUndo = true }

    func holdDeletes(of snipIDs: Set<UUID>, for undo: UUID) { held.insert(undo) }

    func releaseDeletes(for undo: UUID) -> Bool { held.remove(undo) != nil }
}
