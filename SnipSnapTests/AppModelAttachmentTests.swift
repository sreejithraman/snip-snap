import XCTest
import AppKit
import SnipSnapCore
@testable import SnipSnap
@testable import SnipSnapPersistence

extension AppModelTests {
    @MainActor
    func testCopyDoneAndSendFinishWhileAttachmentStatusIsHeld() async throws {
        for action in ["Copy", "Done", "Send"] {
            let store = try storeURL()
            let bytes = [Data([0, 1, 255]), Data("Second captured file".utf8)]
            let files = [store.deletingLastPathComponent().appendingPathComponent("first.bin"),
                         store.deletingLastPathComponent().appendingPathComponent("second.txt")]
            for (file, data) in zip(files, bytes) { try data.write(to: file) }
            let repository = try JSONSnipLibrary(fileURL: store)
            let added = try await repository.add(content: "Captured text", origin: .quickEntry, attachmentURLs: files)
            let snip = try XCTUnwrap(added)
            let handler = MacHeldAttachmentStatusHandler()
            let model = AppModel(library: repository, defaults: defaults(), librarySync: handler, attachmentHandler: handler)
            await model.waitForInitialLoad()
            let reading = Task { try await handler.syncedAttachmentStates() }
            let deadline = ContinuousClock.now + .seconds(2)
            while await !handler.isReadHeld, ContinuousClock.now < deadline { await Task.yield() }
            let held = await handler.isReadHeld
            XCTAssertTrue(held)
            let pasteboard = NSPasteboard(name: .init("SnipSnapTests-held-status-\(UUID())"))
            let finished = expectation(description: "\(action) finishes before status is released")
            let performing = Task {
                switch action {
                case "Copy":
                    let copied = await model.copySnipsAndMarkDoneNow([snip], to: pasteboard)
                    XCTAssertTrue(copied)
                case "Done": await model.toggleDoneNow(id: snip.id, to: pasteboard)
                default:
                    let sent = await model.saveComposerDraft(content: "Send locally", listID: SnipList.inboxID)
                    XCTAssertTrue(sent)
                }
                finished.fulfill()
            }
            await fulfillment(of: [finished], timeout: 2)
            let persisted = try await JSONSnipLibrary(fileURL: store).checkedSnapshot(sortedBy: .manual)
            if action == "Send" {
                XCTAssertTrue(persisted.snips.contains { $0.content == "Send locally" })
                XCTAssertTrue(model.snips.contains { $0.content == "Send locally" })
                XCTAssertEqual(model.composerDraft(for: SnipList.inboxID).text, "")
            } else {
                XCTAssertEqual(persisted.snips.first?.isDone, true)
                XCTAssertEqual(model.toast?.action, .undoDone)
                XCTAssertEqual(pasteboard.string(forType: .string), "Captured text")
                let copiedFiles = pasteboard.pasteboardItems?.compactMap {
                    $0.string(forType: .fileURL).flatMap(URL.init(string:))
                }.filter { ["first.bin", "second.txt"].contains($0.lastPathComponent) } ?? []
                XCTAssertEqual(try copiedFiles.map { try Data(contentsOf: $0) }, bytes)
                let undo = try XCTUnwrap(model.toast)
                await model.performToastActionNow(undo)
                let restored = try await repository.checkedSnapshot(sortedBy: .manual)
                XCTAssertEqual(restored.snips.first?.isDone, false)
            }
            XCTAssertNil(model.presentedError)
            await handler.releaseRead()
            _ = try await reading.value
            await performing.value
            let explicitSyncs = await handler.explicitSyncs
            XCTAssertEqual(explicitSyncs, 0)
        }
    }

    @MainActor
    func testSavingAClipboardFileWithAnImagePreviewCreatesOneAttachment() async throws {
        let url = try storeURL()
        let source = url.deletingLastPathComponent().appendingPathComponent("preview.png")
        try Data([1, 2, 3]).write(to: source)
        let entry = ClipboardEntry(
            sourceApplication: "Tests",
            items: [
                ClipboardPayloadItem(representations: [
                    ClipboardRepresentation(type: NSPasteboard.PasteboardType.fileURL.rawValue, data: Data(source.absoluteString.utf8)),
                    ClipboardRepresentation(type: NSPasteboard.PasteboardType.png.rawValue, data: Data([4, 5, 6]))
                ])
            ]
        )
        let model = AppModel(library: try JSONSnipLibrary(fileURL: url), defaults: defaults())
        await model.reload()

        let saved = await model.saveClipboardEntry(entry)
        XCTAssertTrue(saved)
        XCTAssertEqual(model.snips.first?.attachments.count, 1)
    }

    @MainActor
    func testSavingAClipboardEntryToAChosenListLeavesTheActiveListAlone() async throws {
        let model = AppModel(library: try JSONSnipLibrary(fileURL: try storeURL()), defaults: defaults())
        await model.reload()
        let created = await model.createList(name: "Errands", systemImage: "cart")
        XCTAssertTrue(created)
        let errands = try XCTUnwrap(model.lists.first { $0.name == "Errands" })
        XCTAssertEqual(model.activeListID, errands.id)

        let entry = ClipboardEntry(items: [ClipboardEntry.textPayload("Mint basil")])
        let saved = await model.saveClipboardEntry(entry, to: SnipList.inboxID)
        XCTAssertTrue(saved)
        XCTAssertEqual(model.snips.first { $0.content == "Mint basil" }?.listID, SnipList.inboxID)
        XCTAssertEqual(model.activeListID, errands.id)
    }

    @MainActor
    func testClipboardEntriesDroppedOnAListTabBecomeItsSnips() async throws {
        let model = AppModel(library: try JSONSnipLibrary(fileURL: try storeURL()), defaults: defaults())
        await model.reload()
        let created = await model.createList(name: "Errands", systemImage: "cart")
        XCTAssertTrue(created)
        let errands = try XCTUnwrap(model.lists.first { $0.name == "Errands" })
        model.activeListID = SnipList.inboxID
        let entries = ["Mint basil", "Cedar pine"].map { ClipboardEntry(items: [ClipboardEntry.textPayload($0)]) }

        // A list tab reads the dragged entries' IDs back from the drag.
        let provider = NSItemProvider()
        let ids = try JSONEncoder().encode(ClipboardDragPayload(ids: entries.map(\.id)))
        provider.registerDataRepresentation(for: .snipSnapClipboardDrag) { load in
            load(ids, nil)
            return nil
        }
        let dropped = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: PanelDropPayload.self) { continuation.resume(with: $0) }
        }
        guard case .clipboard(let payload) = dropped else { return XCTFail("Expected Clipboard entries") }
        XCTAssertEqual(payload.ids, entries.map(\.id))

        await model.saveClipboardEntries(entries, to: errands.id)
        let saved = model.snips.filter { $0.listID == errands.id }.map(\.content)
        XCTAssertEqual(Set(saved), ["Mint basil", "Cedar pine"])
        XCTAssertEqual(model.activeListID, SnipList.inboxID)
    }

    @MainActor
    func testAttachmentFilesSurviveToastUndoAndAreRemovedAfterTheNextAction() async throws {
        let url = try storeURL()
        let source = url.deletingLastPathComponent().appendingPathComponent("context.md")
        try Data("Context".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: url)
        let addedItem = try await repository.add(
            content: "Attached",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let snip = try XCTUnwrap(addedItem)
        let storedURL = repository.attachmentURL(for: try XCTUnwrap(snip.attachments.first))
        let model = try await loadedModel(over: repository)
        model.selection = [snip.id]

        await model.deleteSelectionNow()
        XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))
        let toast = try XCTUnwrap(model.toast)
        await model.performToastActionNow(toast)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))

        model.selection = [snip.id]
        await model.deleteSelectionNow()
        let didAdd = await model.add(content: "Commits delete", origin: .quickEntry)
        XCTAssertTrue(didAdd)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storedURL.path))
    }

    @MainActor
    func testPreparingACachedAttachmentDoesNotCallCloudHandler() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("cached.md")
        try Data("Cached".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Cached attachment",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let snip = try XCTUnwrap(added)
        let attachment = try XCTUnwrap(snip.attachments.first)
        let handler = MacOptionalCloudSyncHandlerProbe()
        let model = AppModel(
            library: repository,
            defaults: defaults(),
            attachmentHandler: handler
        )
        await model.reload()

        let prepared = try await model.prepareAttachments([attachment], for: .preview)
        let requests = await handler.preparationRequests()

        XCTAssertEqual(prepared[attachment.id], repository.attachmentURL(for: attachment))
        XCTAssertTrue(requests.isEmpty)
    }

    @MainActor
    func testSavingASnipSchedulesCloudSync() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let syncRequested = expectation(description: "Saving requests cloud sync")
        let handler = MacOptionalCloudSyncHandlerProbe(onSchedule: { syncRequested.fulfill() })
        let model = AppModel(
            library: repository,
            defaults: defaults(),
            librarySync: handler,
            attachmentHandler: handler
        )
        await model.reload()

        let added = await model.add(content: "Saved", origin: .quickEntry)
        XCTAssertTrue(added)
        await fulfillment(of: [syncRequested], timeout: 2)

        let scheduleCount = await handler.scheduleCount()
        let syncCount = await handler.syncCount()
        XCTAssertEqual(scheduleCount, 1)
        XCTAssertEqual(syncCount, 0)
    }

    @MainActor
    func testPreparingInvalidCachedPathsDownloadsReadableRegularFiles() async throws {
        let store = try storeURL()
        let root = store.deletingLastPathComponent()
        let directory = root.appendingPathComponent("cached-directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let symlinkTarget = root.appendingPathComponent("symlink-target.md")
        try Data("Target".utf8).write(to: symlinkTarget)
        let symlink = root.appendingPathComponent("cached-symlink.md")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: symlinkTarget)
        let sourceOne = root.appendingPathComponent("one.md")
        let sourceTwo = root.appendingPathComponent("two.md")
        try Data("One".utf8).write(to: sourceOne)
        try Data("Two".utf8).write(to: sourceTwo)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Invalid cached paths",
            origin: .quickEntry,
            attachmentURLs: [sourceOne, sourceTwo]
        )
        let snip = try XCTUnwrap(added)
        let first = try XCTUnwrap(snip.attachments.first)
        let second = try XCTUnwrap(snip.attachments.last)
        let downloadedOne = root.appendingPathComponent("downloaded-one.md")
        let downloadedTwo = root.appendingPathComponent("downloaded-two.md")
        try Data("Ready one".utf8).write(to: downloadedOne)
        try Data("Ready two".utf8).write(to: downloadedTwo)
        let handler = MacOptionalCloudSyncHandlerProbe(urls: [
            first.id: downloadedOne,
            second.id: downloadedTwo,
        ])
        let model = AppModel(
            library: InMemorySnipLibrary(
                snips: [snip],
                attachmentURLs: [first.id: directory, second.id: symlink]
            ),
            defaults: defaults(),
            attachmentHandler: handler
        )
        await model.reload()

        let prepared = try await model.prepareAttachments(snip.attachments, for: .preview)
        let requests = await handler.preparationRequests()

        XCTAssertEqual(prepared, [first.id: downloadedOne, second.id: downloadedTwo])
        XCTAssertEqual(requests.map(\.id), [first.id, second.id])
    }

    @MainActor
    func testPreparingPreviewDownloadsEveryAttachmentForQuickLookNavigation() async throws {
        let store = try storeURL()
        let root = store.deletingLastPathComponent()
        let sourceOne = root.appendingPathComponent("preview-one.md")
        let sourceTwo = root.appendingPathComponent("preview-two.md")
        try Data("One".utf8).write(to: sourceOne)
        try Data("Two".utf8).write(to: sourceTwo)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Preview all",
            origin: .quickEntry,
            attachmentURLs: [sourceOne, sourceTwo]
        )
        let snip = try XCTUnwrap(added)
        let first = try XCTUnwrap(snip.attachments.first)
        let second = try XCTUnwrap(snip.attachments.last)
        let downloadedOne = root.appendingPathComponent("ready-one.md")
        let downloadedTwo = root.appendingPathComponent("ready-two.md")
        try Data("Ready one".utf8).write(to: downloadedOne)
        try Data("Ready two".utf8).write(to: downloadedTwo)
        let handler = MacOptionalCloudSyncHandlerProbe(urls: [
            first.id: downloadedOne,
            second.id: downloadedTwo,
        ])
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]),
            defaults: defaults(),
            attachmentHandler: handler
        )
        await model.reload()

        let preview = try await model.prepareAttachmentPreview(
            snip.attachments,
            selected: second
        )
        let requests = await handler.preparationRequests()

        XCTAssertEqual(preview?.urls, [downloadedOne, downloadedTwo])
        XCTAssertEqual(preview?.selectedURL, downloadedTwo)
        XCTAssertEqual(
            requests,
            [
                MacAttachmentPreparationRequest(id: first.id, use: .preview),
                MacAttachmentPreparationRequest(id: second.id, use: .preview),
            ]
        )
    }

    @MainActor
    func testPreparingRemoteAttachmentsMapsIntentsAndDeduplicatesIDs() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("remote.md")
        try Data("Remote".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Remote attachment",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let attachment = try XCTUnwrap(added?.attachments.first)
        let storedURL = repository.attachmentURL(for: attachment)
        try FileManager.default.removeItem(at: storedURL)
        let downloadedURL = store.deletingLastPathComponent().appendingPathComponent("downloaded.md")
        try Data("Downloaded".utf8).write(to: downloadedURL)
        let handler = MacOptionalCloudSyncHandlerProbe(urls: [attachment.id: downloadedURL])
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [try XCTUnwrap(added)]),
            defaults: defaults(),
            attachmentHandler: handler
        )
        await model.reload()

        let prepared = try await model.prepareAttachments(
            [attachment, attachment],
            for: .open
        )
        let requests = await handler.preparationRequests()

        XCTAssertEqual(prepared, [attachment.id: downloadedURL])
        XCTAssertEqual(
            requests,
            [MacAttachmentPreparationRequest(id: attachment.id, use: .open)]
        )
    }

    @MainActor
    func testAttachmentPreparationFailureCanRetry() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("retry.md")
        try Data("Retry".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Retry attachment",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let attachment = try XCTUnwrap(added?.attachments.first)
        try FileManager.default.removeItem(at: repository.attachmentURL(for: attachment))
        let downloadedURL = store.deletingLastPathComponent().appendingPathComponent("retry-downloaded.md")
        try Data("Ready".utf8).write(to: downloadedURL)
        let handler = MacOptionalCloudSyncHandlerProbe(
            urls: [attachment.id: downloadedURL],
            failuresRemaining: 1
        )
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [try XCTUnwrap(added)]),
            defaults: defaults(),
            attachmentHandler: handler
        )
        await model.reload()

        do {
            _ = try await model.prepareAttachments([attachment], for: .preview)
            XCTFail("Expected the first preparation to fail")
        } catch {
            XCTAssertEqual(error as? MacAttachmentPreparationError, .unavailable)
        }
        let retried = try await model.prepareAttachments([attachment], for: .preview)
        let requests = await handler.preparationRequests()

        XCTAssertEqual(retried[attachment.id], downloadedURL)
        XCTAssertEqual(requests.count, 2)
    }

    @MainActor
    func testEditingDownloadFailureRecordsOneAttachmentPrepareEvent() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("preflight.md")
        try Data("Attachment".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let addedResult = try await repository.add(
            content: "Open attachment",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let added = try XCTUnwrap(addedResult)
        let attachment = try XCTUnwrap(added.attachments.first)
        try FileManager.default.removeItem(at: repository.attachmentURL(for: attachment))
        let handler = MacOptionalCloudSyncHandlerProbe(
            urls: [:],
            failuresRemaining: 2
        )
        let diagnostics = MacDiagnosticRecorderProbe()
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [added]),
            defaults: defaults(),
            attachmentHandler: handler,
            diagnostics: diagnostics.recorder
        )
        await model.reload()

        let didBeginEditing = await model.beginEditing(added.id)
        XCTAssertFalse(didBeginEditing)
        XCTAssertNotNil(model.presentedError)
        XCTAssertEqual(diagnostics.events.count, 1)
        XCTAssertEqual(diagnostics.events.first?.operation, "attachment.prepare")
        XCTAssertEqual(diagnostics.events.first?.outcome, .failed)
        XCTAssertEqual(diagnostics.events.first?.visibility, .user)
        XCTAssertEqual(diagnostics.events.first?.errorCode, "other.UnknownError")

        do {
            try await model.createBackup(at: store.deletingLastPathComponent().appendingPathComponent("Failed Backup"))
            XCTFail("Expected backup export to preserve the attachment preparation failure")
        } catch let error as ArchiveAttachmentPreparationError {
            XCTAssertEqual(
                diagnosticErrorCode(error.underlying),
                "other.MacAttachmentPreparationError"
            )
        }
    }

    @MainActor
    func testCopyingARepeatedRemoteAttachmentWritesOneAttachmentFileObject() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("copy-once.md")
        try Data("One copy".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "First",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let first = try XCTUnwrap(added)
        let attachment = try XCTUnwrap(first.attachments.first)
        let second = Snip(
            content: "Second",
            origin: .quickEntry,
            attachments: [attachment]
        )
        let downloadedURL = store.deletingLastPathComponent().appendingPathComponent("copy-ready.md")
        try Data("Ready".utf8).write(to: downloadedURL)
        let handler = MacOptionalCloudSyncHandlerProbe(urls: [attachment.id: downloadedURL])
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [first, second]),
            defaults: defaults(),
            attachmentHandler: handler
        )
        await model.reload()
        model.selection = [first.id, second.id]
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-copy-once-\(UUID())"))

        let copied = await model.copySnipsAndMarkDoneNow(model.selectedSnips, to: pasteboard)
        let requests = await handler.preparationRequests()
        XCTAssertTrue(copied)

        let fileURLs = pasteboard.pasteboardItems?.compactMap {
            $0.string(forType: .fileURL).flatMap(URL.init(string:))
        } ?? []
        XCTAssertEqual(fileURLs.filter { $0.lastPathComponent == "copy-ready.md" }.count, 1)
        XCTAssertEqual(fileURLs.filter { $0.lastPathComponent == "Snip Snap Snip.md" }.count, 1)
        XCTAssertEqual(requests.count, 1)
    }
}
