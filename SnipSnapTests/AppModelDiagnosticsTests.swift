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
    func testStartupErrorUsesStartupDiagnosticCode() throws {
        let probe = MacDiagnosticRecorderProbe()
        let model = AppModel(
            library: try JSONSnipLibrary(fileURL: storeURL()),
            defaults: defaults(),
            initialError: "Private file /private/secret.txt",
            diagnostics: probe.recorder
        )

        XCTAssertNotNil(model.presentedError)
        XCTAssertEqual(probe.events.count, 1)
        XCTAssertEqual(probe.events.first?.operation, "app.startup")
        XCTAssertEqual(probe.events.first?.errorCode, "presentation.startup")
        XCTAssertFalse(probe.events.first?.line.contains("secret.txt") ?? true)
    }

    @MainActor
    func testComposerSendFailureNamesAddWithoutRecordingDraftText() async throws {
        let probe = MacDiagnosticRecorderProbe()
        let model = AppModel(
            library: SwiftDataSnipLibrary.unavailable(storeURL: try storeURL()),
            defaults: defaults(), diagnostics: probe.recorder)
        await model.reload()

        let saved = await model.saveComposerDraft(content: "Private draft text", listID: SnipList.inboxID)

        XCTAssertFalse(saved)
        XCTAssertNotNil(model.presentedError)
        XCTAssertEqual(probe.events.count, 1)
        XCTAssertEqual(probe.events.first?.operation, "snip.add")
        XCTAssertEqual(probe.events.first?.errorCode, "library.storeUnavailable")
        XCTAssertFalse(probe.events.first?.line.contains("Private") ?? true)
    }

    @MainActor
    func testUpdateFailureNamesUpdateAndKeepsThePresentedError() async throws {
        let probe = MacDiagnosticRecorderProbe()
        let model = AppModel(
            library: SwiftDataSnipLibrary.unavailable(storeURL: try storeURL()),
            defaults: defaults(), diagnostics: probe.recorder)

        let updated = await model.update(id: UUID(), content: "Private edited text")

        XCTAssertFalse(updated)
        XCTAssertEqual(model.presentedError, SnipLibraryError.storeUnavailable.localizedDescription)
        XCTAssertEqual(probe.events.count, 1)
        XCTAssertEqual(probe.events.first?.operation, "snip.update")
        XCTAssertEqual(probe.events.first?.errorCode, "library.storeUnavailable")
        XCTAssertFalse(probe.events.first?.line.contains("Private") ?? true)
    }

    @MainActor
    func testFailedCLISuspendNamesItsOperationAndShowsTheError() async throws {
        // A regular file where the store creates its directory makes every store call throw.
        let blockedRoot = try storeURL().deletingLastPathComponent().appendingPathComponent("cli-root")
        try Data().write(to: blockedRoot)
        defer { try? FileManager.default.removeItem(at: blockedRoot) }
        let probe = MacDiagnosticRecorderProbe()
        let model = AppModel(
            library: InMemorySnipLibrary(snips: []),
            defaults: defaults(), diagnostics: probe.recorder)
        await model.waitForInitialLoad()

        await model.suspendCLIActiveScope(in: SnipCLIRequestStore(rootURL: blockedRoot))

        XCTAssertNotNil(model.presentedError)
        XCTAssertEqual(probe.events.map(\.operation), ["cli.scope_suspend"])
    }

    @MainActor
    func testFailedCLISessionEndNamesItsOperationAndShowsTheError() async throws {
        // A regular file where the store creates its directory makes every store call throw.
        let blockedRoot = try storeURL().deletingLastPathComponent().appendingPathComponent("cli-root")
        try Data().write(to: blockedRoot)
        defer { try? FileManager.default.removeItem(at: blockedRoot) }
        let probe = MacDiagnosticRecorderProbe()
        let model = AppModel(
            library: InMemorySnipLibrary(snips: []),
            defaults: defaults(), diagnostics: probe.recorder)
        await model.waitForInitialLoad()

        await model.endCLIAppSession(SnipCLIAppLifecycle(
            store: SnipCLIRequestStore(rootURL: blockedRoot),
            instance: SnipCLIAppInstance(
                pid: 1, launchDate: Date(timeIntervalSince1970: 0),
                applicationURL: URL(fileURLWithPath: "/Applications/Snip Snap.app"))))

        XCTAssertNotNil(model.presentedError)
        XCTAssertEqual(probe.events.map(\.operation), ["cli.session_end"])
    }

    @MainActor
    func testDuplicateListErrorTitleResetsForOtherErrorsAndDismissal() throws {
        let library = try JSONSnipLibrary(fileURL: storeURL())
        let model = AppModel(library: library, defaults: defaults())
        model.presentError(SnipLibraryError.duplicateList)
        XCTAssertEqual(model.presentedErrorTitle, "Name Already Used")
        XCTAssertEqual(model.presentedError, "A list with that name already exists. Choose another name.")
        model.presentError(SnipLibraryError.snipNotFound)
        XCTAssertNil(model.presentedErrorTitle)
        model.presentError(SnipLibraryError.duplicateList)
        model.presentError("Another error")
        XCTAssertNil(model.presentedErrorTitle)
        model.presentError(SnipLibraryError.duplicateList)
        model.dismissPresentedError()
        XCTAssertNil(model.presentedErrorTitle)
        XCTAssertNil(model.presentedError)
    }

    @MainActor
    func testPresentedFailuresUsePrivacySafeDiagnosticCodesOnce() throws {
        let library = try JSONSnipLibrary(fileURL: storeURL())
        let probe = MacDiagnosticRecorderProbe()
        let model = AppModel(
            library: library,
            defaults: defaults(),
            diagnostics: probe.recorder
        )

        model.presentError(SnipLibraryError.attachmentCopyFailed, operation: "attachment.prepare")
        model.presentError("Private attachment name", operation: "import.file", diagnosticCode: "import.readFailed")
        model.dismissPresentedError()

        XCTAssertEqual(probe.events.count, 2)
        XCTAssertEqual(probe.events.map(\.errorCode), ["library.attachmentCopyFailed", "import.readFailed"])
        XCTAssertEqual(probe.events.map(\.visibility), [.user, .user])
        XCTAssertFalse(probe.events.map(\.line).joined().contains("Private attachment name"))
    }

    @MainActor
    func testCaptureFailureRetainsDetailsAndRecordsDiagnostics() {
        let probe = MacDiagnosticRecorderProbe()
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults(), diagnostics: probe.recorder)
        model.presentError(SelectionCaptureFailure.sourceUnavailable, operation: "selection.capture", presentation: .detailsOnly)
        XCTAssertNil(model.toast)
        XCTAssertNil(model.presentedError)
        XCTAssertEqual(model.latestFailure?.code, "selection.sourceUnavailable")
        XCTAssertEqual(probe.events.last?.operation, "selection.capture")
        model.showLatestErrorDetails()
        XCTAssertEqual(model.errorDetails?.id, model.latestFailure?.id)
    }

    @MainActor
    func testRecoverableFailureKeepsDetailsAfterSnackbarDismissal() async throws {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        model.presentError(SnipLibraryError.attachmentCopyFailed, operation: "clipboard.export")
        let toast = try XCTUnwrap(model.toast)
        let failure = try XCTUnwrap(model.latestFailure)
        XCTAssertEqual(failure.surface, .snackbar)
        model.closeSnackbar(toast)
        await model.performToastActionNow(toast)
        XCTAssertEqual(model.errorDetails?.id, failure.id)
        XCTAssertNotNil(model.presentedError)
    }

    @MainActor
    func testReplacingFailureClearsSupersededWarningSnackbar() throws {
        let replacements: [(AppModel) -> Void] = [
            { $0.presentError(SnipLibraryError.duplicateList, operation: "list.create") },
            { $0.presentError(SnipLibraryError.storeUnavailable, operation: "app.user_action") },
            { $0.presentError(SelectionCaptureFailure.sourceUnavailable,
                              operation: "selection.capture", presentation: .detailsOnly) },
            { $0.presentError("Capture failed", operation: "capture.screen",
                              diagnosticCode: "capture.failed", presentation: .detailsOnly) }
        ]
        for replace in replacements {
            let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
            model.presentError(SnipLibraryError.attachmentCopyFailed, operation: "clipboard.export")
            let warning = try XCTUnwrap(model.toast)
            let first = try XCTUnwrap(model.latestFailure)
            XCTAssertEqual(warning.action, .showErrorDetails(first.id))

            replace(model)

            XCTAssertNotEqual(model.latestFailure?.id, first.id)
            XCTAssertNil(model.toast, "A superseded warning must not keep a Details action for the old incident.")
            model.showLatestErrorDetails()
            XCTAssertEqual(model.errorDetails?.id, model.latestFailure?.id)
        }
    }

    @MainActor
    func testUndoSnackbarMovesTheReplacedWarningFailureInline() async throws {
        for deleting in [false, true] {
            let library = try JSONSnipLibrary(fileURL: storeURL())
            let added = try await library.add(content: "Undoable", origin: .quickEntry)
            let snip = try XCTUnwrap(added)
            let model = AppModel(library: library, defaults: defaults())
            await model.reload()
            model.presentError(SnipLibraryError.storeUnavailable, operation: "snip.move")
            let failure = try XCTUnwrap(model.latestFailure)
            XCTAssertEqual(model.toast?.action, .showErrorDetails(failure.id))
            XCTAssertNil(model.inlineFailure)

            if deleting {
                await model.deleteSelectionNow(ids: [snip.id])
            } else {
                await model.setDoneAfterExternalDropNow(versions: [snip.id: snip.updatedAt])
            }

            let undo = try XCTUnwrap(model.toast)
            XCTAssertEqual(undo.action, deleting ? .undoDelete : .undoDone)
            XCTAssertEqual(model.inlineFailure?.id, failure.id,
                           "The Undo snackbar must keep the replaced warning visible inline.")
            XCTAssertNil(model.dialogFailure)
            XCTAssertEqual(model.presentedError, failure.message)
            model.closeSnackbar(undo)
            XCTAssertEqual(model.inlineFailure?.id, failure.id)
            model.dismissPresentedError()
            XCTAssertNil(model.inlineFailure)
            XCTAssertEqual(model.latestFailure?.id, failure.id)
        }
    }

    @MainActor
    func testCopyConfirmationNeverReplacesAnActionableSnackbar() async throws {
        let pinned = Snip(content: "Copy only", origin: .quickEntry, pinnedAt: Date())
        let deletable = Snip(content: "Delete me", origin: .quickEntry)
        let library = try JSONSnipLibrary(fileURL: storeURL())
        _ = try await library.perform(.restore(snips: [pinned, deletable]), sortedBy: .chronological)
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-copy-confirmation-\(UUID())"))

        let firstCopy = await model.placeOnClipboardNow(.snips([pinned]), to: pasteboard)
        XCTAssertTrue(firstCopy)
        let confirmation = try XCTUnwrap(model.toast)
        XCTAssertEqual(confirmation.message, "Snapped")
        XCTAssertNil(confirmation.action)
        let secondCopy = await model.placeOnClipboardNow(.snips([pinned]), to: pasteboard)
        XCTAssertTrue(secondCopy)
        XCTAssertNotEqual(model.toast?.id, confirmation.id, "A newer confirmation replaces an older one.")

        model.presentError(SnipLibraryError.storeUnavailable, operation: "snip.move")
        let failure = try XCTUnwrap(model.latestFailure)
        let warning = try XCTUnwrap(model.toast)
        XCTAssertEqual(warning.action, .showErrorDetails(failure.id))
        let copiedOverWarning = await model.placeOnClipboardNow(.snips([pinned]), to: pasteboard)
        XCTAssertTrue(copiedOverWarning)
        XCTAssertEqual(model.toast?.id, warning.id, "Mac keeps a warning instead of confirming the copy.")

        await model.deleteSelectionNow(ids: [deletable.id])
        let undo = try XCTUnwrap(model.toast)
        XCTAssertEqual(undo.action, .undoDelete)
        let copiedOverUndo = await model.copySnipsAndMarkDoneNow([pinned], to: pasteboard)
        XCTAssertTrue(copiedOverUndo)
        XCTAssertEqual(model.toast?.id, undo.id)
    }

    @MainActor
    func testSuccessfulCopyRetryClosesTheResolvedFailureDetails() async throws {
        let pinned = Snip(content: "Retry copy", origin: .quickEntry, pinnedAt: Date())
        let model = AppModel(library: InMemorySnipLibrary(snips: [pinned]), defaults: defaults())
        await model.reload()
        model.presentError(SnipLibraryError.attachmentCopyFailed, operation: "clipboard.write")
        let failure = try XCTUnwrap(model.latestFailure)
        model.showLatestErrorDetails()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-resolved-details-\(UUID())"))

        let copied = await model.placeOnClipboardNow(.snips([pinned]), to: pasteboard)

        XCTAssertTrue(copied)
        XCTAssertNil(model.errorDetails, "Mac closes the details of the failure a retry resolved.")
        XCTAssertNil(model.presentedError)
        XCTAssertEqual(model.latestFailure?.id, failure.id)
        XCTAssertEqual(model.toast?.message, "Snapped")
        XCTAssertNil(model.toast?.action)
    }

    @MainActor
    func testRepeatedAttachmentPreparationFailureIsRecordedOnceWhilePresented() {
        let probe = MacDiagnosticRecorderProbe()
        let model = AppModel(
            library: InMemorySnipLibrary(snips: []), defaults: defaults(), diagnostics: probe.recorder
        )
        let defaultTitle = AppFailure(message: "", operation: "attachment.prepare", diagnosticCode: "").title

        model.presentError(SnipLibraryError.attachmentCopyFailed, operation: "attachment.prepare")
        model.presentError(SnipLibraryError.attachmentCopyFailed, operation: "attachment.prepare")
        XCTAssertEqual(probe.events.count, 1, "The same presented preparation failure is recorded once.")

        model.presentError("Download failed", title: defaultTitle, operation: "attachment.prepare",
                           diagnosticCode: "attachment.download")
        model.presentError("Download failed", title: defaultTitle, operation: "attachment.prepare",
                           diagnosticCode: "attachment.download")
        XCTAssertEqual(probe.events.count, 2)
        model.presentError("Download failed", operation: "attachment.prepare", diagnosticCode: "attachment.download")
        XCTAssertEqual(probe.events.count, 3, "Only the caller's explicit title identifies the presentation.")

        model.presentError("Download failed", operation: "attachment.prepare",
                           diagnosticCode: "attachment.download", presentation: .detailsOnly)
        XCTAssertEqual(probe.events.count, 3)
        XCTAssertNil(model.presentedError)
        model.presentError("Download failed", operation: "attachment.prepare", diagnosticCode: "attachment.download")
        XCTAssertEqual(probe.events.count, 4, "A failure that is no longer presented is recorded again.")

        model.dismissPresentedError()
        model.presentError("Download failed", operation: "attachment.prepare", diagnosticCode: "attachment.download")
        XCTAssertEqual(probe.events.count, 5)

        model.presentError("Copy failed", operation: "clipboard.write", diagnosticCode: "pasteboard.writeFailed")
        model.presentError("Copy failed", operation: "clipboard.write", diagnosticCode: "pasteboard.writeFailed")
        XCTAssertEqual(probe.events.count, 7, "Other operations record every presented failure.")
    }
}
