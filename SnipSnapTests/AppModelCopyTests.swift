import XCTest
import AppKit
import SnipSnapCore
@testable import SnipSnap
@testable import SnipSnapPersistence

extension AppModelTests {
    @MainActor
    func testCopyMarksDoneAfterPersistedSourceNormalization() async throws {
        try await checkCopyAndDoneAfterMetadataChange(reorder: false)
    }

    @MainActor
    func testCopyMarksDoneAfterUnobservedReordering() async throws {
        try await checkCopyAndDoneAfterMetadataChange(reorder: true)
    }

    @MainActor
    func testDoneControlCopiesAndMarksDoneAfterUnobservedReordering() async throws {
        try await checkCopyAndDoneAfterMetadataChange(reorder: true, useDoneControl: true)
    }

    @MainActor
    private func checkCopyAndDoneAfterMetadataChange(reorder: Bool, useDoneControl: Bool = false) async throws {
        let repository = try SwiftDataSnipLibrary(storeURL: storeURL().appendingPathExtension("store"))
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        let added = await model.add(
            content: "Copy me", origin: reorder ? .quickEntry : .agent,
            source: reorder ? nil : SnipSource(applicationName: "Agent", windowTitle: "Older task")
        )
        XCTAssertTrue(added)
        let snip = try XCTUnwrap(model.snips.first)
        if reorder {
            let otherAdded = await model.add(content: "Keep me", origin: .quickEntry)
            XCTAssertTrue(otherAdded)
            let other = try XCTUnwrap(model.snips.first { $0.id != snip.id })
            _ = try await repository.perform(
                .place(ids: [snip.id], in: snip.listID, before: other.id, basedOn: .manual),
                sortedBy: .manual
            )
        }
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-metadata-copy-\(UUID())"))

        if useDoneControl {
            await model.setDoneNow(true, ids: [snip.id], to: pasteboard)
        } else {
            let copied = await model.copySnipsAndMarkDoneNow([snip], to: pasteboard)
            XCTAssertTrue(copied, "Copy and Done must tolerate metadata changes: \(String(describing: model.latestFailure))")
        }
        XCTAssertNil(model.presentedError)
        XCTAssertEqual(pasteboard.string(forType: .string), "Copy me")
        let saved = try await repository.checkedSnapshot(sortedBy: .manual)
        XCTAssertTrue(try XCTUnwrap(saved.snips.first { $0.id == snip.id }).isDone)
        if reorder {
            let copied = try XCTUnwrap(saved.snips.first { $0.id == snip.id })
            let other = try XCTUnwrap(saved.snips.first { $0.id != snip.id })
            XCTAssertLessThan(copied.manualSortKey, other.manualSortKey)
            XCTAssertFalse(other.isDone)
        }

        let undo = try XCTUnwrap(model.toast)
        XCTAssertEqual(undo.action, .undoDone)
        await model.performToastActionNow(undo)
        let restored = try await repository.checkedSnapshot(sortedBy: .manual)
        XCTAssertFalse(try XCTUnwrap(restored.snips.first { $0.id == snip.id }).isDone)
        XCTAssertEqual(pasteboard.string(forType: .string), "Copy me")
    }

    @MainActor
    func testRapidDoneTogglesOnlyApplyTheSuccessfulCopy() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let added = try await repository.add(content: "Snip", origin: .quickEntry)
        let snip = try XCTUnwrap(added)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()

        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-rapid-check-copy-\(UUID())"))
        let first = Task { @MainActor in
            await model.toggleDoneNow(id: snip.id, to: pasteboard)
        }
        let second = Task { @MainActor in
            await model.toggleDoneNow(id: snip.id, to: pasteboard)
        }
        _ = await (first.value, second.value)

        XCTAssertTrue(try XCTUnwrap(model.snips.first).isDone)
        XCTAssertEqual(pasteboard.string(forType: .string), "Snip")
    }

    @MainActor
    func testCopyUsesCurrentContentInsteadOfViewSnapshot() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let added = try await repository.add(content: "Old content", origin: .quickEntry)
        let original = try XCTUnwrap(added)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        let edited = await model.update(id: original.id, content: "Current content")
        XCTAssertTrue(edited)
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-current-copy-\(UUID())"))

        let copied = await model.copySnipsAndMarkDoneNow([original], to: pasteboard)

        XCTAssertTrue(copied)
        XCTAssertEqual(pasteboard.string(forType: .string), "Current content")
        XCTAssertTrue(try XCTUnwrap(model.snips.first { $0.id == original.id }).isDone)
    }

    @MainActor
    func testCopyDoesNotFinishANewerEditWhileExportPreparationWaits() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let added = try await repository.add(content: "Original content", origin: .quickEntry)
        let original = try XCTUnwrap(added)
        let exportGate = PausingPasteboardExportPreparer()
        let model = AppModel(
            library: repository,
            defaults: defaults(),
            preparePasteboardExport: exportGate.prepare
        )
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-edit-during-copy-\(UUID())"))
        let copy = Task { @MainActor in
            await model.copySnipsAndMarkDoneNow([original], to: pasteboard)
        }
        await exportGate.waitUntilPreparationStarts()

        let edited = await model.update(id: original.id, content: "Edited while copying")
        await exportGate.release()
        let copied = await copy.value

        XCTAssertTrue(edited)
        XCTAssertTrue(copied)
        XCTAssertEqual(pasteboard.string(forType: .string), "Original content")
        let current = try XCTUnwrap(model.snips.first { $0.id == original.id })
        XCTAssertEqual(current.content, "Edited while copying")
        XCTAssertFalse(current.isDone)
    }

    @MainActor
    func testCopyingTextOnlyDoesNotCallCloudHandler() async throws {
        let library = try JSONSnipLibrary(fileURL: storeURL())
        let added = try await library.add(content: "Text only", origin: .quickEntry)
        let snip = try XCTUnwrap(added)
        let handler = MacOptionalCloudSyncHandlerProbe()
        let model = AppModel(
            library: library,
            defaults: defaults(),
            attachmentHandler: handler
        )
        await model.reload()
        model.selection = [snip.id]

        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-copy-check-\(UUID())"))
        let copied = await model.copySnipsAndMarkDoneNow(model.selectedSnips, to: pasteboard)
        let requests = await handler.preparationRequests()
        XCTAssertTrue(copied)
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(pasteboard.string(forType: .string), "Text only")
        XCTAssertTrue(try XCTUnwrap(model.snips.first).isDone)
    }

    @MainActor
    func testPlacingSnipsOnClipboardUsesOnePathForCopyAndSilentDrag() async {
        let snip = Snip(content: "Place me", origin: .quickEntry)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]),
            defaults: defaults()
        )
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-place-snips-\(UUID())"))

        let notified = await model.placeOnClipboardNow(
            .snips([snip]),
            feedback: .notify,
            to: pasteboard
        )
        XCTAssertTrue(notified)
        XCTAssertEqual(pasteboard.string(forType: .string), "Place me")
        XCTAssertEqual(model.toast?.message, "Snapped")

        model.showSnackbar(.deleted(count: 1, id: UUID()))
        let silent = await model.placeOnClipboardNow(
            .snips([snip]),
            feedback: .silent,
            to: pasteboard
        )
        XCTAssertTrue(silent)
        XCTAssertEqual(model.toast?.action, .undoDelete)
        XCTAssertNil(model.clipboardCopyPulse)
    }

    @MainActor
    func testCopyAndFinishReplacesPendingDeleteWithDoneUndo() async throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let added = try await repository.add(content: "Copy me", origin: .quickEntry)
        let snip = try XCTUnwrap(added)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.showSnackbar(.deleted(count: 1, id: UUID()))
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-copy-undo-\(UUID())"))

        let copied = await model.copySnipsAndMarkDoneNow([snip], to: pasteboard)

        XCTAssertTrue(copied)
        XCTAssertTrue(try XCTUnwrap(model.snips.first).isDone)
        XCTAssertEqual(model.toast?.action, .undoDone)
    }

    @MainActor
    func testCopyingMixedSnipKeepsTextAndAttachmentInRichTextTargets() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("mixed-copy.txt")
        try Data("Attachment".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Keep this text",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let snip = try XCTUnwrap(added)
        let model = AppModel(library: repository, defaults: defaults())
        await model.reload()
        model.selection = [snip.id]
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-mixed-copy-\(UUID())"))

        let copied = await model.copySnipsAndMarkDoneNow(model.selectedSnips, to: pasteboard)
        XCTAssertTrue(copied)

        let target = NSTextView()
        target.isRichText = true
        target.importsGraphics = true
        XCTAssertTrue(target.readSelection(from: pasteboard))
        XCTAssertTrue(target.string.contains("Keep this text"))
        var attachmentCount = 0
        target.textStorage?.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: target.textStorage?.length ?? 0)
        ) { value, _, _ in
            if value != nil {
                attachmentCount += 1
            }
        }
        XCTAssertEqual(attachmentCount, 1)
    }

    @MainActor
    func testCopyingMixedSnipKeepsTextAsMarkdownForFileFirstTargets() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("mixed-copy.png")
        let attachmentData = Data([0x89, 0x50, 0x4e, 0x47])
        try attachmentData.write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Explain this image",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let snip = try XCTUnwrap(added)
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-mixed-copy-files-\(UUID())"))
        let history = ClipboardHistory(
            pasteboard: pasteboard,
            defaults: defaults(),
            storeURL: store.deletingLastPathComponent().appendingPathComponent(
                "mixed-copy-clipboard.json"
            )
        )
        let model = AppModel(
            library: repository,
            defaults: defaults(),
            clipboardHistory: history
        )
        await model.reload()
        await history.waitForInitialLoad()

        let copied = await model.placeOnClipboardNow(
            .snips([snip]),
            feedback: .silent,
            to: pasteboard
        )

        XCTAssertTrue(copied)
        let items = try XCTUnwrap(pasteboard.pasteboardItems)
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items[0].string(forType: .string), "Explain this image")
        XCTAssertNotNil(items[0].data(forType: .rtfd))
        XCTAssertTrue(items[1].types.contains(SnipPasteboardMarkdownFile.privateType))
        let fileURLs = items.compactMap { item in
            item.string(forType: .fileURL).flatMap(URL.init(string:))
        }
        XCTAssertEqual(
            fileURLs.map(\.lastPathComponent),
            ["Snip Snap Snip.md", "mixed-copy.png"]
        )
        let markdownURL = try XCTUnwrap(fileURLs.first {
            $0.lastPathComponent == "Snip Snap Snip.md"
        })
        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        XCTAssertEqual(
            markdown,
            "Explain this image\n\n## Attachments\n\n- `mixed-copy.png`\n"
        )
        let copiedAttachment = try XCTUnwrap(fileURLs.first {
            $0.lastPathComponent == "mixed-copy.png"
        })
        XCTAssertEqual(try Data(contentsOf: copiedAttachment), attachmentData)
        XCTAssertEqual(history.entries.first?.fileURLs, [copiedAttachment])
        XCTAssertEqual(items[1].data(forType: SnipPasteboardMarkdownFile.privateType), Data())
        XCTAssertTrue(FileManager.default.fileExists(atPath: markdownURL.path))

        pasteboard.clearContents()
        let removedAfterPasteboardChanged = await waitUntil {
            !FileManager.default.fileExists(atPath: markdownURL.path)
        }
        XCTAssertTrue(removedAfterPasteboardChanged)
    }

    @MainActor
    func testRemovingACopiedAttachmentKeepsItsFileUntilTheCopyAndItsHistoryAreGone() async throws {
        let (model, snip, stored) = try await modelWithStoredAttachment()
        let history = model.clipboardHistory
        let pasteboard = history.pasteboard
        let copied = await model.placeOnClipboardNow(.snips([snip]), feedback: .silent, to: pasteboard)
        XCTAssertTrue(copied)
        XCTAssertEqual(history.entries.first?.fileURLs, [stored])

        try await removeAttachments(from: snip, in: model)
        XCTAssertEqual(try Data(contentsOf: stored), Data("stored".utf8))

        // History still offers the file after something else is copied.
        pasteboard.clearContents()
        try await addSnip(to: model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.path))

        history.clear()
        let cleared = await waitUntil { history.entries.isEmpty }
        XCTAssertTrue(cleared)
        await history.flushPersistence()
        try await addSnip(to: model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
    }

    @MainActor
    func testRemovingAnAttachmentKeepsItsFileWhileACopyFromClearedHistoryOffersIt() async throws {
        let (model, snip, stored) = try await modelWithStoredAttachment()
        let history = model.clipboardHistory
        let copied = await model.placeOnClipboardNow(
            .snips([snip]), feedback: .silent, to: history.pasteboard
        )
        XCTAssertTrue(copied)
        XCTAssertTrue(history.restore(try XCTUnwrap(history.entries.first)))
        history.clear()
        let cleared = await waitUntil { history.entries.isEmpty }
        XCTAssertTrue(cleared)
        await history.flushPersistence()

        try await removeAttachments(from: snip, in: model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.path))

        history.pasteboard.clearContents()
        try await addSnip(to: model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
    }

    @MainActor
    func testCleanupWaitsForAFileOfferedByAnotherAppWithoutAskingForIt() async throws {
        let (model, snip, stored) = try await modelWithStoredAttachment()
        let history = model.clipboardHistory
        history.setPaused(true)
        let provider = ClipboardPrivateDataProvider()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.fileURL])
        history.pasteboard.clearContents()
        XCTAssertTrue(history.pasteboard.writeObjects([item]))

        try await removeAttachments(from: snip, in: model)
        XCTAssertFalse(provider.didRead)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.path))

        history.pasteboard.clearContents()
        try await addSnip(to: model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
    }

    @MainActor
    func testUnreadableClipboardHistoryKeepsRemovedAttachmentFiles() async throws {
        let (model, snip, stored) = try await modelWithStoredAttachment(
            clipboardHistoryData: Data("not clipboard history".utf8)
        )
        try await removeAttachments(from: snip, in: model)

        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.path))
    }

    @MainActor
    func testRemovingAnAttachmentKeepsItsFileForHistoryAnotherAppCopySaved() async throws {
        let (model, snip, stored) = try await modelWithStoredAttachment()
        let root = stored.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let otherCopy = ClipboardHistoryStore(url: root.appendingPathComponent("held-clipboard.json"))
        try await otherCopy.insert(ClipboardEntry(items: [ClipboardPayloadItem(representations: [
            ClipboardRepresentation(type: "public.file-url", data: Data(stored.absoluteString.utf8))
        ])]))
        XCTAssertTrue(model.clipboardHistory.entries.isEmpty)

        try await removeAttachments(from: snip, in: model)

        XCTAssertEqual(try Data(contentsOf: stored), Data("stored".utf8))
    }

    @MainActor
    func testRemovingAnAttachmentKeepsItsFileForTheDraftsThatUseIt() async throws {
        let (model, snip, stored) = try await modelWithStoredAttachment()
        model.replaceDraftAttachments([stored], in: SnipList.inboxID)

        try await removeAttachments(from: snip, in: model)
        XCTAssertEqual(try Data(contentsOf: stored), Data("stored".utf8))

        model.clearDraft(for: SnipList.inboxID)
        try await addSnip(to: model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
    }

    @MainActor
    func testRemovingAnAttachmentKeepsItsFileForADeletedClipboardEntryUndoCanRestore() async throws {
        let (model, snip, stored) = try await modelWithStoredAttachment()
        let history = model.clipboardHistory
        let copied = await model.placeOnClipboardNow(
            .snips([snip]), feedback: .silent, to: history.pasteboard
        )
        XCTAssertTrue(copied)
        history.pasteboard.clearContents()
        model.deleteClipboardEntries([try XCTUnwrap(history.entries.first).id])
        await history.flushPersistence()

        // Changed past the model, so its Undo stays open.
        _ = try await model.session.perform(
            .update(
                id: snip.id, content: snip.content, attachmentURLs: [], expectedUpdatedAt: nil, now: Date()
            ),
            sortedBy: .manual
        )
        try await addSnip(to: model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.path))

        await model.performUndoAction(try XCTUnwrap(model.toast))
        try await addSnip(to: model)
        XCTAssertEqual(history.entries.first?.fileURLs, [stored])
        XCTAssertEqual(try Data(contentsOf: stored), Data("stored".utf8))

        model.deleteClipboardEntries([try XCTUnwrap(history.entries.first).id])
        await history.flushPersistence()
        model.closeSnackbar(try XCTUnwrap(model.toast))
        try await addSnip(to: model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
    }

    /// Other running copies of the app keep a deleted snip's files while its Undo record is there.
    @MainActor
    func testDeletingAClipboardEntryEndsTheSnipUndoItReplaces() async throws {
        let (model, snip, stored) = try await modelWithStoredAttachment()
        let history = model.clipboardHistory
        let copied = await model.placeOnClipboardNow(
            .snips([snip]), feedback: .silent, to: history.pasteboard
        )
        XCTAssertTrue(copied)
        let records = stored.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("PendingUndo").path
        let deleted = await model.deleteSavedSnips(ids: [snip.id])
        XCTAssertTrue(deleted)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: records).count, 1)

        model.deleteClipboardEntries([try XCTUnwrap(history.entries.first).id])
        let clipboardToast = try XCTUnwrap(model.toast)

        let ended = await waitUntil {
            (try? FileManager.default.contentsOfDirectory(atPath: records).isEmpty) == true
        }
        XCTAssertTrue(ended)
        XCTAssertEqual(model.toast?.id, clipboardToast.id)
        let restored = await model.undoClipboardDeletion(clipboardToast)
        XCTAssertTrue(restored)
    }

    @MainActor
    func testRemovingAnAttachmentKeepsItsFileForACopyStillBeingPrepared() async throws {
        let exportGate = PausingPasteboardExportPreparer()
        let (model, snip, stored) = try await modelWithStoredAttachment(
            preparePasteboardExport: exportGate.prepare
        )
        let pasteboard = model.clipboardHistory.pasteboard
        let copying = Task { await model.placeOnClipboardNow(.snips([snip]), feedback: .silent, to: pasteboard) }
        await exportGate.waitUntilPreparationStarts()

        try await removeAttachments(from: snip, in: model)
        await exportGate.release()

        let copied = await copying.value
        XCTAssertTrue(copied)
        XCTAssertEqual(model.clipboardHistory.entries.first?.fileURLs, [stored])
        XCTAssertEqual(try Data(contentsOf: stored), Data("stored".utf8))
    }

    @MainActor
    func testRemovingAnAttachmentKeepsItsFileWhileACaptureHoldsTheClipboard() async throws {
        let (model, snip, stored) = try await modelWithStoredAttachment()
        let capture = model.clipboardHistory.beginSuppression()

        try await removeAttachments(from: snip, in: model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.path))

        model.clipboardHistory.endSuppression(capture)
        try await addSnip(to: model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
    }

    @MainActor
    func testRemovingAnAttachmentKeepsItsFileForAnOpenInlineEdit() async throws {
        let (model, snip, stored) = try await modelWithStoredAttachment()
        let opened = await model.beginEditing(snip.id)
        XCTAssertTrue(opened)
        XCTAssertEqual(model.inlineEditAttachments, [stored])

        // Another part of the app removes it while the edit still shows it.
        _ = try await model.session.perform(
            .update(
                id: snip.id, content: snip.content, attachmentURLs: [], expectedUpdatedAt: nil, now: Date()
            ),
            sortedBy: .manual
        )
        try await addSnip(to: model)
        XCTAssertEqual(try Data(contentsOf: stored), Data("stored".utf8))

        model.cancelEditing()
        try await addSnip(to: model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
    }

    @MainActor
    private func modelWithStoredAttachment(
        clipboardHistoryData: Data? = nil,
        preparePasteboardExport: @escaping @Sendable (String, [URL]) async throws -> SnipPasteboardExport = {
            try await SnipPasteboardExport.preparingClipboardExport(text: $0, attachmentURLs: $1)
        }
    ) async throws -> (AppModel, Snip, stored: URL) {
        let root = try storeURL().deletingLastPathComponent()
        let source = root.appendingPathComponent("stored.txt")
        try Data("stored".utf8).write(to: source)
        let library = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("held.store"))
        let update = try await library.perform(
            .add(
                content: "Has a file", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
                attachmentURLs: [source], requestID: UUID(), now: Date()
            ),
            sortedBy: .manual
        )
        let snip = try XCTUnwrap(update.snapshot.snips.first)
        let stored = try XCTUnwrap(update.snapshot.attachmentURLs[snip.attachments[0].id])
        let historyURL = root.appendingPathComponent("held-clipboard.json")
        try clipboardHistoryData?.write(to: historyURL)
        let history = ClipboardHistory(
            pasteboard: NSPasteboard(name: .init("SnipSnapTests-stored-\(UUID())")),
            defaults: defaults(),
            storeURL: historyURL
        )
        let model = AppModel(
            library: library, defaults: defaults(), clipboardHistory: history,
            preparePasteboardExport: preparePasteboardExport
        )
        await model.reload()
        await history.waitForInitialLoad()
        return (model, snip, stored)
    }

    @MainActor
    private func removeAttachments(from snip: Snip, in model: AppModel) async throws {
        let edited = await model.update(id: snip.id, content: snip.content, attachmentURLs: [])
        XCTAssertTrue(edited)
        // A change keeps the files it drops; the next one removes them if nothing uses them.
        try await addSnip(to: model)
    }

    @MainActor
    private func addSnip(to model: AppModel) async throws {
        _ = try await model.session.perform(
            .add(
                content: UUID().uuidString, origin: .quickEntry, source: nil,
                listID: SnipList.inboxID, attachmentURLs: [], requestID: UUID(), now: Date()
            ),
            sortedBy: .manual
        )
    }

    @MainActor
    func testMixedCopyLeavesClipboardAloneWhenMarkdownStagingFails() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("mixed-copy.png")
        try Data([0x89, 0x50, 0x4e, 0x47]).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Explain this image",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let snip = try XCTUnwrap(added)
        let model = AppModel(
            library: repository,
            defaults: defaults(),
            preparePasteboardExport: { _, _ in
                throw CocoaError(.fileWriteNoPermission)
            }
        )
        await model.reload()
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-mixed-copy-failure-\(UUID())"))
        pasteboard.clearContents()
        pasteboard.setString("Keep this clipboard", forType: .string)

        let copied = await model.placeOnClipboardNow(
            .snips([snip]),
            feedback: .silent,
            to: pasteboard
        )

        XCTAssertFalse(copied)
        XCTAssertEqual(pasteboard.string(forType: .string), "Keep this clipboard")
        XCTAssertNotNil(model.presentedError)
    }

    @MainActor
    func testStagedMarkdownExpiresWhenPasteboardChangedBeforeRetentionStarts() async throws {
        let directory = try storeURL().deletingLastPathComponent()
        let source = directory.appendingPathComponent("retention-race.png")
        try Data([0x89, 0x50, 0x4e, 0x47]).write(to: source)
        let export = try await SnipPasteboardExport.preparingClipboardExport(
            text: "Explain this image",
            attachmentURLs: [source]
        )
        let pasteboard = NSPasteboard(
            name: .init("SnipSnapTests-retention-race-\(UUID())")
        )
        let writeChangeCount = pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects(export.pasteboardWriters()))
        let markdownURL = try XCTUnwrap(
            pasteboard.pasteboardItems?
                .compactMap { $0.string(forType: .fileURL).flatMap(URL.init(string:)) }
                .first { $0.lastPathComponent == "Snip Snap Snip.md" }
        )

        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString("External copy", forType: .string))
        export.retainStagedResources(
            untilPasteboardChanges: pasteboard,
            from: writeChangeCount
        )

        let removed = await waitUntil {
            !FileManager.default.fileExists(atPath: markdownURL.path)
        }
        XCTAssertTrue(removed)
    }

    @MainActor
    func testPlacingSnipsRecordsTheCopyInClipboardHistory() async throws {
        let pasteboard = NSPasteboard(
            name: .init("SnipSnapTests-place-history-\(UUID().uuidString)")
        )
        let history = ClipboardHistory(
            pasteboard: pasteboard,
            defaults: defaults(),
            storeURL: try storeURL().deletingLastPathComponent()
                .appendingPathComponent("clipboard.json")
        )
        let snip = Snip(content: "From a snip", origin: .quickEntry)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]),
            defaults: defaults(),
            clipboardHistory: history
        )
        await model.reload()

        let copied = await model.placeOnClipboardNow(
            .snips([snip]),
            feedback: .notify,
            to: pasteboard
        )

        XCTAssertTrue(copied)
        XCTAssertEqual(history.entries.first?.text, "From a snip")
    }

    @MainActor
    func testPlacingAClipboardEntryRestoresFormsAndPulsesOnlyWhenNotifying() async throws {
        let pasteboard = NSPasteboard(
            name: .init("SnipSnapTests-place-entry-\(UUID().uuidString)")
        )
        let history = ClipboardHistory(
            pasteboard: pasteboard,
            defaults: defaults(),
            storeURL: try storeURL().deletingLastPathComponent()
                .appendingPathComponent("clipboard.json")
        )
        let model = AppModel(
            library: InMemorySnipLibrary(snips: []),
            defaults: defaults(),
            clipboardHistory: history
        )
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

        XCTAssertTrue(model.placeOnClipboard(.clipboardEntry(entry), feedback: .silent))
        XCTAssertEqual(pasteboard.string(forType: .string), "History item")
        XCTAssertNil(model.clipboardCopyPulse)

        XCTAssertTrue(model.placeOnClipboard(.clipboardEntry(entry), feedback: .notify))
        XCTAssertEqual(model.clipboardCopyPulse?.entryID, entry.id)
    }

    @MainActor
    func testCopyFailureDoesNotReplacePasteboardContent() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("copy.md")
        try Data("Copy".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Copy attachment",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let snip = try XCTUnwrap(added)
        let attachment = try XCTUnwrap(snip.attachments.first)
        try FileManager.default.removeItem(at: repository.attachmentURL(for: attachment))
        let handler = MacOptionalCloudSyncHandlerProbe(failuresRemaining: 1)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]),
            defaults: defaults(),
            attachmentHandler: handler
        )
        await model.reload()
        model.selection = [snip.id]
        let pasteboard = NSPasteboard(name: .init("SnipSnapTests-copy-failure-\(UUID())"))
        pasteboard.clearContents()
        pasteboard.setString("Keep this", forType: .string)

        let copied = await model.copySnipsAndMarkDoneNow(model.selectedSnips, to: pasteboard)
        let requests = await handler.preparationRequests()
        XCTAssertFalse(copied)

        XCTAssertEqual(pasteboard.string(forType: .string), "Keep this")
        XCTAssertEqual(
            requests,
            [MacAttachmentPreparationRequest(id: attachment.id, use: .copy)]
        )
    }
}
