#if DEBUG
@testable import SnipSnapCloud
import SnipSnapCore
@testable import SnipSnapPersistence
import SnipSnapTestSupport
import Synchronization
import XCTest
@testable import SnipSnapiOS

@MainActor
final class IOSLibrarySessionsTests: IOSModelTestCase {
    private func deviceSession(
        library: any SnipLibrary = ModelTestLibrary(), shareImports: ShareImportStore? = nil
    ) throws -> IOSAppSession {
        let suite = "test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return IOSAppSession(
            library: library, shareImports: shareImports,
            composer: CompactComposerStorage(defaults: defaults), defaults: defaults
        )
    }

    private func addWork(to accounts: LibraryAccounts) async throws -> UUID {
        await accounts.add(name: "Work") { _ in throw CancellationError() }
        let workID = try XCTUnwrap(accounts.selectedID)
        let suite = LibraryAccount.defaultsSuite(workID)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return workID
    }

    func testSwitchKeepsLibrariesAndInboxDraftsSeparateButSharesDeviceClipboard() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = LibraryAccounts(testRootURL: root)
        let device = try deviceSession()
        let sessions = IOSLibrarySessions(device: device, accounts: accounts)
        await device.model.createSnip(content: "Only here", in: SnipList.inboxID)
        device.composer.draftStore.setText("Device draft", for: SnipList.inboxID)
        device.model.searchText = "Only"
        device.model.isSearchPresented = true
        device.model.beginSelectingSnips()

        let workID = try await addWork(to: accounts)
        let work = sessions.active
        await work.model.load()
        XCTAssertTrue(work.clipboard === device.clipboard)
        XCTAssertFalse(work.syncedContentSettings === device.syncedContentSettings)
        XCTAssertTrue(work.model.snips.isEmpty)
        XCTAssertEqual(work.composer.draftStore.draft(for: SnipList.inboxID).text, "")
        XCTAssertNotEqual(work.composer.pendingSnips.directory, device.composer.pendingSnips.directory)
        XCTAssertFalse(work.model.isSelectingSnips)
        XCTAssertEqual(work.model.searchText, "")
        work.composer.draftStore.setText("Work draft", for: SnipList.inboxID)
        await work.model.createSnip(content: "Only at work", in: SnipList.inboxID)
        await work.model.createList(name: "Project")
        let project = try XCTUnwrap(work.model.lists.first { $0.name == "Project" })
        work.model.selectList(project.id)

        accounts.select(nil)
        XCTAssertTrue(sessions.active === device)
        XCTAssertEqual(device.model.snips.map(\.content), ["Only here"])
        XCTAssertEqual(device.composer.draftStore.draft(for: SnipList.inboxID).text, "Device draft")
        XCTAssertEqual(device.model.selectedList.id, SnipList.inboxID)
        XCTAssertFalse(device.model.isSelectingSnips)
        XCTAssertFalse(device.model.isSearchPresented)
        XCTAssertEqual(device.model.searchText, "")

        accounts.select(workID)
        XCTAssertEqual(sessions.active.model.selectedList.id, project.id)
        XCTAssertEqual(sessions.active.model.snips.map(\.content), ["Only at work"])
        XCTAssertEqual(sessions.active.composer.draftStore.draft(for: SnipList.inboxID).text, "Work draft")
        let restored = IOSLibrarySessions(device: device, accounts: LibraryAccounts(testRootURL: root))
        await restored.active.model.load()
        XCTAssertEqual(restored.active.model.selectedList.id, project.id)
        XCTAssertEqual(restored.active.composer.draftStore.draft(for: SnipList.inboxID).text, "Work draft")
    }

    func testDownloadAppearsInTheAdditionalLibraryDuringItsSync() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = LibraryAccounts(testRootURL: root)
        let sessions = IOSLibrarySessions(device: try deviceSession(), accounts: accounts)
        _ = try await addWork(to: accounts)
        let account = try XCTUnwrap(accounts.selected)
        let work = sessions.active
        await work.model.load()
        _ = try await account.assembly.library.perform(.add(
            content: "Downloaded", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
            attachmentURLs: [], requestID: UUID(), now: Date()
        ), sortedBy: .manual)
        XCTAssertTrue(work.model.snips.isEmpty)

        await account.onDownload?()
        XCTAssertEqual(work.model.snips.map(\.content), ["Downloaded"])
    }

    func testSwitchWaitsForSaveEditAndBackupAndEndsUndo() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = LibraryAccounts(testRootURL: root)
        let library = ModelTestLibrary(suspendsFirstCommand: true)
        let device = try deviceSession(library: library)
        let sessions = IOSLibrarySessions(device: device, accounts: accounts)
        let workID = try await addWork(to: accounts)
        accounts.select(nil)
        let save = Task { await device.model.createSnip(content: "Saved here", in: SnipList.inboxID) }
        await library.waitUntilFirstCommandStarts()
        accounts.select(workID)
        XCTAssertTrue(sessions.active === device)
        await library.resumeFirstCommand()
        _ = await save.value
        let snip = try XCTUnwrap(device.model.snips.first)
        XCTAssertTrue(device.model.beginInlineSnipEdit(snip))
        device.model.snipEditorDraft?.content = "Unsaved edit"
        accounts.select(workID)
        XCTAssertEqual(sessions.active.model.snipEditorDraft?.content, "Unsaved edit")
        device.model.cancelInlineSnipEdit()
        let backup = IOSSettingsBackupLifetime()
        device.settingsBackupLifetime = backup
        backup.begin()
        XCTAssertTrue(backup.chooseBackup())
        accounts.select(workID)
        XCTAssertTrue(sessions.active === device)
        backup.end(library: device.model)
        _ = await device.model.toggleDone(id: snip.id)
        XCTAssertEqual(device.model.toast?.action, .undoDone)
        accounts.select(workID)
        XCTAssertFalse(sessions.active === device)
        XCTAssertNil(sessions.active.model.toast)
        accounts.select(nil)
        XCTAssertNil(sessions.active.model.toast)
    }

    func testEnablingSyncForTheSameAccountKeepsItsUnsavedEdit() async throws {
        let original = Snip(content: "Original", origin: .quickEntry)
        let library = ModelTestLibrary(snips: [original])
        let model = makeModel(library: library)
        await model.load()
        XCTAssertTrue(model.beginInlineSnipEdit(original))
        let draft = try XCTUnwrap(model.snipEditorDraft)
        draft.content = "Still editing"
        await model.replaceLibrary(
            library, recoveryScope: SnipRecoveryScope("test|generation-b"), sameAccount: true
        )
        XCTAssertEqual(model.snipEditorDraft?.content, "Still editing")
        let saved = await draft.save(using: model)
        XCTAssertTrue(saved)
        XCTAssertEqual(model.snips.first?.content, "Still editing")
    }

    func testSwitchPreservesTemporaryAttachmentAndSignOutWaitsUntilItIsRemoved() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = LibraryAccounts(testRootURL: root)
        let sessions = IOSLibrarySessions(device: try deviceSession(), accounts: accounts)
        let workID = try await addWork(to: accounts)
        let storage = sessions.active.composer
        try FileManager.default.createDirectory(at: storage.stagingDirectory, withIntermediateDirectories: true)
        let file = storage.stagingDirectory.appending(path: "work.txt")
        try Data("Work file".utf8).write(to: file)
        storage.addStagedAttachments([file], to: SnipList.inboxID)
        accounts.select(nil)
        XCTAssertTrue(sessions.active.composer.draftStore.draft(for: SnipList.inboxID).attachments.isEmpty)
        await accounts.signOut(workID)
        accounts.select(workID)
        XCTAssertEqual(sessions.active.composer.draftStore.draft(for: SnipList.inboxID).attachments, [file])
        XCTAssertEqual(try Data(contentsOf: file), Data("Work file".utf8))
        storage.draftStore.clear(listID: SnipList.inboxID)
        await accounts.signOut(workID)
        XCTAssertTrue(sessions.active === sessions.device)
        XCTAssertTrue(accounts.accounts.isEmpty)
    }

    func testADamagedLibraryShowsAnErrorAndKeepsItsContentAndShareLists() async throws {
        for isAdditional in [false, true] {
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let shared = root.appending(path: "Shared")
            try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
            let location: SnipLibraryLocation
            if isAdditional {
                let accounts = LibraryAccounts(testRootURL: root, shareRootURL: shared)
                _ = try await addWork(to: accounts)
                location = .appContainer(applicationSupportURL: try XCTUnwrap(accounts.selected).rootURL)
            } else {
                location = .appContainer(applicationSupportURL: root)
            }
            let library = try await ManagedLibraryFixture(modeRootURL: location.syncModeRootURL)
            func launch() async throws -> (IOSLibrarySessions, ShareImportStore) {
                let sessions: IOSLibrarySessions, imports: ShareImportStore
                if isAdditional {
                    let accounts = LibraryAccounts(testRootURL: root, shareRootURL: shared)
                    sessions = IOSLibrarySessions(device: try deviceSession(), accounts: accounts)
                    imports = try XCTUnwrap(accounts.selected?.shareImports)
                } else {
                    imports = ShareImportStore(sharedRootURL: shared)
                    let assembly = SnipLibraryAssembly(
                        library: try SwiftDataSnipLibrary(storeURL: location.storeURL),
                        syncModeRootURL: location.syncModeRootURL
                    )
                    XCTAssertFalse(assembly.libraryUnavailable)
                    let device = try deviceSession(library: assembly.library, shareImports: imports)
                    sessions = IOSLibrarySessions(device: device, accounts: LibraryAccounts(testRootURL: root))
                }
                await sessions.active.launch()
                return (sessions, imports)
            }
            let damaged = SnipLibraryError.invalidStore.localizedDescription

            let (open, imports) = try await launch()
            let model = open.active.model
            XCTAssertEqual(model.snips.map(\.content), [ManagedLibraryFixture.snip])
            let trip = try XCTUnwrap(model.lists.first { $0.name == ManagedLibraryFixture.list })
            model.selectList(trip.id)
            let published = await TestReadiness.wait {
                await imports.availableLists().contains { $0.id == trip.id }
            }
            XCTAssertTrue(published)
            let catalog = await imports.availableLists()

            try library.damage()
            let rows = try StoreSQL.rows(on: library.storeURL)
            await open.active.foreground()
            XCTAssertEqual(model.errorMessage, damaged)
            XCTAssertEqual(model.snips.map(\.content), [ManagedLibraryFixture.snip])
            XCTAssertEqual(model.selectedList.id, trip.id)

            _ = try await imports.save(ShareImportRequest(
                content: "Shared", destinationListID: SnipList.inboxID))
            let (relaunched, _) = try await launch()
            let empty = relaunched.active.model
            XCTAssertEqual(empty.errorMessage, damaged, "additional account: \(isAdditional)")
            XCTAssertEqual(empty.snips, [])
            await relaunched.active.foreground()
            let overwritten = await TestReadiness.wait(timeout: 1) { await imports.availableLists() != catalog }
            XCTAssertFalse(overwritten, "The share sheet must keep its lists")
            XCTAssertEqual(try StoreSQL.rows(on: library.storeURL), rows)

            try library.repair()
            await relaunched.active.foreground()
            XCTAssertNil(empty.errorMessage)
            XCTAssertEqual(Set(empty.snips.map(\.content)), [ManagedLibraryFixture.snip, "Shared"])
            XCTAssertTrue(empty.lists.contains { $0.id == trip.id })
            if isAdditional { XCTAssertEqual(empty.selectedList.id, trip.id) }
        }
    }

    func testShareImportAndLateReloadUseOnlyTheirOwnLibraryAndCatalog() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = root.appending(path: "Shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let deviceImports = ShareImportStore(sharedRootURL: shared)
        let accounts = LibraryAccounts(testRootURL: root, shareRootURL: shared)
        let device = try deviceSession(shareImports: deviceImports)
        let sessions = IOSLibrarySessions(device: device, accounts: accounts)
        _ = try await addWork(to: accounts)
        let work = sessions.active
        let account = try XCTUnwrap(accounts.selected)
        let workImports = try XCTUnwrap(account.shareImports)
        await work.model.createList(name: "Work list")
        let listID = try XCTUnwrap(work.model.lists.first { $0.name == "Work list" }?.id)
        let published = await TestReadiness.wait {
            await workImports.availableLists().contains { $0.id == listID }
        }
        XCTAssertTrue(published)
        _ = try await workImports.save(ShareImportRequest(content: "From Share", destinationListID: listID))
        accounts.select(nil)
        await device.foreground()
        let deviceCatalog = await deviceImports.availableLists()
        XCTAssertFalse(deviceCatalog.contains { $0.id == listID })
        let pending = await workImports.pendingImportCount()
        XCTAssertEqual(pending, 1)
        await work.foreground()
        await account.onReload?(nil)
        XCTAssertEqual(work.model.snips.map(\.content), ["From Share"])
        XCTAssertEqual(work.model.snips.first?.listID, listID)
        XCTAssertTrue(sessions.active.model.snips.isEmpty)
    }

    func testAModeChangeWhileTheDeviceLibraryIsAdoptedNeverPairsItsSnipsWithTheOldScope() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = try SwiftDataSyncModePersistence(rootURL: root)
        let (old, new) = (namespace(), namespace())
        try await persistence.seedEmptyActiveStore(namespace: old)
        let oldScope = SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: old)
        // The mode changes after the app is given the library, and before it reads the snips.
        let changeMode: @Sendable () async throws -> Void = {
            try await persistence.seedEmptyActiveStore(namespace: new)
            _ = try await persistence.activeLibrary().perform(.add(
                content: "New library", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
                attachmentURLs: [], requestID: UUID(), now: Date()
            ), sortedBy: .manual)
        }
        let session = IOSAppSession(
            library: persistence.lazyActiveLibrary(), recoveryScope: oldScope,
            cloudSyncSession: SnipSnapCloudSyncSession(
                synchronize: { .noChange }, enable: { .enabled },
                activeLibrary: {
                    let library = try await persistence.activeLibrary()
                    try await changeMode()
                    return SnipSnapCloudActiveLibrary(library: library, recoveryScope: oldScope)
                },
                unreadActiveLibrary: {
                    let library = persistence.unreadActiveLibrary()
                    try await changeMode()
                    return library
                },
                activeRecoveryScope: { oldScope }
            )
        )

        try await session.adoptActiveLibrary()

        XCTAssertEqual(session.model.snips.map(\.content), ["New library"])
        let scope = await session.model.session.recoveryScope
        XCTAssertEqual(scope, SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: new))
    }

    func testALoadAfterAFailedAdoptionShowsTheNewLibraryWithItsOwnScope() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = try SwiftDataSyncModePersistence(rootURL: root)
        let new = namespace()
        let fails = Mutex(false)
        let session = IOSAppSession(
            library: persistence.lazyActiveLibrary(),
            cloudSyncSession: SnipSnapCloudSyncSession(
                synchronize: { .noChange }, enable: { .enabled },
                activeLibrary: { throw SnipLibraryError.storeUnavailable },
                unreadActiveLibrary: {
                    let unread = persistence.unreadActiveLibrary()
                    return UnreadSnipLibrary(library: unread.library) { sortMode in
                        if fails.withLock({ $0 }) { throw SnipLibraryError.storeUnavailable }
                        return try await unread.read(sortMode)
                    }
                },
                activeRecoveryScope: { nil }
            )
        )
        await session.model.load()
        try await persistence.seedEmptyActiveStore(namespace: new)
        _ = try await persistence.activeLibrary().perform(.add(
            content: "New library", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
            attachmentURLs: [], requestID: UUID(), now: Date()
        ), sortedBy: .manual)

        fails.withLock { $0 = true }
        do {
            try await session.adoptActiveLibrary()
            XCTFail("The failed read must be reported")
        } catch SnipLibraryError.storeUnavailable {}
        XCTAssertEqual(session.model.snips, [])
        fails.withLock { $0 = false }
        await session.model.load()

        XCTAssertEqual(session.model.snips.map(\.content), ["New library"])
        let scope = await session.model.session.recoveryScope
        XCTAssertEqual(scope, SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: new))
    }

    func testAnAdditionalAccountTakesItsScopeFromTheReadThatReturnedItsSnips() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let accounts = LibraryAccounts(testRootURL: root)
        let sessions = IOSLibrarySessions(device: try deviceSession(), accounts: accounts)
        _ = try await addWork(to: accounts)
        let account = try XCTUnwrap(accounts.selected)
        let snip = Snip(content: "New library", origin: .quickEntry)
        let library = ModelTestLibrary(snips: [snip])
        let scope = SnipRecoveryScope("after-the-mode-change")
        XCTAssertNotEqual(account.recoveryScope, scope)

        await account.onReload?(UnreadSnipLibrary(library: library, recoveryScope: scope))

        let model = sessions.active.model
        XCTAssertEqual(model.snips, [snip])
        var shown = await model.session.recoveryScope
        XCTAssertEqual(shown, scope)

        // The mode changes again, but the library can't be read until later.
        let newest = Snip(content: "Newest library", origin: .quickEntry)
        let newestScope = SnipRecoveryScope("after-the-next-mode-change")
        let newestLibrary = ModelTestLibrary(snips: [newest])
        await newestLibrary.setUnreadable(true)
        await account.onReload?(UnreadSnipLibrary(library: newestLibrary, recoveryScope: newestScope))
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.snips, [snip])
        shown = await model.session.recoveryScope
        XCTAssertEqual(shown, scope)

        await newestLibrary.setUnreadable(false)
        await model.load()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.snips, [newest])
        shown = await model.session.recoveryScope
        XCTAssertEqual(shown, newestScope)
    }

    private func namespace() -> ICloudSyncNamespaceBinding {
        CloudCollectionDescriptor.fresh(ownerName: "owner")
            .namespace(cloudScope: "private", accountLineage: "account").binding
    }

    func testAdditionalShareAndRetryUseWebSyncWhileClipboardRetryUsesTheDevice() async {
        let library = ModelTestLibrary()
        let native = IOSCloudSyncSessionProbe(result: .noChange, activeLibrary: library)
        let device = IOSAppSession(
            library: library,
            syncedContentSettings: SyncedContentSettingsModel(mode: .iCloudSync),
            cloudSyncSession: native.makeSession()
        )
        let web = IOSCloudSyncHandlerProbe(states: [:])
        let work = IOSAppSession(
            library: ModelTestLibrary(),
            shareImportOperation: { ShareImportSummary(imported: 1, failed: 0) },
            librarySync: web,
            attachmentHandler: web,
            deviceSession: device
        )
        await work.foreground()
        await work.retrySyncWhenPossible()
        let webSchedules = await web.scheduleCount()
        let webSyncs = await web.syncCount()
        let nativeRetries = await native.retryCount()
        let nativeSchedules = await native.scheduleCount()
        XCTAssertEqual(webSchedules, 1)
        XCTAssertEqual(webSyncs, 1)
        XCTAssertEqual(nativeRetries, 0)
        XCTAssertEqual(nativeSchedules, 0)
        await work.device.retrySyncWhenPossible()
        let clipboardRetries = await native.retryCount()
        XCTAssertEqual(clipboardRetries, 1)
    }
}
#endif
