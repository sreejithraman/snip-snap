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
    func testSlowerCopyCannotOverwriteANewerCopy() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("large-copy.bin")
        try Data(
            repeating: 0,
            count: ClipboardHistoryState.representationByteLimit
        ).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Older mixed copy",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let mixedID = try XCTUnwrap(added?.id)
        let exportGate = PausingPasteboardExportPreparer()
        let model = AppModel(
            library: repository,
            defaults: defaults(),
            preparePasteboardExport: exportGate.prepare
        )
        await model.reload()
        let mixed = try XCTUnwrap(model.snips.first(where: { $0.id == mixedID }))
        let newer = Snip(content: "Newer plain copy", origin: .quickEntry)
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-copy-race-\(UUID())"))

        let olderAccepted = model.placeOnClipboard(
            .snips([mixed]),
            feedback: .silent,
            to: pasteboard
        )
        await exportGate.waitUntilPreparationStarts()
        let newerCopied = await model.placeOnClipboardNow(
            .snips([newer]),
            feedback: .silent,
            to: pasteboard
        )
        await model.waitForPendingClipboardWrite()
        await exportGate.waitUntilCancellationIsObserved()

        XCTAssertTrue(olderAccepted)
        XCTAssertTrue(newerCopied)
        let observedCancellation = await exportGate.didObserveCancellation()
        XCTAssertTrue(observedCancellation)
        XCTAssertEqual(pasteboard.string(forType: .string), "Newer plain copy")
    }

    @MainActor
    func testPendingCopyCannotOverwriteANewerExternalClipboardWrite() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("external-race.bin")
        try Data(
            repeating: 0,
            count: ClipboardHistoryState.representationByteLimit
        ).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Pending mixed copy",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let mixedID = try XCTUnwrap(added?.id)
        let exportGate = PausingPasteboardExportPreparer(throwsAfterRelease: true)
        let model = AppModel(
            library: repository,
            defaults: defaults(),
            preparePasteboardExport: exportGate.prepare
        )
        await model.reload()
        let mixed = try XCTUnwrap(model.snips.first(where: { $0.id == mixedID }))
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-external-race-\(UUID())"))

        XCTAssertTrue(model.placeOnClipboard(
            .snips([mixed]),
            feedback: .silent,
            to: pasteboard
        ))
        await exportGate.waitUntilPreparationStarts()
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("External copy", forType: .string))
        await exportGate.release()
        await model.waitForPendingClipboardWrite()

        XCTAssertEqual(pasteboard.string(forType: .string), "External copy")
        XCTAssertNil(model.presentedError)
    }

    @MainActor
    func testCancellingAwaitedCopyStopsPendingExport() async {
        let exportGate = PausingPasteboardExportPreparer(
            returnsNonCancellationError: true
        )
        let model = AppModel(
            library: InMemorySnipLibrary(snips: []),
            defaults: defaults(),
            preparePasteboardExport: exportGate.prepare
        )
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-copy-caller-cancel-\(UUID())"))
        let copy = Task { @MainActor in
            await model.placeOnClipboardNow(
                .snips([Snip(content: "Cancelled copy", origin: .quickEntry)]),
                feedback: .silent,
                to: pasteboard
            )
        }

        await exportGate.waitUntilPreparationStarts()
        copy.cancel()
        let copied = await copy.value

        let observedCancellation = await exportGate.didObserveCancellation()
        XCTAssertFalse(copied)
        XCTAssertTrue(observedCancellation)
        XCTAssertNil(pasteboard.string(forType: .string))
        XCTAssertNil(model.presentedError)
    }

    @MainActor
    func testNewerCopyCancelsPendingAttachmentPreparation() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("cancel-copy.txt")
        try Data("Attachment".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Older remote copy",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let snip = try XCTUnwrap(added)
        let attachment = try XCTUnwrap(snip.attachments.first)
        try FileManager.default.removeItem(at: repository.attachmentURL(for: attachment))
        let handler = CancellableMacAttachmentHandler(url: source)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]),
            defaults: defaults(),
            cloudSyncHandler: handler
        )
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-copy-cancel-\(UUID())"))

        let olderCopy = Task { @MainActor in
            await model.placeOnClipboardNow(
                .snips([snip]),
                feedback: .silent,
                to: pasteboard
            )
        }
        await handler.waitUntilPreparationStarts()
        let newerCopied = await model.placeOnClipboardNow(
            .snips([Snip(content: "Newer copy", origin: .quickEntry)]),
            feedback: .silent,
            to: pasteboard
        )
        let olderCopied = await olderCopy.value

        let observedCancellation = await handler.didObserveCancellation()
        XCTAssertTrue(newerCopied)
        XCTAssertFalse(olderCopied)
        XCTAssertTrue(observedCancellation)
        XCTAssertEqual(pasteboard.string(forType: .string), "Newer copy")
    }

    @MainActor
    func testNewerLinkedCopyCancelsPendingAttachmentPreparation() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("cancel-linked-copy.txt")
        try Data("Attachment".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Older remote copy",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let older = try XCTUnwrap(added)
        let attachment = try XCTUnwrap(older.attachments.first)
        try FileManager.default.removeItem(at: repository.attachmentURL(for: attachment))
        let newerResult = try await repository.add(
            content: "Newer linked copy",
            origin: .quickEntry
        )
        let newer = try XCTUnwrap(newerResult)
        let handler = CancellableMacAttachmentHandler(url: source)
        let model = AppModel(
            library: repository,
            defaults: defaults(),
            cloudSyncHandler: handler
        )
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-linked-copy-cancel-\(UUID())"))

        let olderCopy = Task { @MainActor in
            await model.copySnipsAndMarkDoneNow([older], to: pasteboard)
        }
        await handler.waitUntilPreparationStarts()
        let newerCopied = await model.copySnipsAndMarkDoneNow([newer], to: pasteboard)
        let olderCopied = await olderCopy.value

        XCTAssertTrue(newerCopied)
        XCTAssertFalse(olderCopied)
        let observedCancellation = await handler.didObserveCancellation()
        XCTAssertTrue(observedCancellation)
        XCTAssertEqual(pasteboard.string(forType: .string), "Newer linked copy")
        XCTAssertEqual(model.snips.first(where: { $0.id == older.id })?.isDone, false)
        XCTAssertEqual(model.snips.first(where: { $0.id == newer.id })?.isDone, true)
    }

    @MainActor
    func testNewerCopyPreventsOlderPostWriteCompletionWhileLibraryIsLocked() async throws {
        let older = Snip(content: "Older copy", origin: .quickEntry)
        let newer = Snip(content: "Newer copy", origin: .quickEntry, pinnedAt: Date())
        let blocker = Snip(content: "Hold the lock", origin: .quickEntry)
        let library = InMemorySnipLibrary(
            snips: [older, newer, blocker],
            suspendsFirstCommand: true
        )
        let model = AppModel(library: library, defaults: defaults())
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-post-write-generation-\(UUID())"))
        let blockerTask = Task { @MainActor in
            await model.update(id: blocker.id, content: "Lock held")
        }
        await library.waitUntilFirstCommandStarts()
        let olderCopy = Task { @MainActor in
            await model.copySnipsAndMarkDoneNow([older], to: pasteboard)
        }
        let olderDidWrite = await waitUntil {
            pasteboard.string(forType: .string) == "Older copy"
        }
        XCTAssertTrue(olderDidWrite)

        let newerCopied = await model.copySnipsAndMarkDoneNow([newer], to: pasteboard)
        await library.resumeFirstCommand()
        let blockerSaved = await blockerTask.value
        let olderCopied = await olderCopy.value

        XCTAssertTrue(newerCopied)
        XCTAssertTrue(blockerSaved)
        XCTAssertTrue(olderCopied)
        XCTAssertEqual(pasteboard.string(forType: .string), "Newer copy")
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == older.id }).isDone)
    }

    @MainActor
    func testSupersededCopyFinishingLateStillLetsNewerCopyMarkDone() async throws {
        let older = Snip(content: "Older copy", origin: .quickEntry)
        let newer = Snip(content: "Newer copy", origin: .quickEntry)
        let exportGate = SupersededCopyExportGate(
            cancelledText: older.content,
            heldText: newer.content
        )
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [older, newer]),
            defaults: defaults(),
            preparePasteboardExport: exportGate.prepare
        )
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-late-superseded-copy-\(UUID())"))
        let olderCopy = Task { @MainActor in
            await model.placeOnClipboardNow(.snips([older]), feedback: .silent, to: pasteboard)
        }
        await exportGate.waitUntilPreparationStarts(for: older.content)
        let newerCopy = Task { @MainActor in
            await model.copySnipsAndMarkDoneNow([newer], to: pasteboard)
        }
        await exportGate.waitUntilPreparationStarts(for: newer.content)

        let olderCopied = await olderCopy.value
        await exportGate.releaseHeldText()
        let newerCopied = await newerCopy.value

        XCTAssertFalse(olderCopied)
        XCTAssertTrue(newerCopied)
        XCTAssertEqual(pasteboard.string(forType: .string), "Newer copy")
        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == newer.id }).isDone)
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == older.id }).isDone)
    }

    @MainActor
    func testRestoringAClipboardEntrySupersedesCopyWaitingToMarkDone() async throws {
        let pasteboard = NSPasteboard(
            name: .init("SnipSnapTests-entry-supersedes-copy-\(UUID().uuidString)")
        )
        let history = ClipboardHistory(
            pasteboard: pasteboard,
            defaults: defaults(),
            storeURL: try storeURL().deletingLastPathComponent()
                .appendingPathComponent("clipboard.json")
        )
        let snip = Snip(content: "Waiting copy", origin: .quickEntry)
        let blocker = Snip(content: "Hold the lock", origin: .quickEntry)
        let library = InMemorySnipLibrary(
            snips: [snip, blocker],
            suspendsFirstCommand: true
        )
        let model = AppModel(
            library: library,
            defaults: defaults(),
            clipboardHistory: history
        )
        await model.reload()
        let entry = ClipboardEntry(
            sourceApplication: "Tests",
            items: [
                ClipboardPayloadItem(
                    representations: [
                        ClipboardRepresentation(
                            type: NSPasteboard.PasteboardType.string.rawValue,
                            data: Data("History item".utf8)
                        )
                    ]
                )
            ]
        )
        let blockerTask = Task { @MainActor in
            await model.update(id: blocker.id, content: "Lock held")
        }
        await library.waitUntilFirstCommandStarts()
        let copy = Task { @MainActor in
            await model.copySnipsAndMarkDoneNow([snip], to: pasteboard)
        }
        let copyDidWrite = await waitUntil {
            pasteboard.string(forType: .string) == "Waiting copy"
        }
        XCTAssertTrue(copyDidWrite)

        XCTAssertTrue(model.placeOnClipboard(.clipboardEntry(entry), feedback: .silent))
        await library.resumeFirstCommand()
        let blockerSaved = await blockerTask.value
        let copied = await copy.value

        XCTAssertTrue(blockerSaved)
        XCTAssertTrue(copied)
        XCTAssertEqual(pasteboard.string(forType: .string), "History item")
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == snip.id }).isDone)
    }

    @MainActor
    func testAdmittedDoneKeepsNewerCopyFailureVisibleAndUndoable() async throws {
        let older = Snip(content: "Older successful copy", origin: .quickEntry)
        let newer = Snip(content: "Newer failed copy", origin: .quickEntry)
        let library = InMemorySnipLibrary(
            snips: [older, newer],
            suspendsFirstCommand: true
        )
        let model = AppModel(
            library: library,
            defaults: defaults(),
            preparePasteboardExport: { text, urls in
                if text == "Newer failed copy" { throw CocoaError(.fileWriteUnknown) }
                return try await SnipPasteboardExport.preparingClipboardExport(
                    text: text, attachmentURLs: urls
                )
            }
        )
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-admitted-done-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        let olderCopy = Task { @MainActor in
            await model.copySnipsAndMarkDoneNow([older], to: pasteboard)
        }
        await library.waitUntilFirstCommandStarts()

        let newerCopied = await model.copySnipsAndMarkDoneNow([newer], to: pasteboard)
        let newerFailure = model.latestFailure
        let newerWarningAction = model.toast?.action
        let clipboardRevision = pasteboard.changeCount
        await library.resumeFirstCommand()
        let olderCopied = await olderCopy.value

        XCTAssertTrue(olderCopied)
        XCTAssertFalse(newerCopied)
        let failure = try XCTUnwrap(newerFailure)
        XCTAssertEqual(failure.operation, "clipboard.export")
        XCTAssertEqual(newerWarningAction, .showErrorDetails(failure.id))
        XCTAssertNotNil(model.presentedError)
        XCTAssertEqual(model.latestFailure?.id, failure.id)
        XCTAssertEqual(model.inlineFailure?.id, failure.id)
        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == older.id }).isDone)
        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == newer.id }).isDone)
        let undo = try XCTUnwrap(model.toast)
        XCTAssertEqual(undo.action, .undoDone)
        XCTAssertEqual(pasteboard.string(forType: .string), "Older successful copy")
        XCTAssertEqual(pasteboard.changeCount, clipboardRevision)

        await model.performToastActionNow(undo)

        XCTAssertFalse(try XCTUnwrap(model.snips.first { $0.id == older.id }).isDone)
        XCTAssertEqual(model.inlineFailure?.id, failure.id)
        XCTAssertEqual(pasteboard.string(forType: .string), "Older successful copy")
        XCTAssertEqual(pasteboard.changeCount, clipboardRevision)
    }

    @MainActor
    func testCancellingCopyDuringAttachmentPreparationDoesNotShowAnError() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("caller-cancel.txt")
        try Data("Attachment".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Remote copy",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let snip = try XCTUnwrap(added)
        let attachment = try XCTUnwrap(snip.attachments.first)
        try FileManager.default.removeItem(at: repository.attachmentURL(for: attachment))
        let handler = CancellableMacAttachmentHandler(
            url: source,
            returnsNonCancellationError: true
        )
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]),
            defaults: defaults(),
            cloudSyncHandler: handler
        )
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-attachment-cancel-\(UUID())"))
        let copy = Task { @MainActor in
            await model.placeOnClipboardNow(
                .snips([snip]),
                feedback: .silent,
                to: pasteboard
            )
        }

        await handler.waitUntilPreparationStarts()
        copy.cancel()
        let copied = await copy.value

        XCTAssertFalse(copied)
        XCTAssertNil(model.presentedError)
        XCTAssertNil(pasteboard.string(forType: .string))
    }
}

private actor CancellableMacAttachmentHandler: OptionalCloudSyncHandling {
    private let url: URL
    private let returnsNonCancellationError: Bool
    private var preparationStarted = false
    private var observedCancellation = false

    init(url: URL, returnsNonCancellationError: Bool = false) {
        self.url = url
        self.returnsNonCancellationError = returnsNonCancellationError
    }

    func syncWhenPossible() async {}
    func isCloudSyncActive() async throws -> Bool { true }
    func syncedAttachmentStates() async throws -> [UUID: SyncedAttachmentTransferState] { [:] }

    func prepareSyncedAttachment(
        _ id: UUID,
        for use: SyncedAttachmentUse
    ) async throws -> URL {
        preparationStarted = true
        do {
            try await Task.sleep(nanoseconds: 60_000_000_000)
        } catch is CancellationError {
            observedCancellation = true
            if returnsNonCancellationError {
                throw MacAttachmentPreparationError.unavailable
            }
            throw CancellationError()
        }
        return url
    }


    func waitUntilPreparationStarts() async {
        while !preparationStarted {
            await Task.yield()
        }
    }

    func didObserveCancellation() -> Bool {
        observedCancellation
    }

}

/// Holds one copy's export until it is cancelled and the held export has started; holds that one until released.
private actor SupersededCopyExportGate {
    private let cancelledText: String
    private let heldText: String
    private var startedTexts: Set<String> = []
    private var isHeldTextReleased = false

    init(cancelledText: String, heldText: String) {
        self.cancelledText = cancelledText
        self.heldText = heldText
    }

    func prepare(text: String, attachmentURLs: [URL]) async throws -> SnipPasteboardExport {
        startedTexts.insert(text)
        if text == cancelledText {
            while !Task.isCancelled || !startedTexts.contains(heldText) {
                await Task.yield()
            }
        } else if text == heldText {
            while !isHeldTextReleased {
                await Task.yield()
            }
        }
        return try await SnipPasteboardExport.preparingClipboardExport(
            text: text,
            attachmentURLs: attachmentURLs
        )
    }

    func waitUntilPreparationStarts(for text: String) async {
        while !startedTexts.contains(text) {
            await Task.yield()
        }
    }

    func releaseHeldText() {
        isHeldTextReleased = true
    }
}
