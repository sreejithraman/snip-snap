import XCTest
import AppKit
@testable import SnipSnapCloud
import SnipSnapCore
import Synchronization
@testable import SnipSnap
@testable import SnipSnapPersistence
import SnipSnapTestSupport

extension AppModelTests {
#if DEBUG
    @MainActor
    func testADamagedLibraryShowsAnErrorAndKeepsItsContentAndShareListsWithoutICloud() async throws {
        for accountID in [nil, UUID()] {
            let root = try storeURL().deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            let fixture = try await ManagedLibraryFixture(modeRootURL: root.appendingPathComponent("SyncMode"))
            let modelDefaults = defaults()
            let published = Mutex<[[SnipList]]>([])
            func launch() throws -> AppModel {
                let assembly = SnipLibraryAssembly(
                    library: try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("Local/snips.store")),
                    syncModeRootURL: fixture.modeRootURL
                )
                XCTAssertFalse(assembly.libraryUnavailable)
                return AppModel(
                    library: assembly.library, defaults: modelDefaults, additionalAccountID: accountID,
                    previewBackupImport: assembly.previewBackupImport,
                    publishShareDestinations: { lists in published.withLock { $0.append(lists) } }
                )
            }
            let damaged = SnipLibraryError.invalidStore.localizedDescription

            let open = try launch()
            await open.waitForInitialLoad()
            XCTAssertEqual(open.snips.map(\.content), [ManagedLibraryFixture.snip])
            let trip = try XCTUnwrap(open.lists.first { $0.name == ManagedLibraryFixture.list })
            open.selectList(trip)
            let publishedCount = published.withLock { $0.count }

            try fixture.damage()
            let rows = try StoreSQL.rows(on: fixture.storeURL)
            await open.reload()
            XCTAssertEqual(open.presentedError, damaged)
            XCTAssertEqual(open.snips.map(\.content), [ManagedLibraryFixture.snip])
            XCTAssertEqual(open.activeListID, trip.id)

            let relaunched = try launch()
            await relaunched.waitForInitialLoad()
            XCTAssertEqual(relaunched.presentedError, damaged)
            XCTAssertEqual(relaunched.snips, [])
            XCTAssertEqual(relaunched.activeListID, trip.id)
            let libraries = MacLibrarySelection(device: relaunched)
            do {
                _ = try await libraries.reconcileCLI { try await relaunched.reloadIfReadable() }
                XCTFail("The command line must not start on a library that can't be read")
            } catch let failure as DeviceLibraryReadFailure {
                XCTAssertEqual(failure.underlying as? SnipLibraryError, .invalidStore)
            }
            XCTAssertEqual(published.withLock { $0.count }, publishedCount)
            XCTAssertEqual(try StoreSQL.rows(on: fixture.storeURL), rows)

            try fixture.repair()
            _ = try await libraries.reconcileCLI { try await relaunched.reloadIfReadable() }
            XCTAssertNil(relaunched.presentedError)
            XCTAssertEqual(relaunched.snips.map(\.content), [ManagedLibraryFixture.snip])
            XCTAssertEqual(relaunched.activeListID, trip.id)
            XCTAssertEqual(published.withLock { $0.last?.map(\.id) }, relaunched.lists.map(\.id))
        }
    }

    @MainActor
    func testAFailedReadOnActivationIsShownOnceAndClearsWhenTheLibraryIsBack() async throws {
        let root = try storeURL().deletingLastPathComponent()
        let fixture = try await ManagedLibraryFixture(modeRootURL: root.appendingPathComponent("SyncMode"))
        let assembly = SnipLibraryAssembly(
            library: try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("Local/snips.store")),
            syncModeRootURL: fixture.modeRootURL
        )
        let probe = MacDiagnosticRecorderProbe()
        let model = AppModel(
            library: assembly.library, defaults: defaults(),
            previewBackupImport: assembly.previewBackupImport, diagnostics: probe.recorder
        )
        await model.waitForInitialLoad()
        let libraries = MacLibrarySelection(device: model)
        func activate() async {
            do {
                _ = try await libraries.reconcileCLI { try await model.reloadIfReadable() }
            } catch {
                libraries.presentReadinessFailure(error)
            }
        }

        try fixture.damage()
        await activate()
        await activate()
        XCTAssertEqual(model.presentedError, SnipLibraryError.invalidStore.localizedDescription)
        XCTAssertEqual(
            probe.events.filter { $0.visibility == .user }.map(\.operation), ["library.load"])

        try fixture.repair()
        await activate()
        XCTAssertNil(model.presentedError)
        XCTAssertEqual(model.snips.map(\.content), [ManagedLibraryFixture.snip])

        libraries.presentReadinessFailure(SnipLibraryError.storeUnavailable)
        await model.reload()
        XCTAssertEqual(model.presentedError, SnipLibraryError.storeUnavailable.localizedDescription)
        XCTAssertEqual(model.latestFailure?.operation, "cli.readiness")
    }

    @MainActor
    func testACommandLineErrorShowsInAnotherAccountWhileTheDeviceLibraryCannotBeRead() async throws {
        let root = try storeURL().deletingLastPathComponent()
        let fixture = try await ManagedLibraryFixture(modeRootURL: root.appendingPathComponent("SyncMode"))
        let assembly = SnipLibraryAssembly(
            library: try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("Local/snips.store")),
            syncModeRootURL: fixture.modeRootURL
        )
        let device = AppModel(library: assembly.library, defaults: defaults())
        await device.waitForInitialLoad()
        let libraries = MacLibrarySelection(device: device)
        let accounts = LibraryAccounts(testRootURL: root.appendingPathComponent("Accounts"))
        libraries.connect(accounts, canSwitch: { true }, scopeChanged: {})
        await accounts.add(name: "Work") { _ in throw CancellationError() }
        let work = libraries.model
        XCTAssertFalse(work === device)

        try fixture.damage()
        do {
            _ = try await libraries.reconcileCLI { try await device.reloadIfReadable() }
            XCTFail("The command line must not start while the device library can't be read")
        } catch {
            libraries.presentReadinessFailure(error)
        }
        XCTAssertTrue(device.showsLibraryFailure)
        XCTAssertNil(work.presentedError, "The device library shows its own error")

        libraries.presentReadinessFailure(CocoaError(.fileWriteOutOfSpace))
        XCTAssertEqual(work.latestFailure?.operation, "cli.readiness")
        XCTAssertNotNil(work.presentedError)
        XCTAssertTrue(device.showsLibraryFailure)

        try fixture.repair()
        _ = try await libraries.reconcileCLI { try await device.reloadIfReadable() }
        XCTAssertNil(device.presentedError)
        XCTAssertNotNil(work.presentedError)
    }

    @MainActor
    func testAnUnsavedRecoveryChoiceKeepsItsErrorWhenTheLibraryAlsoCannotBeRead() async {
        let current = Snip(content: "Current", origin: .quickEntry)
        let recovered = RecoveredSnip(
            id: UUID(), currentSnipID: current.id,
            recovered: Snip(content: "Recovered", origin: .quickEntry), conflictingFields: [.text]
        )
        let library = InMemorySnipLibrary(
            snips: [current], recovery: SnipRecoverySnapshot(pendingSnips: [recovered]))
        let model = AppModel(
            library: library, defaults: defaults(), recoveryScope: SnipRecoveryScope("cloud"))
        await model.waitForInitialLoad()
        await library.failNextRecoveryChoice()
        await library.failNextCheckedRead()

        let failed = await model.resolveRecovery(recovered.id, choice: .keepCurrent)
        XCTAssertFalse(failed)
        await model.reload()

        XCTAssertEqual(model.latestFailure?.operation, "recovery.resolve")
        XCTAssertNotNil(model.presentedError)
        XCTAssertEqual(model.pendingRecoveredSnips, [recovered])

        let retried = await model.resolveRecovery(recovered.id, choice: .keepCurrent)
        XCTAssertTrue(retried)
        XCTAssertNil(model.presentedError)
    }

    @MainActor
    func testSavingAnotherRecoveryChoiceKeepsTheUnsavedOnesError() async {
        let current = Snip(content: "Current", origin: .quickEntry)
        let recovered = ["First", "Second"].map {
            RecoveredSnip(
                id: UUID(), currentSnipID: current.id,
                recovered: Snip(content: $0, origin: .quickEntry), conflictingFields: [.text]
            )
        }
        let library = InMemorySnipLibrary(
            snips: [current], recovery: SnipRecoverySnapshot(pendingSnips: recovered))
        let model = AppModel(
            library: library, defaults: defaults(), recoveryScope: SnipRecoveryScope("cloud"))
        await model.waitForInitialLoad()
        await library.failNextRecoveryChoice()
        _ = await model.resolveRecovery(recovered[0].id, choice: .keepCurrent)

        let other = await model.resolveRecovery(recovered[1].id, choice: .keepCurrent)
        XCTAssertTrue(other)
        XCTAssertEqual(model.pendingRecoveredSnips, [recovered[0]])
        XCTAssertNotNil(model.presentedError)

        let retried = await model.resolveRecovery(recovered[0].id, choice: .keepCurrent)
        XCTAssertTrue(retried)
        XCTAssertNil(model.presentedError)
    }

    @MainActor
    func testAnUnsavedRecoveryChoiceDoesNotHideAnotherAccountsUnreadableLibrary() async throws {
        let current = Snip(content: "Current", origin: .quickEntry)
        let recovered = ["First", "Second"].map {
            RecoveredSnip(
                id: UUID(), currentSnipID: current.id,
                recovered: Snip(content: $0, origin: .quickEntry), conflictingFields: [.text]
            )
        }
        let library = InMemorySnipLibrary(
            snips: [current], recovery: SnipRecoverySnapshot(pendingSnips: recovered))
        let model = AppModel(
            library: library, defaults: defaults(), recoveryScope: SnipRecoveryScope("account-a"))
        await model.waitForInitialLoad()
        await library.failNextRecoveryChoice()
        _ = await model.resolveRecovery(recovered[0].id, choice: .keepCurrent)
        XCTAssertEqual(model.latestFailure?.operation, "recovery.resolve")

        await model.replaceLibrary(
            SwiftDataSnipLibrary.unavailable(storeURL: try storeURL()), recoveryScope: SnipRecoveryScope("account-b"))

        XCTAssertTrue(model.showsLibraryFailure)
    }

    @MainActor
    func testADeviceReadFailureBehindARecoveryErrorIsRecorded() async {
        let library = InMemorySnipLibrary(snips: [])
        let probe = MacDiagnosticRecorderProbe()
        let model = AppModel(library: library, defaults: defaults(), diagnostics: probe.recorder)
        await model.waitForInitialLoad()
        let libraries = MacLibrarySelection(device: model)
        model.presentError(SnipLibraryError.storeUnavailable, operation: "recovery.resolve")

        do {
            _ = try await libraries.reconcileCLI { throw SnipLibraryError.invalidStore }
            XCTFail("The command line must not start on a library that can't be read")
        } catch {
            libraries.presentReadinessFailure(error)
        }

        XCTAssertEqual(model.latestFailure?.operation, "recovery.resolve")
        XCTAssertEqual(
            probe.events.filter { $0.visibility == .background }.map(\.operation), ["cli.readiness"])
    }

    @MainActor
    func testTurningSyncOnLogsWhyTheDeviceLibraryCannotBeRead() async {
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        await model.waitForInitialLoad()
        let libraries = MacLibrarySelection(device: model)
        let probe = MacDiagnosticRecorderProbe()
        let settings = SyncedContentSettingsModel(
            mode: .localOnly, enableAction: { .enabled }, diagnostics: probe.recorder)
        settings.setEnableCompletionAction {
            _ = try await libraries.reconcileCLI { throw SnipLibraryError.invalidStore }
        }

        await settings.enableICloudSync()

        XCTAssertEqual(
            probe.events.filter { $0.operation == "sync.enable" }.map(\.errorCode),
            [diagnosticErrorCode(SnipLibraryError.invalidStore)])
    }

    @MainActor
    func testACommandLineErrorDoesNotReplaceARecoveryError() async {
        let probe = MacDiagnosticRecorderProbe()
        let model = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults(), diagnostics: probe.recorder)
        await model.waitForInitialLoad()
        let libraries = MacLibrarySelection(device: model)
        model.presentError(SnipLibraryError.storeUnavailable, operation: "recovery.resolve")

        libraries.presentReadinessFailure(CocoaError(.fileWriteOutOfSpace))

        XCTAssertEqual(model.latestFailure?.operation, "recovery.resolve")
        XCTAssertEqual(
            probe.events.filter { $0.visibility == .background }.map(\.operation), ["cli.readiness"])
    }

    @MainActor
    func testReplacingWithAnUnreadableLibraryHidesOnlyAnotherAccountsSnips() async throws {
        let snip = Snip(content: "Kept", origin: .quickEntry)
        let cases: [(accountID: UUID?, scope: String, keeps: Bool)] = [
            (nil, "account-a", true), (nil, "account-b", false), (UUID(), "account-b", true)
        ]
        for (accountID, scope, keeps) in cases {
            let published = Mutex(0)
            let model = AppModel(
                library: InMemorySnipLibrary(snips: [snip]), defaults: defaults(), additionalAccountID: accountID,
                recoveryScope: SnipRecoveryScope("account-a"),
                publishShareDestinations: { _ in published.withLock { $0 += 1 } }
            )
            await model.waitForInitialLoad()
            let before = published.withLock { $0 }

            await model.replaceLibrary(
                SwiftDataSnipLibrary.unavailable(storeURL: try storeURL()), recoveryScope: SnipRecoveryScope(scope))

            XCTAssertEqual(model.snips, keeps ? [snip] : [])
            XCTAssertEqual(model.presentedError, SnipLibraryError.storeUnavailable.localizedDescription)
            XCTAssertEqual(published.withLock { $0 }, before)
        }
    }

    @MainActor
    func testTheOldCopyIsNotOpenedWhenSyncModesLibraryCannot() async throws {
        let root = try storeURL().deletingLastPathComponent()
        let modeRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
        let oldURL = root.appendingPathComponent("Local/snips.store")
        let old = try SwiftDataSnipLibrary(storeURL: oldURL)
        _ = try await old.perform(.add(
            content: "Old copy", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
            attachmentURLs: [], requestID: UUID(), now: Date()
        ), sortedBy: .manual)
        func lifecycle(_ assembly: SnipLibraryAssembly) -> SnipSnapICloudSyncLifecycle {
            let server = FakeCloudServer()
            return SnipSnapICloudSyncLifecycle(
                rootURL: modeRoot, sourceLibrary: old, syncModeStore: assembly.syncModeStore,
                libraryUnavailable: assembly.libraryUnavailable,
                cloudScope: "private", accountLineage: "account", ownerName: "owner",
                controlTransport: FakeCloudControlTransport(server: server),
                makeRecordTransport: { FakeCloudRecordTransport(server: server, namespace: $0.namespace) },
                makeDescriptor: { CloudCollectionDescriptor.fresh(ownerName: "owner") }
            )
        }
        let fixture = try await ManagedLibraryFixture(modeRootURL: modeRoot, synced: true)
        try fixture.damage()
        try fixture.requireUpgrade()
        let rows = try [oldURL, fixture.storeURL].map { try StoreSQL.rows(on: $0) }

        let assembly = SnipLibraryAssembly(library: old, syncModeRootURL: modeRoot)
        XCTAssertTrue(assembly.libraryUnavailable)
        let failed = lifecycle(assembly)
        let model = AppModel(
            library: assembly.library, defaults: defaults(), initialError: "The library is unavailable.",
            recoveryScope: assembly.recoveryScope,
            previewBackupImport: assembly.previewBackupImport
        )
        await model.waitForInitialLoad()
        do {
            _ = try await MacLibrarySelection(device: model).reconcileCLI {
                try await model.replaceLibraryIfReadable(try await failed.unreadActiveLibrary())
            }
            XCTFail("The command line must not start on the old copy")
        } catch let failure as DeviceLibraryReadFailure {
            XCTAssertEqual(failure.underlying as? SnipLibraryError, .storeUnavailable)
        }
        do {
            _ = try await failed.activeLibrary()
            XCTFail("The old copy must not become the active library")
        } catch SnipLibraryError.storeUnavailable {}
        let added = await model.add(content: "New", origin: .quickEntry)
        XCTAssertFalse(added)
        XCTAssertEqual(model.snips, [])
        XCTAssertEqual(try [oldURL, fixture.storeURL].map { try StoreSQL.rows(on: $0) }, rows)

        // Before sync mode owns a library, the original one is still the only copy.
        try FileManager.default.removeItem(at: modeRoot)
        let local = lifecycle(SnipLibraryAssembly(library: InMemorySnipLibrary(snips: []), syncModeRootURL: modeRoot))
        let read = try await local.unreadActiveLibrary().read(.manual)
        XCTAssertEqual(read.snapshot.snips.map(\.content), ["Old copy"])
        let active = try await local.activeLibrary().library.checkedSnapshot(sortedBy: .manual)
        XCTAssertEqual(active.snips.map(\.content), ["Old copy"])
    }

    @MainActor
    func testActivationRecoversALibraryWhoseSetupFailedAndTheCommandLine() async throws {
        let root = try storeURL().deletingLastPathComponent()
        let modeRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
        let old = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("Local/snips.store"))
        let fixture = try await ManagedLibraryFixture(modeRootURL: modeRoot, synced: true)
        try await fixture.blockActivationSave()
        defer { try? fixture.allowActivationSave() }
        let assembly = SnipLibraryAssembly(library: old, syncModeRootURL: modeRoot)
        XCTAssertTrue(assembly.libraryUnavailable)
        let session = try XCTUnwrap(SnipSnapCloudAppAssembly.simulatedLocalOnlyServices(
            rootURL: modeRoot, sourceLibrary: old, syncModeStore: assembly.syncModeStore,
            libraryUnavailable: assembly.libraryUnavailable).syncSession)
        let model = AppModel(
            library: assembly.library, defaults: defaults(), initialError: "The library is unavailable.",
            recoveryScope: assembly.recoveryScope, previewBackupImport: assembly.previewBackupImport
        )
        await model.waitForInitialLoad()
        let libraries = MacLibrarySelection(device: model)
        func activate() async throws -> String {
            try await libraries.reconcileCLI {
                try await model.replaceLibraryIfReadable(try await session.unreadActiveLibrary())
            }
        }
        do {
            _ = try await activate()
            XCTFail("The command line must not start before the library opens")
        } catch let failure as DeviceLibraryReadFailure {
            XCTAssertEqual(failure.underlying as? SnipLibraryError, .storeUnavailable)
        }
        XCTAssertEqual(model.presentedError, "The library is unavailable.")

        try fixture.allowActivationSave()
        let token = try await activate()

        XCTAssertEqual(token, model.cliScopeToken)
        XCTAssertEqual(model.snips.map(\.content), [ManagedLibraryFixture.snip])
        XCTAssertNil(model.presentedError)
        let added = await model.add(content: "New", origin: .quickEntry)
        XCTAssertTrue(added)
    }

    @MainActor
    func testDownloadAppearsInTheAdditionalLibraryDuringItsSync() async throws {
        let accounts = LibraryAccounts(testRootURL: try storeURL().deletingLastPathComponent())
        let libraries = MacLibrarySelection(
            device: AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults()))
        libraries.connect(accounts, canSwitch: { true }, scopeChanged: {})
        await accounts.add(name: "Work") { _ in throw CancellationError() }
        let account = try XCTUnwrap(accounts.selected)
        let suite = LibraryAccount.defaultsSuite(account.id)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let work = libraries.model
        await work.waitForInitialLoad()
        _ = try await account.assembly.library.perform(.add(
            content: "Downloaded", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
            attachmentURLs: [], requestID: UUID(), now: Date()
        ), sortedBy: .manual)
        XCTAssertTrue(work.snips.isEmpty)

        await account.onDownload?()
        XCTAssertEqual(work.snips.map(\.content), ["Downloaded"])
    }

    /// Switching hides Retry Undo, even after its error was closed, so the delete can't keep waiting.
    @MainActor
    func testSwitchingAccountsAfterUndoFailsSyncsADeleteThatWaited() async throws {
        let library = HoldingLibrary(base: try JSONSnipLibrary(fileURL: storeURL()))
        let added = try await library.perform(.add(
            content: "Synced", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
            attachmentURLs: [], requestID: UUID(), now: Date()
        ), sortedBy: .manual)
        let snip = try XCTUnwrap(added.snapshot.snips.first)
        let (syncs, continuation) = AsyncStream.makeStream(of: Void.self)
        let device = AppModel(
            library: library, defaults: defaults(),
            librarySync: MacOptionalCloudSyncHandlerProbe(onSchedule: { continuation.yield() }))
        await device.waitForInitialLoad()
        let accounts = LibraryAccounts(testRootURL: try storeURL().deletingLastPathComponent())
        let libraries = MacLibrarySelection(device: device)
        libraries.connect(accounts, canSwitch: { true }, scopeChanged: {})
        _ = await device.deleteSavedSnips(ids: [snip.id])
        var synced = syncs.makeAsyncIterator()
        await synced.next()
        await library.failUndo()
        let undo = try XCTUnwrap(device.toast)
        device.closeSnackbar(undo)
        await device.performToastActionNow(undo)
        device.snackbarAndErrors.dismissPresentedFailure()
        XCTAssertNotNil(device.snackbarAndErrors.retryUndoFailure)
        let stillHeld = await library.held
        XCTAssertEqual(stillHeld, [undo.id])

        await accounts.add(name: "Work") { _ in throw CancellationError() }
        let account = try XCTUnwrap(accounts.selected)
        let suite = LibraryAccount.defaultsSuite(account.id)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        XCTAssertFalse(libraries.model === device)

        await synced.next()
        let remaining = await library.held
        XCTAssertEqual(remaining, [])
    }

    @MainActor
    func testAModeChangeWhileAnAdditionalAccountReloadsNeverPairsItsSnipsWithTheOldScope() async throws {
        let root = try storeURL().deletingLastPathComponent()
        let accounts = LibraryAccounts(testRootURL: root.appending(path: "Accounts"))
        let libraries = MacLibrarySelection(
            device: AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults()))
        libraries.connect(accounts, canSwitch: { true }, scopeChanged: {})
        await accounts.add(name: "Work") { _ in throw CancellationError() }
        let account = try XCTUnwrap(accounts.selected)
        let suite = LibraryAccount.defaultsSuite(account.id)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let work = libraries.model
        await work.waitForInitialLoad()
        let persistence = try SwiftDataSyncModePersistence(rootURL: root.appending(path: "SyncMode"))
        let library = try await persistence.activeLibrary()
        func replaceStore(content: String) async throws -> SnipRecoveryScope? {
            let namespace = CloudCollectionDescriptor.fresh(ownerName: "owner")
                .namespace(cloudScope: "private", accountLineage: "account").binding
            try await persistence.seedEmptyActiveStore(namespace: namespace)
            _ = try await persistence.activeLibrary().perform(.add(
                content: content, origin: .quickEntry, source: nil, listID: SnipList.inboxID,
                attachmentURLs: [], requestID: UUID(), now: Date()
            ), sortedBy: .manual)
            return SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: namespace)
        }

        let scope = try await replaceStore(content: "New library")
        await account.onReload?(SnipSnapCloudActiveLibrary(library: library, recoveryScope: nil))
        XCTAssertEqual(work.snips.map(\.content), ["New library"])
        XCTAssertNotNil(scope)
        XCTAssertEqual(work.recoveryScope, scope)

        let nextScope = try await replaceStore(content: "Next library")
        await work.reload()
        XCTAssertEqual(work.snips.map(\.content), ["Next library"])
        let read = await work.session.recoveryScope
        XCTAssertEqual(read, nextScope)
    }

    @MainActor
    func testPanelSyncUsesDeviceSettingsAndHandlerOnClipboardEvenInAnotherLibrary() async throws {
        let accounts = LibraryAccounts(testRootURL: try storeURL().deletingLastPathComponent())
        let device = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults())
        let deviceSettings = SyncedContentSettingsModel(mode: .iCloudSync)
        let libraries = MacLibrarySelection(device: device)
        libraries.connect(accounts, canSwitch: { true }, scopeChanged: {})
        await accounts.add(name: "Work") { _ in throw CancellationError() }
        let selected = try XCTUnwrap(accounts.selected)
        let work = libraries.model
        XCTAssertFalse(work === device)
        let list = libraries.panelSyncTarget(for: work, selected: selected, deviceSettings: deviceSettings)
        XCTAssertTrue(list.model === work)
        XCTAssertTrue(list.settings === selected.settings)
        XCTAssertFalse(selected.settings.canSyncNow)
        work.showClipboard()
        let clipboard = libraries.panelSyncTarget(for: work, selected: selected, deviceSettings: deviceSettings)
        XCTAssertTrue(clipboard.model === device)
        XCTAssertTrue(clipboard.settings === deviceSettings)
        XCTAssertTrue(deviceSettings.canSyncNow)
    }

    @MainActor
    func testAccountSwitchPreservesEachLibraryAndBlocksLossOfAnEditOrDraftAttachment() async throws {
        let accounts = LibraryAccounts(testRootURL: try storeURL().deletingLastPathComponent())
        let original = Snip(content: "Device only", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [original], suspendsFirstCommand: true)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let device = AppModel(
            library: library, defaults: defaults(),
            clipboardHistory: ClipboardHistory(pasteboard: pasteboard, defaults: defaults(), storeURL: try storeURL())
        )
        let libraries = MacLibrarySelection(device: device)
        libraries.connect(accounts, canSwitch: { true }, scopeChanged: {})
        let initialToken = try await libraries.reconcileCLI { await device.reload() }
        XCTAssertEqual(initialToken, device.cliScopeToken)
        device.saveComposerText("Device draft", for: SnipList.inboxID)
        device.query = "Device"
        device.selection = [original.id]
        device.showSnackbar(.deleted(count: 1, id: UUID()))
        await accounts.add(name: "Work") { _ in throw CancellationError() }
        let id = try XCTUnwrap(accounts.selectedID)
        defer { UserDefaults.standard.removePersistentDomain(forName: LibraryAccount.defaultsSuite(id)) }
        let work = libraries.model
        let selectedToken = try await libraries.reconcileCLI {
            XCTFail("Selecting an account should preserve the device session.")
        }
        XCTAssertEqual(selectedToken, work.cliScopeToken)
        XCTAssertNotEqual(selectedToken, initialToken)
        XCTAssertFalse(work === device)
        XCTAssertTrue(work.clipboardHistory === device.clipboardHistory)
        XCTAssertTrue(work.snips.isEmpty)
        XCTAssertTrue(work.query.isEmpty)
        XCTAssertTrue(work.composerDraft(for: SnipList.inboxID).text.isEmpty)
        work.saveComposerText("Work draft", for: SnipList.inboxID)
        let attachment = try storeURL()
        try Data("Work attachment".utf8).write(to: attachment)
        work.addDraftAttachments([attachment], to: SnipList.inboxID)
        let created = await work.createList(name: "Research", systemImage: "folder")
        XCTAssertTrue(created)
        work.showClipboard()
        work.clipboardFilter = "Work only"
        work.query = "Work"
        work.setAppearance(.dark)
        accounts.select(nil)
        XCTAssertTrue(libraries.model === device)
        XCTAssertEqual(device.appearance, .dark)
        XCTAssertEqual(device.activeListID, SnipList.inboxID)
        XCTAssertEqual(device.composerDraft(for: SnipList.inboxID).text, "Device draft")
        XCTAssertFalse(device.isSearchExpanded)
        XCTAssertTrue(device.selection.isEmpty)
        XCTAssertNil(device.toast)
        XCTAssertFalse(accounts.canSignOut(id))
        let save = Task { await device.add(content: "Pending save", origin: .quickEntry) }
        await library.waitUntilFirstCommandStarts()
        accounts.select(id)
        XCTAssertTrue(libraries.model === device)
        await library.resumeFirstCommand()
        let saved = await save.value
        XCTAssertTrue(saved)
        XCTAssertTrue(work.snips.isEmpty)
        let editing = await device.beginEditing(original.id)
        XCTAssertTrue(editing)
        accounts.select(id)
        XCTAssertTrue(libraries.model === device)
        XCTAssertEqual(device.editingID, original.id)
        device.cancelEditing()
        accounts.select(id)
        XCTAssertTrue(libraries.model === work)
        XCTAssertEqual(work.activeList.name, "Research")
        XCTAssertFalse(work.isSearchExpanded)
        XCTAssertTrue(work.clipboardFilter.isEmpty)
        XCTAssertEqual(work.composerDraft(for: SnipList.inboxID).text, "Work draft")
        XCTAssertEqual(work.composerDraft(for: SnipList.inboxID).attachments, [attachment])
        work.clearDraft(for: SnipList.inboxID)
        XCTAssertTrue(accounts.canSignOut(id))
        await accounts.signOut(id)
        XCTAssertTrue(libraries.model === device)
    }

    @MainActor
    func testOpeningThePanelReadsTheSyncedLibraryOnceAndShowsAnotherWritersSnip() async throws {
        let (model, lifecycle, _, store) = try await syncedModel()
        await model.waitForInitialLoad()
        let outside = try SwiftDataSnipLibrary(storeURL: store)
        _ = try await outside.perform(.add(
            content: "From sync", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
            attachmentURLs: [], requestID: UUID(), now: Date()
        ), sortedBy: .manual)

        let reads = try await fullLibraryReads {
            try await model.replaceLibraryIfReadable(try await lifecycle.unreadActiveLibrary())
        }

        XCTAssertEqual(reads, 1)
        XCTAssertEqual(model.snips.map(\.content), ["From sync"])
        XCTAssertNotNil(model.recoveryScope)
        let reloading = try await fullLibraryReads { await model.reload() }
        XCTAssertEqual(reloading, 1)
    }

    @MainActor
    func testCommandLineAddReadsTheSyncedLibraryOnce() async throws {
        let (model, _, _, _) = try await syncedModel()
        await model.waitForInitialLoad()
        for list in [nil, "Inbox"] {
            let reads = try await fullLibraryReads {
                let receipt = try await model.handleCLIRequest(SnipCLIRequest(
                    action: .add(content: "Added", list: list, agentContext: nil)
                ))
                XCTAssertEqual(receipt.snips.map(\.content), ["Added"])
            }
            XCTAssertEqual(reads, 1)
        }
        do {
            _ = try await model.handleCLIRequest(SnipCLIRequest(
                action: .add(content: "Nowhere", list: "Missing", agentContext: nil)
            ))
            XCTFail("An unknown list must be refused")
        } catch SnipLibraryError.invalidList {}
        XCTAssertEqual(model.snips.map(\.content), ["Added", "Added"])
    }

    @MainActor
    func testChangesFromSyncAndTheCommandLineWhileThePanelOpensAreShown() async throws {
        let (model, lifecycle, _, store) = try await syncedModel()
        await model.waitForInitialLoad()
        let outside = try SwiftDataSnipLibrary(storeURL: store)
        let changes = Mutex<Task<Void, any Error>?>(nil)

        try await duringTheFirstRead({
            changes.withLock {
                $0 = Task.detached {
                    _ = try await outside.perform(.add(
                        content: "From sync", origin: .quickEntry, source: nil, listID: SnipList.inboxID,
                        attachmentURLs: [], requestID: UUID(), now: Date()
                    ), sortedBy: .manual)
                    // Sync reports a change the way the app handles it.
                    await model.reload()
                    _ = try await model.handleCLIRequest(SnipCLIRequest(
                        action: .add(content: "From the command line", list: nil, agentContext: nil)
                    ))
                }
            }
        }) {
            try await model.replaceLibraryIfReadable(try await lifecycle.unreadActiveLibrary())
        }
        let task = try XCTUnwrap(changes.withLock { $0 })
        try await task.value

        XCTAssertEqual(Set(model.snips.map(\.content)), ["From sync", "From the command line"])
    }

    @MainActor
    func testAnAccountSwitchWhileThePanelOpensNeverShowsTheOldLibrary() async throws {
        let (model, lifecycle, persistence, _) = try await syncedModel()
        await model.waitForInitialLoad()
        let added = await model.add(content: "First account", origin: .quickEntry)
        XCTAssertTrue(added)
        let created = await model.createList(name: "First account's list", systemImage: "folder")
        XCTAssertTrue(created)
        let list = try XCTUnwrap(model.lists.first { $0.name == "First account's list" })
        model.saveComposerText("Unsent", for: list.id)
        let firstScope = model.composerDrafts.scope
        let next = CloudCollectionDescriptor.fresh(ownerName: "next")
            .namespace(cloudScope: "private", accountLineage: "next").binding

        try await duringTheFirstRead({
            let switched = DispatchSemaphore(value: 0)
            Task.detached {
                try? await persistence.seedEmptyActiveStore(namespace: next)
                switched.signal()
            }
            XCTAssertEqual(switched.wait(timeout: .now() + 60), .success)
        }) {
            try await model.replaceLibraryIfReadable(try await lifecycle.unreadActiveLibrary())
        }

        let current = try await persistence.snapshot().activeStore.namespace
        XCTAssertEqual(current, next)
        XCTAssertEqual(model.snips, [])
        let nextScope = try XCTUnwrap(SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: next))
        XCTAssertEqual(model.recoveryScope, nextScope)
        XCTAssertEqual(model.cliScopeToken, AppModel.cliScopeToken(for: nextScope))
        XCTAssertEqual(model.composerDrafts.scope, AppModel.draftScope(for: nextScope))
        XCTAssertEqual(model.composerDraft(for: SnipList.inboxID).text, "")

        // The first account's draft stays with its own list.
        model.composerDrafts.switchScope(to: firstScope)
        XCTAssertEqual(model.composerDrafts.draft(for: list.id).text, "Unsent")
        XCTAssertEqual(model.composerDrafts.draft(for: SnipList.inboxID).text, "")
    }

    @MainActor
    func testOpeningThePanelKeepsTheCurrentLibraryWhenTheReplacementCannotBeRead() async throws {
        let snip = Snip(content: "Still here", origin: .quickEntry)
        let model = AppModel(library: InMemorySnipLibrary(snips: [snip]), defaults: defaults())
        await model.waitForInitialLoad()
        model.selection = [snip.id]
        let revision = model.libraryRevision
        let unreadable = InMemorySnipLibrary(snips: [])
        await unreadable.failNextCheckedRead()

        do {
            try await model.replaceLibraryIfReadable(
                UnreadSnipLibrary(library: unreadable, recoveryScope: nil)
            )
            XCTFail("A library that can't be read must not replace the current one")
        } catch SnipLibraryError.storeUnavailable {}

        XCTAssertEqual(model.snips, [snip])
        XCTAssertEqual(model.selection, [snip.id])
        XCTAssertEqual(model.libraryRevision, revision)
        await model.reload()
        XCTAssertEqual(model.snips, [snip])
    }

    @MainActor
    private func syncedModel() async throws -> (
        AppModel, SnipSnapICloudSyncLifecycle, SwiftDataSyncModePersistence, store: URL
    ) {
        let root = try storeURL().deletingLastPathComponent()
        let modeRoot = root.appendingPathComponent("SyncMode", isDirectory: true)
        let descriptor = CloudCollectionDescriptor.fresh(ownerName: "owner")
        let seeded = try SwiftDataSyncModePersistence(rootURL: modeRoot)
        try await seeded.seedEmptyActiveStore(
            namespace: descriptor.namespace(cloudScope: "private", accountLineage: "account").binding
        )
        let source = try SwiftDataSnipLibrary(storeURL: root.appendingPathComponent("Local/snips.store"))
        let assembly = SnipLibraryAssembly(library: source, syncModeRootURL: modeRoot)
        let persistence = try XCTUnwrap(assembly.syncModeStore).persistence
        let store = try await persistence.storeFileURL(persistence.snapshot().activeStore)
        let server = FakeCloudServer()
        let lifecycle = SnipSnapICloudSyncLifecycle(
            rootURL: modeRoot, sourceLibrary: source, syncModeStore: assembly.syncModeStore,
            cloudScope: "private", accountLineage: "account", ownerName: "owner",
            controlTransport: FakeCloudControlTransport(server: server),
            makeRecordTransport: { FakeCloudRecordTransport(server: server, namespace: $0.namespace) },
            makeDescriptor: { descriptor }
        )
        let model = AppModel(
            library: assembly.library, defaults: defaults(), recoveryScope: assembly.recoveryScope,
            previewBackupImport: assembly.previewBackupImport
        )
        return (model, lifecycle, persistence, store)
    }

    /// Runs `interruption` once, while the library is being read and its store is locked.
    @MainActor
    private func duringTheFirstRead(
        _ interruption: @escaping @Sendable () -> Void, _ operation: () async throws -> Void
    ) async throws {
        let isFirst = Mutex(true)
        try await SnipStoreUse.$observer.withValue({ use in
            guard use == .fullRead, isFirst.withLock({ first in
                defer { first = false }
                return first
            }) else { return }
            interruption()
        }) { try await operation() }
        let neverRead = isFirst.withLock { $0 }
        XCTAssertFalse(neverRead)
    }

    @MainActor
    private func fullLibraryReads(_ operation: () async throws -> Void) async throws -> Int {
        let count = Mutex(0)
        try await SnipStoreUse.$observer.withValue({ use in
            if use == .fullRead { count.withLock { $0 += 1 } }
        }) { try await operation() }
        return count.withLock { $0 }
    }
#endif

    @MainActor
    func testCLIRejectsCrossAccountRequestsEvenBeforeICloudActivation() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let history = ClipboardHistory(pasteboard: pasteboard, defaults: defaults(), storeURL: try storeURL())
        let device = AppModel(library: InMemorySnipLibrary(snips: []), defaults: defaults(), clipboardHistory: history)
        let first = AppModel(
            library: InMemorySnipLibrary(snips: []), defaults: defaults(),
            clipboardHistory: history, additionalAccountID: UUID()
        )
        let second = AppModel(
            library: InMemorySnipLibrary(snips: []), defaults: defaults(),
            clipboardHistory: history, additionalAccountID: UUID()
        )
        XCTAssertEqual(device.cliScopeToken, SnipCLIScopeToken.token(for: "local"))
        let add = SnipCLIRequest(
            action: .add(content: "Only in first", list: nil, agentContext: nil),
            scopeToken: first.cliScopeToken
        )
        for other in [device, second] {
            do {
                _ = try await other.handleCLIRequest(add)
                XCTFail("A queued request must not write to the newly selected account")
            } catch SnipCLIRequestError.scopeChanged {}
            XCTAssertTrue(other.snips.isEmpty)
        }
        _ = try await first.handleCLIRequest(add)
        XCTAssertEqual(first.snips.map(\.content), ["Only in first"])

        first.saveComposerText("Still drafting", for: SnipList.inboxID)
        await first.replaceLibrary(
            InMemorySnipLibrary(snips: first.snips), recoveryScope: SnipRecoveryScope("enabled")
        )
        XCTAssertNotEqual(first.cliScopeToken, add.scopeToken)
        XCTAssertEqual(first.composerDraft(for: SnipList.inboxID).text, "Still drafting")
    }

    @MainActor
    func testCopyFromAdditionalAccountSkipsDeviceHistoryButKeepsWatchingOtherCopies() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let history = ClipboardHistory(
            pasteboard: pasteboard, defaults: defaults(), storeURL: try storeURL(),
            generalPasteboardName: pasteboard.name
        )
        let model = AppModel(
            library: InMemorySnipLibrary(snips: []), defaults: defaults(),
            clipboardHistory: history, additionalAccountID: UUID()
        )
        let snip = Snip(content: "Private library", origin: .quickEntry)
        let copied = await model.placeOnClipboardNow(.snips([snip]), to: pasteboard)
        XCTAssertTrue(copied)
        XCTAssertEqual(pasteboard.string(forType: .string), "Private library")
        XCTAssertTrue(history.entries.isEmpty)
        history.poll()
        await history.waitForPendingCapture()
        XCTAssertTrue(history.entries.isEmpty)

        pasteboard.clearContents()
        pasteboard.setString("External copy", forType: .string)
        history.poll()
        await history.waitForPendingCapture()
        XCTAssertEqual(history.entries.map(\.plainText), ["External copy"])

        history.setSkipsNextCopy(true)
        let copiedAgain = await model.placeOnClipboardNow(.snips([snip]), to: pasteboard)
        XCTAssertTrue(copiedAgain)
        history.setExcludedApplication("test.private", name: "Private")
        XCTAssertTrue(history.skipsNextCopy)
        pasteboard.clearContents()
        pasteboard.setString("Skipped external copy", forType: .string)
        history.poll()
        await history.waitForPendingCapture()
        XCTAssertFalse(history.skipsNextCopy)
        XCTAssertEqual(history.entries.map(\.plainText), ["External copy"])
        await history.flushPersistence()
    }

    @MainActor
    func testCLIAddUsesLiveLibraryAndRecordsAgentContext() async throws {
        let library = try JSONSnipLibrary(fileURL: storeURL())
        let model = AppModel(library: library, defaults: defaults())
        let request = SnipCLIRequest(
            action: .add(
                content: "Future improvement", list: nil,
                agentContext: SnipAgentContext(sessionTitle: "Current work")
            ),
            scopeToken: model.cliScopeToken
        )

        let receipt = try await model.handleCLIRequest(request)
        let saved = try await library.checkedSnapshot(sortedBy: .chronological)

        XCTAssertEqual(receipt.status, .success)
        XCTAssertEqual(receipt.resultSnipID, saved.snips.first?.id)
        XCTAssertEqual(saved.snips.first?.content, "Future improvement")
        XCTAssertEqual(saved.snips.first?.origin, .agent)
        XCTAssertEqual(saved.snips.first?.agentContextLabel, "Current work")
    }

    @MainActor
    func testCLIAddRejectsMissingNamedListWithoutSaving() async throws {
        let library = try JSONSnipLibrary(fileURL: storeURL())
        let model = AppModel(library: library, defaults: defaults())
        let request = SnipCLIRequest(
            action: .add(content: "Future improvement", list: "Missing", agentContext: nil),
            scopeToken: model.cliScopeToken
        )

        do {
            _ = try await model.handleCLIRequest(request)
            XCTFail("A missing named destination must not silently become Inbox.")
        } catch SnipLibraryError.invalidList {}

        let saved = try await library.checkedSnapshot(sortedBy: .chronological)
        XCTAssertTrue(saved.snips.isEmpty)
    }

    @MainActor
    func testAppModelAcceptsAnInMemoryLibraryWithoutProductionStorage() async {
        let saved = Snip(content: "Already here", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [saved])
        let model = AppModel(library: library, defaults: defaults())
        let didFinishStartupLoad = await waitUntil {
            model.snips.map(\.id) == [saved.id]
        }

        XCTAssertTrue(didFinishStartupLoad)
        XCTAssertEqual(model.snips.map(\.id), [saved.id])
        let snapshotCallsBeforeAdd = await library.snapshotCallCount
        let didAdd = await model.add(content: "New", origin: .quickEntry)
        let addedContents = await library.addedContents
        let snapshotCallsAfterAdd = await library.snapshotCallCount
        XCTAssertTrue(didAdd)
        XCTAssertEqual(addedContents, ["New"])
        XCTAssertEqual(snapshotCallsAfterAdd, snapshotCallsBeforeAdd)
        XCTAssertEqual(Set(model.snips.map(\.content)), ["Already here", "New"])
    }

    @MainActor
    func testReplacingLibraryClearsVisibleOldContentAndLoadsRecoveryScope() async {
        let old = Snip(content: "Old collection", origin: .quickEntry)
        let recoveredValue = Snip(content: "Recovered copy", origin: .quickEntry)
        let recovered = RecoveredSnip(
            id: recoveredValue.id,
            currentSnipID: recoveredValue.id,
            recovered: recoveredValue,
            conflictingFields: [],
            state: .promoted
        )
        let oldLibrary = InMemorySnipLibrary(snips: [old])
        let freshLibrary = InMemorySnipLibrary(
            snips: [],
            recovery: SnipRecoverySnapshot(promotedSnips: [recovered])
        )
        let model = AppModel(library: oldLibrary, defaults: defaults())
        let loadedOldLibrary = await waitUntil { model.snips.map(\.id) == [old.id] }
        XCTAssertTrue(loadedOldLibrary)
        model.selection = [old.id]

        await model.replaceLibrary(
            freshLibrary,
            recoveryScope: SnipRecoveryScope("fresh-scope")
        )

        XCTAssertTrue(model.snips.isEmpty)
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertEqual(model.recoverySnapshot.promotedSnips, [recovered])
    }

    @MainActor
    func testRefreshingTheSameCloudScopeKeepsTheInlineEditorMounted() async throws {
        let snip = Snip(content: "Saved text", origin: .quickEntry)
        let scope = SnipRecoveryScope("account-a-generation-a")
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]), defaults: defaults(),
            recoveryScope: scope
        )
        await model.waitForInitialLoad()
        let beganEditing = await model.beginEditing(snip.id)
        XCTAssertTrue(beganEditing)
        let sessionID = try XCTUnwrap(model.inlineEditSessionID)
        let refreshedLibrary = InMemorySnipLibrary(snips: [snip])

        await model.replaceLibrary(refreshedLibrary, recoveryScope: scope)

        XCTAssertEqual(model.editingID, snip.id)
        XCTAssertEqual(
            model.inlineEditSessionID, sessionID,
            "Remounting the editor discards its unsaved text and attachments."
        )
        let saved = await model.update(id: snip.id, content: "Unsaved text kept by the editor")
        XCTAssertTrue(saved)
        let refreshed = await refreshedLibrary.snapshot(sortedBy: .chronological)
        XCTAssertEqual(refreshed.snips.first?.content, "Unsaved text kept by the editor")
    }

    @MainActor
    func testReplacingCloudScopeClosesTheEditorEvenWhenTheSnipIDMatches() async {
        let snip = Snip(content: "Account A", origin: .quickEntry)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]), defaults: defaults(),
            recoveryScope: SnipRecoveryScope("account-a-generation-a")
        )
        await model.waitForInitialLoad()
        let replacementScopes: [SnipRecoveryScope?] = [
            SnipRecoveryScope("account-a-generation-b"),
            SnipRecoveryScope("account-b-generation-a"),
            nil
        ]
        for scope in replacementScopes {
            let beganEditing = await model.beginEditing(snip.id)
            XCTAssertTrue(beganEditing)

            await model.replaceLibrary(InMemorySnipLibrary(snips: [snip]), recoveryScope: scope)

            XCTAssertNil(model.editingID)
        }
    }

    @MainActor
    func testRefreshingCloudScopeClosesAnEditorWhoseSnipWasDeleted() async {
        let snip = Snip(content: "Deleted remotely", origin: .quickEntry)
        let scope = SnipRecoveryScope("account-a-generation-a")
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip]), defaults: defaults(),
            recoveryScope: scope
        )
        await model.waitForInitialLoad()
        let beganEditing = await model.beginEditing(snip.id)
        XCTAssertTrue(beganEditing)

        await model.replaceLibrary(InMemorySnipLibrary(snips: []), recoveryScope: scope)

        XCTAssertNil(model.editingID)
        XCTAssertTrue(model.snips.isEmpty)
    }

    @MainActor
    func testSyncedDeletionOfTheEditedSnipClosesTheEditor() async {
        let snip = Snip(content: "Deleted on another device", origin: .quickEntry)
        let library = InMemorySnipLibrary(snips: [snip])
        let model = AppModel(library: library, defaults: defaults())
        await model.waitForInitialLoad()
        let beganEditing = await model.beginEditing(snip.id)
        XCTAssertTrue(beganEditing)

        await library.deleteRemotely(snip.id)
        await model.reload()

        XCTAssertNil(model.editingID)
        XCTAssertTrue(model.snips.isEmpty)
        model.enterSearch()
        XCTAssertTrue(model.isSearchExpanded)
    }

    @MainActor
    func testOnlyACancelledReloadHidesItsFailure() async {
        let library = InMemorySnipLibrary(snips: [])
        let model = AppModel(library: library, defaults: defaults())
        await model.waitForInitialLoad()

        await library.failNextCheckedRead(with: CancellationError())
        let cancelled = Task { await model.reload() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertNil(model.presentedError)

        await library.failNextCheckedRead(with: CancellationError())
        await model.reload()
        XCTAssertEqual(model.presentedError, SnipLibraryError.invalidStore.localizedDescription)
        await model.reload()
        XCTAssertNil(model.presentedError)
    }

    @MainActor
    func testASavedRecoveryChoiceSucceedsWhenTheLibraryCannotBeReadAgain() async {
        let current = Snip(content: "Current", origin: .quickEntry)
        let recovered = RecoveredSnip(
            id: UUID(), currentSnipID: current.id,
            recovered: Snip(content: "Recovered", origin: .quickEntry), conflictingFields: [.text]
        )
        let library = InMemorySnipLibrary(
            snips: [current], recovery: SnipRecoverySnapshot(pendingSnips: [recovered]))
        let syncRequested = expectation(description: "The saved choice requests one sync")
        let model = AppModel(
            library: library, defaults: defaults(), recoveryScope: SnipRecoveryScope("cloud"),
            librarySync: MacOptionalCloudSyncHandlerProbe(onSchedule: { syncRequested.fulfill() })
        )
        await model.waitForInitialLoad()
        await library.failNextCheckedRead()

        let resolved = await model.resolveRecovery(recovered.id, choice: .keepCurrent)

        XCTAssertTrue(resolved)
        XCTAssertNil(model.presentedError)
        XCTAssertEqual(model.snips, [current])
        XCTAssertEqual(model.needsAttentionCount, 0)
        let choices = await library.recordedRecoveryChoices()
        XCTAssertEqual(choices, [.keepCurrent])
        await fulfillment(of: [syncRequested], timeout: 5)
    }

    @MainActor
    func testReviewShowsTheVersionThatWaitsForItsList() async throws {
        let current = Snip(content: "Typed here", origin: .quickEntry)
        var waiting = current
        waiting.content = "Typed on another device"
        let recovered = RecoveredSnip(
            id: UUID(), currentSnipID: current.id,
            recovered: Snip(content: "Typed here", origin: .quickEntry),
            conflictingFields: [.text]
        )
        let model = AppModel(
            library: InMemorySnipLibrary(
                snips: [current],
                recovery: SnipRecoverySnapshot(pendingSnips: [recovered], waitingSnips: [waiting])),
            defaults: defaults(),
            recoveryScope: SnipRecoveryScope("waiting-review")
        )
        await model.reload()
        XCTAssertEqual(model.currentSnip(for: recovered)?.content, "Typed on another device")
        XCTAssertEqual(model.snips.map(\.content), ["Typed here"])
    }

    @MainActor
    func testAChoiceIsRefusedWhenTheCurrentVersionChangedSinceItWasShown() async throws {
        let current = Snip(content: "Shown", origin: .quickEntry)
        let recovered = RecoveredSnip(
            id: UUID(), currentSnipID: current.id,
            recovered: Snip(content: "Typed here", origin: .quickEntry),
            conflictingFields: [.text]
        )
        let library = InMemorySnipLibrary(
            snips: [current], recovery: SnipRecoverySnapshot(pendingSnips: [recovered]))
        let model = AppModel(
            library: library, defaults: defaults(),
            recoveryScope: SnipRecoveryScope("changed-review")
        )
        await model.reload()
        await library.replaceText("Arrived since", for: current.id)

        let refused = await model.resolveRecovery(recovered.id, choice: .useRecovered)
        XCTAssertFalse(refused)
        XCTAssertEqual(model.currentSnip(for: recovered)?.content, "Arrived since")
        XCTAssertEqual(model.pendingRecoveredSnips, [recovered])

        let shown = model.recoveryExpectation(for: recovered.id)
        await library.replaceText("Loaded after the tap", for: current.id)
        await model.reload()
        let late = await model.resolveRecovery(recovered.id, choice: .useRecovered, shown: shown)
        XCTAssertFalse(late)

        let resolved = await model.resolveRecovery(recovered.id, choice: .useRecovered)
        XCTAssertTrue(resolved)
    }

    @MainActor
    func testRecoveryReviewLoadsScopedAttentionRefreshesAndResolves() async throws {
        let namespace = ICloudSyncNamespaceBinding(
            scope: "private",
            accountLineage: "account-a",
            generation: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
            zones: [ICloudSyncZoneBinding(name: "SnipSnap", ownerName: "owner-a")]
        )
        let current = Snip(content: "Current", origin: .quickEntry)
        let recoveredValue = Snip(id: UUID(), content: "Recovered", origin: .quickEntry)
        let recovered = RecoveredSnip(
            id: recoveredValue.id,
            currentSnipID: current.id,
            recovered: recoveredValue,
            conflictingFields: [.text]
        )
        let library = InMemorySnipLibrary(
            snips: [current],
            recovery: SnipRecoverySnapshot(pendingSnips: [recovered])
        )
        let recoveryScope = SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: namespace)
        XCTAssertNotNil(recoveryScope)
        let model = AppModel(
            library: library,
            defaults: defaults(),
            recoveryScope: recoveryScope
        )

        await model.reload()
        XCTAssertEqual(model.needsAttentionCount, 1)
        XCTAssertEqual(model.pendingRecoveredSnips, [recovered])
        await library.replaceText("Changed while open", for: current.id)
        await model.reload()
        XCTAssertEqual(model.currentSnip(for: recovered)?.content, "Changed while open")

        let opened = await model.beginEditing(current.id)
        XCTAssertTrue(opened)
        let blocked = await model.resolveRecovery(recovered.id, choice: .useRecovered)
        XCTAssertFalse(blocked)
        let choicesBeforeEditingEnds = await library.recordedRecoveryChoices()
        XCTAssertTrue(choicesBeforeEditingEnds.isEmpty)
        XCTAssertEqual(model.editingID, current.id)
        model.cancelEditing()

        let resolved = await model.resolveRecovery(recovered.id, choice: .keepCurrent)
        XCTAssertTrue(resolved)
        let choices = await library.recordedRecoveryChoices()
        XCTAssertEqual(choices, [.keepCurrent])
        XCTAssertEqual(model.needsAttentionCount, 0)
    }
}
