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
    func testMacDelayedCancelDoesNotClearNewerBackupPreview() async throws {
        let root = try storeURL().deletingLastPathComponent()
        let firstURL = root.appendingPathComponent("cancel-first.json")
        let secondURL = root.appendingPathComponent("cancel-second.json")
        let target = try JSONSnipLibrary(fileURL: root.appendingPathComponent("cancel-target.json"))
        let firstBackup = try JSONSnipLibrary(fileURL: firstURL)
        let secondBackup = try JSONSnipLibrary(fileURL: secondURL)
        _ = try await firstBackup.add(content: "First", origin: .quickEntry)
        _ = try await secondBackup.add(content: "Second", origin: .quickEntry)
        let (staging, stageStarted) = AsyncStream<Void>.makeStream()
        let (resume, resumeStaging) = AsyncStream<Void>.makeStream()
        let actions = DirectSnipLibraryUserActions(
            library: target,
            previewBackupImport: { url, library in
                if url == secondURL {
                    stageStarted.finish()
                    var iterator = resume.makeAsyncIterator()
                    _ = await iterator.next()
                }
                return try await SnipLibraryImport.preview(backupURL: url, target: library)
            }
        )

        let model = AppModel(library: target, defaults: defaults(), userActions: actions)
        await model.previewBackupImport(from: firstURL)
        let first = try XCTUnwrap(model.pendingImportPreview)
        let replacement = Task { await model.previewBackupImport(from: secondURL) }
        var iterator = staging.makeAsyncIterator()
        _ = await iterator.next()
        XCTAssertEqual(model.pendingImportPreview, first)
        model.cancelBackupImport()
        XCTAssertNil(model.pendingImportPreview)
        resumeStaging.finish()
        await replacement.value

        let second = try XCTUnwrap(model.pendingImportPreview)
        XCTAssertNotEqual(second.id, first.id)
        await model.confirmBackupImport()
        XCTAssertEqual(model.snips.map(\.content), ["Second"])
    }

    @MainActor
    func testCreateBackupWritesPreparedRemoteAttachmentBytes() async throws {
        let store = try storeURL()
        let source = store.deletingLastPathComponent().appendingPathComponent("export.md")
        try Data("Original bytes".utf8).write(to: source)
        let repository = try JSONSnipLibrary(fileURL: store)
        let added = try await repository.add(
            content: "Export attachment",
            origin: .quickEntry,
            attachmentURLs: [source]
        )
        let snip = try XCTUnwrap(added)
        let attachment = try XCTUnwrap(snip.attachments.first)
        let readyURL = store.deletingLastPathComponent().appendingPathComponent("export-ready.md")
        try Data("Prepared bytes".utf8).write(to: readyURL)
        let handler = MacOptionalCloudSyncHandlerProbe(urls: [attachment.id: readyURL])
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]),
            defaults: defaults(),
            cloudSyncHandler: handler
        )
        await model.reload()

        let backupURL = store.deletingLastPathComponent().appendingPathComponent("Prepared Backup")
        try await model.createBackup(at: backupURL)
        let backup = try JSONSnipArchiveTransfer.read(from: backupURL)
        let exportedURL = try XCTUnwrap(backup.attachmentURLs[attachment.id])

        XCTAssertNotEqual(exportedURL, readyURL)
        XCTAssertEqual(try String(contentsOf: exportedURL, encoding: .utf8), "Prepared bytes")
        let requests = await handler.preparationRequests()
        XCTAssertEqual(requests, [MacAttachmentPreparationRequest(id: attachment.id, use: .export)])
    }

    @MainActor
    func testCreateBackupIncludesDurableAttachmentAddedAfterModelReload() async throws {
        let store = try storeURL()
        let root = store.deletingLastPathComponent()
        let library = try JSONSnipLibrary(fileURL: store)
        let model = AppModel(library: library, defaults: defaults())
        await model.waitForInitialLoad()
        XCTAssertTrue(model.snips.isEmpty)

        let source = root.appendingPathComponent("externally-added.txt")
        let bytes = Data("Durable attachment imported after the UI snapshot".utf8)
        try bytes.write(to: source)
        let added = try await library.add(
            content: "Imported elsewhere", origin: .quickEntry, attachmentURLs: [source]
        )
        let attachment = try XCTUnwrap(added?.attachments.first)

        let backupURL = root.appendingPathComponent("Fresh Archive Backup")
        try await model.createBackup(at: backupURL)

        let backup = try JSONSnipArchiveTransfer.read(from: backupURL)
        let savedAttachment = try XCTUnwrap(backup.attachmentURLs[attachment.id])
        XCTAssertEqual(try Data(contentsOf: savedAttachment), bytes)
        XCTAssertEqual(backup.snips.first?.content, "Imported elsewhere")
        XCTAssertTrue(model.snips.isEmpty)
    }

    @MainActor
    func testCreateBackupStagesEachAttachmentBeforeNextDownloadEvictsIt() async throws {
        let store = try storeURL()
        let root = store.deletingLastPathComponent()
        let repository = try JSONSnipLibrary(fileURL: store)
        let firstBytes = Data("First attachment".utf8)
        let secondBytes = Data("Second attachment".utf8)
        let firstSource = root.appendingPathComponent("first.txt")
        let secondSource = root.appendingPathComponent("second.txt")
        try firstBytes.write(to: firstSource)
        try secondBytes.write(to: secondSource)
        let addedFirst = try await repository.add(
            content: "First", origin: .quickEntry, attachmentURLs: [firstSource]
        )
        let addedSecond = try await repository.add(
            content: "Second", origin: .quickEntry, attachmentURLs: [secondSource]
        )
        let first = try XCTUnwrap(addedFirst)
        let second = try XCTUnwrap(addedSecond)
        let firstAttachment = try XCTUnwrap(first.attachments.first)
        let secondAttachment = try XCTUnwrap(second.attachments.first)
        let cache = root.appendingPathComponent("One-file cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        let handler = EvictingBackupAttachmentHandler(
            cacheDirectory: cache,
            attachmentBytes: [firstAttachment.id: firstBytes, secondAttachment.id: secondBytes]
        )
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [first, second]),
            defaults: defaults(),
            cloudSyncHandler: handler
        )
        await model.reload()

        let backupURL = root.appendingPathComponent("Eviction-safe Backup")
        try await model.createBackup(at: backupURL)

        let backup = try JSONSnipArchiveTransfer.read(from: backupURL)
        let savedFirst = try XCTUnwrap(backup.attachmentURLs[firstAttachment.id])
        let savedSecond = try XCTUnwrap(backup.attachmentURLs[secondAttachment.id])
        XCTAssertEqual(try Data(contentsOf: savedFirst), firstBytes)
        XCTAssertEqual(try Data(contentsOf: savedSecond), secondBytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path).count, 1)
    }

    @MainActor
    func testMacBackupImportWaitsForConfirmation() async throws {
        let targetURL = try storeURL()
        let backupURL = targetURL.deletingLastPathComponent()
            .appendingPathComponent("backup.json")
        let backup = try JSONSnipLibrary(fileURL: backupURL)
        let added = try await backup.add(content: "From backup", origin: .quickEntry)
        let importedID = try XCTUnwrap(added?.id)
        let target = try JSONSnipLibrary(fileURL: targetURL)
        let actions = userActions(for: target)
        let model = AppModel(
            library: target,
            defaults: defaults(),
            userActions: actions
        )
        await model.reload()

        await model.previewBackupImport(from: backupURL)

        XCTAssertEqual(model.pendingImportPreview?.value.addedSnipCount, 1)
        XCTAssertTrue(model.snips.isEmpty)

        await model.confirmBackupImport()

        XCTAssertEqual(model.snips.map(\.id), [importedID])
    }

    @MainActor
    func testBackupImportCannotReplaceAnEditedSearchResult() async throws {
        let root = try storeURL().deletingLastPathComponent()
        let target = try JSONSnipLibrary(fileURL: root.appendingPathComponent("target.json"))
        let source = try await target.createList(name: "Work", systemImage: "folder")
        let added = try await target.add(
            content: "Draft", origin: .quickEntry, listID: source.id
        )
        let edited = try XCTUnwrap(added)
        let backupURL = root.appendingPathComponent("backup.json")
        let backup = try JSONSnipLibrary(fileURL: backupURL)
        _ = try await backup.createList(name: "Work (2)", systemImage: "folder")
        let model = AppModel(library: target, defaults: defaults(), userActions: userActions(for: target))
        await model.reload()
        await model.previewBackupImport(from: backupURL)
        XCTAssertEqual(model.pendingImportPreview?.value.addedListCount, 1)
        model.enterSearch()
        model.query = "Work"
        let opened = await model.beginEditing(edited.id)
        XCTAssertTrue(opened)

        await model.confirmBackupImport()

        XCTAssertEqual(model.editingID, edited.id)
        XCTAssertNotNil(model.pendingImportPreview)
        XCTAssertEqual(model.lists.count, 2)
        XCTAssertTrue(model.filteredSnips.contains { $0.id == edited.id })

        model.cancelEditing()
        await model.confirmBackupImport()
        XCTAssertNil(model.pendingImportPreview)
        XCTAssertEqual(model.lists.count, 3)
    }

    @MainActor
    func testBackupPreviewWaitsForLibraryReplacementAndUsesNewActions() async throws {
        let root = try storeURL().deletingLastPathComponent()
        let backupURL = root.appendingPathComponent("race-backup.json")
        let backup = try JSONSnipLibrary(fileURL: backupURL)
        _ = try await backup.add(content: "From backup", origin: .quickEntry)
        let active = try JSONSnipLibrary(
            fileURL: root.appendingPathComponent("race-active.json")
        )
        let addedActiveSnip = try await active.add(
            content: "Pending delete",
            origin: .quickEntry
        )
        let activeSnip = try XCTUnwrap(addedActiveSnip)
        let replacement = try JSONSnipLibrary(
            fileURL: root.appendingPathComponent("replacement.json")
        )
        let gatedActions = GatedDiscardUserActions(base: userActions(for: active))
        let factory: SnipLibraryUserActionsFactory = { library in
            DirectSnipLibraryUserActions(
                library: library,
                previewBackupImport: { backupURL, target in
                    try await SnipLibraryImport.preview(
                        backupURL: backupURL,
                        target: target
                    )
                }
            )
        }
        let model = AppModel(
            library: active,
            defaults: defaults(),
            userActions: gatedActions,
            userActionsFactory: factory
        )
        await model.reload()
        model.selection = [activeSnip.id]
        await model.deleteSelectionNow()
        XCTAssertEqual(model.toast?.action, .undoDelete)

        let replacementTask = Task { @MainActor in
            await model.replaceLibrary(replacement, recoveryScope: nil)
        }
        await gatedActions.waitUntilDiscardStarts()
        var previewStarted = false
        let previewTask = Task { @MainActor in
            previewStarted = true
            await model.previewBackupImport(from: backupURL)
        }
        let didStartPreview = await waitUntil { previewStarted }
        XCTAssertTrue(didStartPreview)
        await Task.yield()
        await gatedActions.resumeDiscard()
        await replacementTask.value
        await previewTask.value

        XCTAssertEqual(model.pendingImportPreview?.value.addedSnipCount, 1)
    }

    @MainActor
    func testMacBackupPickerAndModelImportAnAttachmentBackupFolder() async throws {
        let root = try storeURL().deletingLastPathComponent()
        let inputURL = root.appendingPathComponent("attachment.txt")
        let bytes = Data("folder attachment".utf8)
        try bytes.write(to: inputURL)
        let sourceURL = root.appendingPathComponent("Source/source.json")
        let source = try JSONSnipLibrary(fileURL: sourceURL)
        _ = try await source.perform(
            .add(
                content: "From folder backup",
                origin: .quickEntry,
                source: nil,
                listID: SnipList.inboxID,
                attachmentURLs: [inputURL],
                requestID: UUID(),
                now: Date(timeIntervalSince1970: 100)
            ),
            sortedBy: .chronological
        )
        let backupFolder = root.appendingPathComponent("Backup", isDirectory: true)
        try JSONSnipArchiveTransfer.write(try await source.archive(), to: backupFolder)
        let targetURL = root.appendingPathComponent("Target/target.json")
        let target = try JSONSnipLibrary(fileURL: targetURL)
        let model = AppModel(
            library: target,
            defaults: defaults(),
            userActions: userActions(for: target)
        )
        await model.reload()

        await model.previewBackupImport(from: backupFolder)

        XCTAssertEqual(model.pendingImportPreview?.value.addedAttachmentCount, 1)
        XCTAssertTrue(model.snips.isEmpty)
        await model.confirmBackupImport()
        let attachmentID = try XCTUnwrap(model.snips.first?.attachments.first?.id)
        let targetSnapshot = try await target.checkedSnapshot(sortedBy: .chronological)
        let savedURL = try XCTUnwrap(targetSnapshot.attachmentURLs[attachmentID])
        XCTAssertEqual(try Data(contentsOf: savedURL), bytes)
    }

    @MainActor
    func testMacBackupImportPreviewNamesAnAddedEmptyList() async throws {
        let targetURL = try storeURL()
        let backupURL = targetURL.deletingLastPathComponent()
            .appendingPathComponent("empty-list-backup.json")
        let backup = try JSONSnipLibrary(fileURL: backupURL)
        _ = try await backup.perform(
            .createList(name: "Empty", systemImage: "tray"),
            sortedBy: .manual
        )
        let target = try JSONSnipLibrary(fileURL: targetURL)
        let model = AppModel(
            library: target,
            defaults: defaults(),
            userActions: userActions(for: target)
        )
        await model.reload()

        await model.previewBackupImport(from: backupURL)

        XCTAssertEqual(model.pendingImportPreview?.value.addedListCount, 1)
        XCTAssertEqual(model.importPreviewSummary, "0 snips, 1 new list")
    }
}

private actor EvictingBackupAttachmentHandler: OptionalCloudSyncHandling {
    let cacheDirectory: URL
    let attachmentBytes: [UUID: Data]
    private var cachedURL: URL?

    init(cacheDirectory: URL, attachmentBytes: [UUID: Data]) {
        self.cacheDirectory = cacheDirectory
        self.attachmentBytes = attachmentBytes
    }

    func syncWhenPossible() async {}
    func isCloudSyncActive() async throws -> Bool { true }
    func syncedAttachmentStates() async throws -> [UUID: SyncedAttachmentTransferState] { [:] }

    func prepareSyncedAttachment(_ id: UUID, for use: SyncedAttachmentUse) async throws -> URL {
        if let cachedURL {
            try FileManager.default.removeItem(at: cachedURL)
        }
        guard let bytes = attachmentBytes[id] else {
            throw SnipLibraryError.attachmentCopyFailed
        }
        let url = cacheDirectory.appendingPathComponent(id.uuidString)
        try bytes.write(to: url)
        cachedURL = url
        return url
    }
}
