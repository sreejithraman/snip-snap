import Foundation
import SnipSnapCloud
import SnipSnapCore
import SnipSnapPersistence

protocol IOSCloudSyncSessionHandling: Sendable {
    func synchronize() async throws -> SnipSnapCloudSyncResult
    func retrySynchronization() async throws -> SnipSnapCloudSyncResult
    func scheduleAutomaticSync() async
    func requestRemoteChanges() async
    func iosActiveLibrary() async throws -> (library: any SnipLibrary, recoveryScope: SnipRecoveryScope?)
    var automaticSyncResults: AsyncStream<SnipSnapCloudSyncResult> { get }
}

extension IOSCloudSyncSessionHandling {
    func retrySynchronization() async throws -> SnipSnapCloudSyncResult {
        try await synchronize()
    }

    func scheduleAutomaticSync() async {}

    func requestRemoteChanges() async {}

    var automaticSyncResults: AsyncStream<SnipSnapCloudSyncResult> {
        AsyncStream { $0.finish() }
    }
}

extension SnipSnapCloudSyncSession: IOSCloudSyncSessionHandling {
    func iosActiveLibrary() async throws
        -> (library: any SnipLibrary, recoveryScope: SnipRecoveryScope?)
    {
        let active = try await activeLibrary()
        return (active.library, active.recoveryScope)
    }
}

struct IOSLibraryStartup {
    let library: any SnipLibrary
    let sourceLibrary: any SnipLibrary
    let userActions: any SnipLibraryUserActions
    let userActionsFactory: SnipLibraryUserActionsFactory
    let shareImports: ShareImportStore?
    let error: String?
    let uiTestAttachmentURLs: [URL]
    let seedsCopyShareFixtures: Bool
    let recoveryScope: SnipRecoveryScope?
    let syncModeStore: SnipSyncModeStore?
    let syncModeRootURL: URL
    let libraryRootURL: URL
    let clipboardRootURL: URL
    let attachmentCacheRootURL: URL?
}

@MainActor
final class IOSAppSession {
    let model: IOSAppModel
    let clipboard: IOSClipboardModel
    let syncedContentSettings: SyncedContentSettingsModel
    let composer: CompactComposerStorage
    private let deviceSession: IOSAppSession?
    var device: IOSAppSession { deviceSession ?? self }
    weak var settingsBackupLifetime: IOSSettingsBackupLifetime?
    lazy var copyShare: IOSCopyShareCoordinator = deviceSession?.copyShare ?? IOSCopyShareCoordinator()

    private let shareImporter: IOSShareImportCoordinator?
    var isImportingShares: Bool { shareImporter?.isImporting == true }
    private let shareDestinationPublisher: ShareListCatalogPublisher?
    private let cloudSyncSession: (any IOSCloudSyncSessionHandling)?
    private let cloudLifecycleHooks: SnipSnapCloudLifecycleHooks
    private var automaticSyncTask: Task<Void, Never>?

    init(
        library: any SnipLibrary,
        userActions: (any SnipLibraryUserActions)? = nil,
        userActionsFactory: @escaping SnipLibraryUserActionsFactory = { DirectSnipLibraryUserActions(library: $0) },
        recoveryScope: SnipRecoveryScope? = nil,
        shareImports: ShareImportStore? = nil,
        initialSnapshot: SnipLibrarySnapshot = SnipLibrarySnapshot(
            snips: [],
            lists: [.inbox]
        ),
        startupError: String? = nil,
        syncedContentSettings: SyncedContentSettingsModel = SyncedContentSettingsModel(
            mode: .localOnly
        ),
        cloudSyncSession: (any IOSCloudSyncSessionHandling)? = nil,
        shareImportOperation: (@Sendable () async -> ShareImportSummary)? = nil,
        cloudSyncHandler: (any OptionalCloudSyncHandling)? = nil,
        haptics: IOSHapticFeedback = IOSHapticFeedback(),
        clipboardRootURL: URL? = nil,
        clipboardSyncRootURL: URL? = nil,
        clipboardContainerIdentifier: String? = nil,
        composer: CompactComposerStorage = CompactComposerStorage(),
        deviceSession: IOSAppSession? = nil,
        defaults: UserDefaults = .standard,
        diagnostics: AppDiagnosticRecorder = .live
    ) {
        self.deviceSession = deviceSession
        self.composer = composer
        let shareDestinationPublisher = shareImports.map {
            ShareListCatalogPublisher(imports: $0)
        }
        let model = IOSAppModel(
            library: library,
            defaults: defaults,
            userActions: userActions,
            userActionsFactory: userActionsFactory,
            recoveryScope: recoveryScope,
            initialSnapshot: initialSnapshot,
            startupError: startupError,
            cloudSyncHandler: cloudSyncHandler,
            haptics: deviceSession?.model.haptics ?? haptics,
            diagnostics: diagnostics,
            publishShareDestinations: shareDestinationPublisher.map { publisher in
                { lists in
                    publisher.enqueue(lists)
                }
            }
        )
        self.model = model
        self.shareDestinationPublisher = shareDestinationPublisher
        let clipboard = deviceSession?.clipboard ?? IOSClipboardModel(
            rootURL: clipboardRootURL ?? FileManager.default.temporaryDirectory.appendingPathComponent("Clipboard-Preview-" + UUID().uuidString),
            syncRootURL: clipboardSyncRootURL,
            settings: syncedContentSettings,
            containerIdentifier: clipboardContainerIdentifier,
            generation: {
                guard let clipboardSyncRootURL else { return nil }
                let namespace = SyncModeActivationManifestReader.activeCloudNamespace(
                    atSyncModeRootURL: clipboardSyncRootURL
                )
                return SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: namespace)?.rawValue
            },
            diagnostics: diagnostics
        )
        self.clipboard = clipboard
        self.syncedContentSettings = syncedContentSettings
        self.cloudSyncSession = cloudSyncSession

        let activeShareImportOperation = shareImportOperation ?? shareImports.map { imports in
            { @Sendable in
                guard await imports.pendingImportCount() > 0 else {
                    return ShareImportSummary(imported: 0, failed: 0)
                }
                if let cloudSyncSession {
                    do {
                        let active = try await cloudSyncSession.iosActiveLibrary()
                        return await imports.importPending(into: active.library)
                    } catch {
                        diagnostics.record(.failure(
                            operation: "share.import_library", error: error, visibility: .background))
                        return ShareImportSummary(imported: 0, failed: 1)
                    }
                }
                return await imports.importPending(into: library)
            }
        }
        let syncOperation: @MainActor @Sendable () async throws -> Void = {
            if deviceSession != nil {
                await cloudSyncHandler?.scheduleSyncAfterLocalChange()
                return
            }
            try await Self.synchronizeCloudSessionOrThrow(
                cloudSyncSession,
                model: model,
                settings: syncedContentSettings,
                clipboard: clipboard
            )
        }
        if let activeShareImportOperation {
            shareImporter = IOSShareImportCoordinator(
                model: model,
                importOperation: activeShareImportOperation,
                syncOperation: syncOperation
            )
        } else {
            shareImporter = nil
        }

        if let cloudSyncSession {
            let reloadActiveLibrary: SyncedContentSettingsModel.CompletionAction = {
                let active = try await cloudSyncSession.iosActiveLibrary()
                await model.replaceLibrary(
                    active.library,
                    recoveryScope: active.recoveryScope
                )
            }
            syncedContentSettings.setEnableCompletionAction(reloadActiveLibrary)
            syncedContentSettings.setDisableCompletionAction(reloadActiveLibrary)
        }
        cloudLifecycleHooks = SnipSnapCloudLifecycleHooks {
            await cloudSyncSession?.requestRemoteChanges()
        }
        if let cloudSyncSession {
            let results = cloudSyncSession.automaticSyncResults
            automaticSyncTask = Task { [weak self] in
                for await result in results {
                    guard let self, !Task.isCancelled else { return }
                    await self.handleAutomaticSyncResult(result)
                }
            }
        }
    }

    /// `afterLoading` runs once the library is loaded, before sync and share imports.
    func launch(afterLoading: () -> Void = {}) async {
        await model.load()
        afterLoading()
        await foreground()
    }

    func foreground() async {
        if model.showsReadLibrary {
            shareDestinationPublisher?.enqueue(model.lists, force: true)
        } else if shareImporter == nil {
            // With a share importer, the import below reads the library again.
            await model.load()
        }
        if deviceSession == nil {
            await cloudLifecycleHooks.run()
            await clipboard.synchronize()
        }
        await shareImporter?.importPendingAndReload()
    }

    func syncWhenPossible() async {
        try? await Self.synchronizeCloudSessionOrThrow(
            cloudSyncSession,
            model: model,
            settings: syncedContentSettings,
            clipboard: clipboard
        )
        await clipboard.synchronize()
    }

    func retrySyncWhenPossible() async {
        model.haptics.invalidatePendingFeedback()
        if deviceSession != nil {
            await model.cloudSyncHandler?.retrySyncWhenPossible()
            return
        }
        await syncedContentSettings.performExplicitSync {
            try? await Self.synchronizeCloudSessionOrThrow(
                cloudSyncSession,
                model: model,
                settings: syncedContentSettings,
                clipboard: clipboard,
                retryingUserRecoverableFailures: true
            )
            await clipboard.synchronize()
        }
    }

    func scheduleSyncAfterLocalChange() async {
        await cloudSyncSession?.scheduleAutomaticSync()
    }

    private func handleAutomaticSyncResult(_ result: SnipSnapCloudSyncResult) async {
        switch result {
        case .contentUpdated:
            await model.loadDuringSync()
        case .syncCompleted:
            await model.loadDuringSync()
            syncedContentSettings.recordOutstandingSyncRecovered()
        case .syncScheduled:
            break
        case .iCloudDataReset, .iCloudSignedOut, .iCloudAccountChanged:
            clipboard.stop()
            await clipboard.resetAccountBinding()
            if let cloudSyncSession,
               let active = try? await cloudSyncSession.iosActiveLibrary()
            {
                await model.replaceLibrary(
                    active.library,
                    recoveryScope: active.recoveryScope
                )
            }
            let issue = result.syncStopIssue ?? .iCloudAccountChanged
            syncedContentSettings.recordSyncStopped(issue)
        case .syncIssue(let issue):
            // An unresolved issue can arrive with downloaded snips.
            await model.loadDuringSync()
            syncedContentSettings.recordSyncFailure(issue)
            return
        default:
            break
        }
    }

    private static func synchronizeCloudSessionOrThrow(
        _ session: (any IOSCloudSyncSessionHandling)?,
        model: IOSAppModel,
        settings: SyncedContentSettingsModel,
        clipboard: IOSClipboardModel,
        retryingUserRecoverableFailures: Bool = false
    ) async throws {
        guard let session else { return }
        let syncStart = settings.recordSyncStarted()
        var stopIssue: SyncedContentSyncIssue?
        do {
            let result: SnipSnapCloudSyncResult
            if retryingUserRecoverableFailures {
                result = try await session.retrySynchronization()
            } else {
                result = try await session.synchronize()
            }
            switch result {
            case .noChange:
                break
            case .contentUpdated:
                await model.load()
            case .syncCompleted:
                await model.load()
                settings.recordOutstandingSyncRecovered()
            case .syncScheduled:
                break
            case .iCloudSyncSettingUp, .iCloudSyncEnabled:
                guard await result.applyEnableProgress(to: settings, started: syncStart, reload: {
                    let active = try await session.iosActiveLibrary()
                    await model.replaceLibrary(active.library, recoveryScope: active.recoveryScope)
                }) else { return }
            case .iCloudDataReset, .iCloudSignedOut, .iCloudAccountChanged:
                let issue = result.syncStopIssue ?? .iCloudAccountChanged
                stopIssue = issue
                clipboard.stop()
                await clipboard.resetAccountBinding()
                let active = try await session.iosActiveLibrary()
                await model.replaceLibrary(active.library, recoveryScope: active.recoveryScope)
                settings.recordSyncStopped(issue)
            case .syncIssue(let issue):
                settings.recordSyncFailure(issue)
                return
            }
            settings.recordSyncCompleted()
        } catch {
            settings.recordSyncFailure(SnipSnapCloudSyncIssueMapper.issue(for: error))
            if let stopIssue { settings.recordSyncStopped(stopIssue) }
            throw error
        }
    }
}

@MainActor
final class IOSCloudSyncActionBridge {
    weak var session: IOSAppSession?

    func syncWhenPossible() async {
        await session?.syncWhenPossible()
    }

    func retrySyncWhenPossible() async {
        await session?.retrySyncWhenPossible()
    }

    func scheduleSyncAfterLocalChange() async {
        await session?.scheduleSyncAfterLocalChange()
    }
}

@MainActor
final class IOSShareImportCoordinator {
    private enum ImportPhase {
        case idle
        case importing(Task<Void, Never>, run: UUID, trailingPassQueued: Bool)
    }

    private let model: IOSAppModel
    private let importOperation: @Sendable () async -> ShareImportSummary
    private let syncOperation: @MainActor @Sendable () async throws -> Void
    private var phase = ImportPhase.idle
    var isImporting: Bool {
        if case .importing = phase { return true }
        return false
    }

    init(
        model: IOSAppModel,
        importOperation: @escaping @Sendable () async -> ShareImportSummary,
        syncOperation: @escaping @MainActor @Sendable () async throws -> Void = {}
    ) {
        self.model = model
        self.importOperation = importOperation
        self.syncOperation = syncOperation
    }

    func importPendingAndReload() async {
        if case .importing(let task, let run, _) = phase {
            phase = .importing(task, run: run, trailingPassQueued: true)
            await task.value
            return
        }
        let run = UUID()
        let task = Task { [self] in
            var importFailures = 0
            repeat {
                startPass(of: run)
                importFailures = await runPass()
            } while hasQueuedTrailingPass(in: run)
            finishImport(run)
            report(importFailures)
        }
        phase = .importing(task, run: run, trailingPassQueued: false)
        await task.value
    }

    /// Clearing the queued pass when a pass starts, not when one ends, lets a trigger that
    /// arrives before the first pass runs join that pass.
    private func startPass(of run: UUID) {
        guard case .importing(let task, run, trailingPassQueued: true) = phase else { return }
        phase = .importing(task, run: run, trailingPassQueued: false)
    }

    private func hasQueuedTrailingPass(in run: UUID) -> Bool {
        if case .importing(_, run, trailingPassQueued: true) = phase { return true }
        return false
    }

    private func finishImport(_ run: UUID) {
        guard case .importing(_, run, _) = phase else { return }
        phase = .idle
    }

    private func runPass() async -> Int {
        let summary = await importOperation()
        await model.load()
        if summary.imported > 0 {
            try? await syncOperation()
        }
        return summary.failed
    }

    private func report(_ importFailures: Int) {
        guard importFailures > 0 else { return }
        // The library's own error explains why its shares are still waiting.
        guard model.showsReadLibrary else {
            model.diagnostics.record(.failure(
                operation: "share.import", errorCode: "import.partialFailure", visibility: .background))
            return
        }
        model.presentError(
            String(localized: "Some shared items couldn’t be added. Snip Snap will try again when you reopen the app."),
            operation: "share.import",
            diagnosticCode: "import.partialFailure"
        )
    }
}
