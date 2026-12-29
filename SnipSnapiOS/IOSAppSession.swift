import Foundation
import SnipSnapCloud
import SnipSnapCore
import SnipSnapPersistence

struct IOSLibraryStartup {
    let library: any SnipLibrary
    let sourceLibrary: any SnipLibrary
    let previewBackupImport: SnipBackupImportPreviewer
    let shareImports: ShareImportStore?
    let error: String?
    let uiTestAttachmentURLs: [URL]
    let seedsCopyShareFixtures: Bool
    let recoveryScope: SnipRecoveryScope?
    let syncModeStore: SnipSyncModeStore?
    let libraryUnavailable: Bool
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
    private let cloudSyncSession: SnipSnapCloudSyncSession?
    private let cloudLifecycleHooks: SnipSnapCloudLifecycleHooks
    /// Only this device's library has one. Additional accounts sync through `model.librarySync`.
    private let deviceSync: DeviceLibrarySync?
    /// `model` still holds the unavailable library from launch, which no reload can open.
    private var needsActiveLibrary: Bool

    init(
        library: any SnipLibrary,
        previewBackupImport: @escaping SnipBackupImportPreviewer = { _, _ in
            throw SnipLibraryError.transferUnsupported
        },
        recoveryScope: SnipRecoveryScope? = nil,
        shareImports: ShareImportStore? = nil,
        initialSnapshot: SnipLibrarySnapshot = SnipLibrarySnapshot(
            snips: [],
            lists: [.inbox]
        ),
        startupError: String? = nil,
        libraryUnavailable: Bool = false,
        syncedContentSettings: SyncedContentSettingsModel = SyncedContentSettingsModel(
            mode: .localOnly
        ),
        cloudSyncSession: SnipSnapCloudSyncSession? = nil,
        shareImportOperation: (@Sendable () async -> ShareImportSummary)? = nil,
        librarySync: (any LibrarySyncing)? = nil,
        attachmentHandler: (any SyncedAttachmentHandling)? = nil,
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
        let deviceSync = cloudSyncSession.map {
            DeviceLibrarySync(session: $0, settings: syncedContentSettings)
        }
        self.deviceSync = deviceSync
        needsActiveLibrary = libraryUnavailable && cloudSyncSession != nil
        let librarySync = librarySync ?? deviceSync
        let model = IOSAppModel(
            library: library,
            defaults: defaults,
            previewBackupImport: previewBackupImport,
            recoveryScope: recoveryScope,
            initialSnapshot: initialSnapshot,
            startupError: startupError,
            librarySync: librarySync,
            attachmentHandler: attachmentHandler,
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
                        let active = try await cloudSyncSession.activeLibrary()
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
                await librarySync?.scheduleAfterLocalChange()
            } else {
                await deviceSync?.sync(includingClipboard: false)
            }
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

        cloudLifecycleHooks = SnipSnapCloudLifecycleHooks {
            await deviceSync?.requestRemoteChanges()
        }
        deviceSync?.connect(self)
        deviceSync?.startApplyingAutomaticResults()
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
        } else if needsActiveLibrary, (try? await adoptActiveLibrary()) != nil {
            // Setup worked this time, and adopting the library also read it.
        } else {
            // The import below reads the library too, but only after clipboard sync, which can be slow.
            await model.loadDuringSync()
        }
        if deviceSession == nil {
            await cloudLifecycleHooks.run()
            await clipboard.synchronize()
        }
        await shareImporter?.importPendingAndReload()
    }

    func syncWhenPossible() async {
        await deviceSync?.sync()
    }

    func retrySyncWhenPossible() async {
        model.haptics.invalidatePendingFeedback()
        await model.librarySync?.retry()
    }
}

extension IOSAppSession: DeviceLibrarySyncHost {
    func reloadLibraryContents(duringSync: Bool) async {
        if duringSync { await model.loadDuringSync() } else { await model.load() }
    }

    func adoptActiveLibrary() async throws {
        guard let active = try await cloudSyncSession?.activeLibrary() else { return }
        await model.replaceLibrary(active.library, recoveryScope: active.recoveryScope)
        needsActiveLibrary = false
        syncedContentSettings.showActiveSync()
    }

    func prepareForSyncStop() async {
        clipboard.stop()
        await clipboard.resetAccountBinding()
    }

    func syncClipboard(at moment: DeviceLibrarySyncMoment) async {
        // Coming to the foreground also syncs the clipboard, so a settled automatic sync doesn't.
        if case .requestedSyncEnded = moment { await clipboard.synchronize() }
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
