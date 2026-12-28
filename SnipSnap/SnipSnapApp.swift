import AppKit
import SnipSnapCloud
import SnipSnapCore
import Sparkle
import SnipSnapPersistence
import SwiftUI

@MainActor
enum BackupImportOpenPanel {
    static func makePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import backup")
        panel.prompt = String(localized: "Review backup")
        panel.message = String(localized: "Choose a backup folder that includes attachments, or a JSON file without attachments.")
        panel.allowedContentTypes = [.folder, .json]
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        return panel
    }
}

private extension ShortcutKeyChord {
    var swiftUIEventModifiers: SwiftUI.EventModifiers {
        var result: SwiftUI.EventModifiers = []
        let flags = eventModifierFlags
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.command) { result.insert(.command) }
        return result
    }
}

private extension View {
    @ViewBuilder
    func appKeyboardShortcut(_ chord: ShortcutKeyChord) -> some View {
        if let character = chord.menuKeyEquivalent.first {
            keyboardShortcut(KeyEquivalent(character), modifiers: chord.swiftUIEventModifiers)
        } else {
            self
        }
    }
}

@main
@MainActor
struct SnipSnapApp: App {
    @NSApplicationDelegateAdaptor(SnipSnapApplicationDelegate.self) private var appDelegate
    @State private var diagnosticSettings = AppDiagnosticSettingsModel()

    var body: some Scene {
        Settings {
            SelectedLibraryView(libraries: appDelegate.coordinator.libraries) { model in
                AppSettingsContent(
                    model: model,
                    shortcutSettings: appDelegate.shortcutSettings,
                    syncedContentSettings: appDelegate.syncedContentSettings,
                    coordinator: appDelegate.coordinator,
                    cloudSyncHandler: appDelegate.cloudSyncHandler,
                    updateChannelSettings: appDelegate.updateChannelSettings,
                    updaterController: appDelegate.updateSettingsVisible
                        ? appDelegate.updaterController
                        : nil,
                    diagnostics: diagnosticSettings
                )
            }
            .environment(\.libraryAccounts, appDelegate.accounts)
            .appFont(.body)
        }
        .defaultSize(width: 560, height: 500)
        .windowResizability(.contentSize)
        .commands {
            SelectedLibraryCommands(
                libraries: appDelegate.coordinator.libraries,
                coordinator: appDelegate.coordinator
            )
            if appDelegate.updateChecksEnabled {
                UpdateCommands(updaterController: appDelegate.updaterController)
            }
        }
    }
}

private struct SelectedLibraryView<Content: View>: View {
    @ObservedObject var libraries: MacLibrarySelection
    @ViewBuilder let content: (AppModel) -> Content

    var body: some View { content(libraries.model) }
}

private struct SelectedLibraryCommands: Commands {
    @ObservedObject var libraries: MacLibrarySelection
    let coordinator: AppCoordinator

    var body: some Commands {
        SnipCommands(applicationModel: libraries.model, coordinator: coordinator)
    }
}

private struct AppSettingsContent: View {
    @ObservedObject var model: AppModel
    let shortcutSettings: ShortcutSettings
    let syncedContentSettings: SyncedContentSettingsModel
    let coordinator: AppCoordinator
    let cloudSyncHandler: (any OptionalCloudSyncHandling)?
    let updateChannelSettings: UpdateChannelSettings
    let updaterController: SPUStandardUpdaterController?
    let diagnostics: AppDiagnosticSettingsModel

    var body: some View {
        TabView {
            Form {
                Section("Appearance") {
                    Picker("Appearance", selection: Binding(
                        get: { model.appearance },
                        set: { model.setAppearance($0) }
                    )) {
                        Text("System").tag(AppAppearance.system)
                        Text("Light").tag(AppAppearance.light)
                        Text("Dark").tag(AppAppearance.dark)
                    }
                    .accessibilityIdentifier("settings-appearance")
                }
                PanelUseSettingSection(use: coordinator.panelUse)
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gearshape") }

            ClipboardSettingsView(history: model.clipboardHistory)
                .tabItem { Label("Clipboard", systemImage: "clipboard") }

            ShortcutSettingsView(coordinator: coordinator)
                .environmentObject(shortcutSettings)
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }

            VStack(spacing: 0) {
                SyncedContentSettingsView(
                    model: syncedContentSettings,
                    clipboard: model.clipboardHistory,
                    diagnostics: diagnostics,
                    retryAction: {
                        if syncedContentSettings.mode == .localOnly {
                            await syncedContentSettings.enableICloudSync()
                        } else {
                            await cloudSyncHandler?.retrySyncWhenPossible()
                        }
                    }
                )
            }
                .tabItem { Label("iCloud", systemImage: "icloud") }

            BackupSettingsView(model: model, coordinator: coordinator)
                .tabItem { Label("Backups", systemImage: "externaldrive") }

            if let updaterController {
                UpdateSettingsView(
                    settings: updateChannelSettings,
                    updater: updaterController.updater
                )
                .tabItem { Label("Updates", systemImage: "arrow.triangle.2.circlepath") }
            }
        }
        .frame(width: 560, height: 500)
        .preferredColorScheme(model.appearance.colorScheme)
    }
}

@MainActor
final class SnipSnapApplicationDelegate: NSObject, NSApplicationDelegate {
    let accounts: LibraryAccounts
    private var deviceModel: AppModel { coordinator.libraries.device }
    let shortcutSettings: ShortcutSettings
    let syncedContentSettings: SyncedContentSettingsModel
    let cloudSyncSession: SnipSnapCloudSyncSession?
    let cloudLifecycleHooks: SnipSnapCloudLifecycleHooks
    let coordinator: AppCoordinator
    let fileDropController: PanelFileDropController
    let dragSessionController: PanelDragSessionController
    let updaterController: SPUStandardUpdaterController
    let updateChannelSettings: UpdateChannelSettings
    let updateChecksEnabled: Bool
    let updateSettingsVisible: Bool
    let cloudSyncHandler: (any OptionalCloudSyncHandling)?
    private var cloudAccountObserver: NSObjectProtocol?
    private var cliRequestObserver: NSObjectProtocol?
    private var automaticSyncTask: Task<Void, Never>?
    private var cliCleanupTask: Task<Void, Never>?
    private var mainPanel: SnipSnapPanel?
    private var isFlushingBeforeTermination = false
    private let cliRequests: SnipCLIRequestStore
    private let cliLifecycle: SnipCLIAppLifecycle
    private let shareListCatalogPublisher: ShareListCatalogPublisher?
    private func cliApplicationHandler(for model: AppModel) -> SnipCLIApplicationHandler {
        let updater = updaterController
        let checksEnabled = updateChecksEnabled
        return SnipCLIApplicationHandler(
            model: model, coordinator: coordinator,
            syncedContentSettings: accounts.selected?.settings ?? syncedContentSettings,
            clipboardSyncSettings: syncedContentSettings,
            updates: SnipCLIApplicationUpdates(
                settings: updateChannelSettings, settingsVisible: updateSettingsVisible,
                canCheckForUpdates: { checksEnabled && updater.updater.canCheckForUpdates },
                checkForUpdates: { updater.checkForUpdates(nil) },
                resetUpdateCycle: { updater.updater.resetUpdateCycleAfterShortDelay() }
            ),
            cloudSyncHandler: model.cloudSyncHandler,
            activeScopeToken: activeCLIScopeToken(for: model),
            panel: { [weak self] in self?.mainPanel }
        )
    }

    /// The token readiness publishes once it adopts the active store's library.
    private func activeCLIScopeToken(for model: AppModel) -> @MainActor () async throws -> String {
        if model !== deviceModel, let account = accounts.selected {
            return { AppModel.cliScopeToken(for: try await account.activeRecoveryScope(), accountID: account.id) }
        }
        guard model === deviceModel, let cloudSyncSession else {
            // Without a cloud session, readiness reloads the same library.
            return { model.cliScopeToken }
        }
        return { AppModel.cliScopeToken(for: try await cloudSyncSession.activeRecoveryScope()) }
    }

    override init() {
        let isReleaseApp = Bundle.main.bundleIdentifier == "world.sree.snipsnap"
        let libraryStoreURL = SwiftDataSnipLibrary.defaultStoreURL()
        let store = MacLocalSnipLibraryBootstrap.open(storeURL: libraryStoreURL)
        let library = store.library
        let attachmentCacheRootURL = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first.map(SnipSnapAppGroupContainer.cloudAttachmentCacheRootURL(inCachesDirectory:))
        let syncModeRootURL = LocalSnipStorePaths(storeURL: libraryStoreURL).rootDirectory
            .appendingPathComponent("SyncMode", isDirectory: true)
        let cliRequestStore = SnipCLIRequestStore(
            rootURL: LocalSnipStorePaths(storeURL: libraryStoreURL).rootDirectory
        )
        cliRequests = cliRequestStore
        let cliLifecycle = SnipCLIAppLifecycle(store: cliRequestStore, instance: SnipCLIAppInstance(
            pid: ProcessInfo.processInfo.processIdentifier,
            launchDate: NSRunningApplication.current.launchDate ?? .distantPast,
            applicationURL: Bundle.main.bundleURL
        ))
        self.cliLifecycle = cliLifecycle
#if DEBUG
        let usesSimulatedSyncSettings =
            ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_SYNC_SETTINGS"] == "1"
        let initializeSyncModeStore = usesSimulatedSyncSettings
#else
        let initializeSyncModeStore = false
#endif
        let assembly = SnipLibraryAssembly(
            library: library,
            syncModeRootURL: syncModeRootURL,
            attachmentCacheRootURL: attachmentCacheRootURL,
            initializeSyncModeStore: initializeSyncModeStore
        )
        let shareRoot = SnipSnapAppGroupContainer.resolve()?.url
        accounts = LibraryAccounts(
            libraryRootURL: syncModeRootURL.deletingLastPathComponent(),
            attachmentCacheRootURL: attachmentCacheRootURL,
            shareRootURL: shareRoot
        )
        let shareListCatalogPublisher = shareRoot.map {
            ShareListCatalogPublisher(imports: ShareImportStore(sharedRootURL: $0))
        }
        let model = AppModel(
            library: assembly.library,
            initialError: store.errorMessage ?? (assembly.libraryUnavailable
                ? String(localized: "Snip Snap couldn’t open your local library, so it can’t save new snips.")
                : nil),
            recoveryScope: assembly.recoveryScope,
            userActions: assembly.userActions,
            userActionsFactory: assembly.userActionsFactory,
            publishShareDestinations: shareListCatalogPublisher.map { publisher in
                { lists in publisher.enqueue(lists) }
            }
        )
        let shortcutSettings = ShortcutSettings()
        let updateChannelSettings = UpdateChannelSettings()
        let cloudServices: SnipSnapCloudAppServices
#if DEBUG
        if ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_SYNC_ENABLE"] == "1" {
            cloudServices = SnipSnapCloudAppAssembly.simulatedLocalOnlyServices(
                rootURL: syncModeRootURL,
                attachmentCacheRootURL: attachmentCacheRootURL,
                sourceLibrary: library,
                syncModeStore: assembly.syncModeStore
            )
        } else if usesSimulatedSyncSettings {
            cloudServices = SnipSnapCloudAppAssembly.simulatedServices(
                rootURL: syncModeRootURL,
                syncModeStore: assembly.syncModeStore
            )
        } else {
            cloudServices = SnipSnapCloudAppAssembly.services(
                rootURL: syncModeRootURL,
                attachmentCacheRootURL: attachmentCacheRootURL,
                sourceLibrary: library,
                syncModeStore: assembly.syncModeStore,
                containerIdentifier: Bundle.main.object(
                    forInfoDictionaryKey: "SnipSnapCloudKitContainerIdentifier"
                ) as? String
            )
        }
#else
        cloudServices = SnipSnapCloudAppAssembly.services(
            rootURL: syncModeRootURL,
            attachmentCacheRootURL: attachmentCacheRootURL,
            sourceLibrary: library,
            syncModeStore: assembly.syncModeStore,
            containerIdentifier: Bundle.main.object(
                forInfoDictionaryKey: "SnipSnapCloudKitContainerIdentifier"
            ) as? String
        )
#endif
        if let container = Bundle.main.object(forInfoDictionaryKey: "SnipSnapCloudKitContainerIdentifier") as? String,
           !container.isEmpty, cloudServices.syncSession != nil {
            model.clipboardHistory.configureSync(containerIdentifier: container, rootURL: syncModeRootURL,
                mainEnabled: {
                    guard cloudServices.syncedContentSettings.mode == .iCloudSync else { return false }
                    return cloudServices.syncedContentSettings.state != .disabling
                },
                generation: {
                    let namespace = SyncModeActivationManifestReader.activeCloudNamespace(atSyncModeRootURL: syncModeRootURL)
                    return SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: namespace)?.rawValue
                })
        }
        let fileDropController = PanelFileDropController()
        let dragSessionController = PanelDragSessionController()
        coordinator = AppCoordinator(model: model, shortcutSettings: shortcutSettings)
        let libraries = coordinator.libraries
        self.shareListCatalogPublisher = shareListCatalogPublisher
        self.shortcutSettings = shortcutSettings
        self.updateChannelSettings = updateChannelSettings
        syncedContentSettings = cloudServices.syncedContentSettings
        cloudSyncSession = cloudServices.syncSession
        self.fileDropController = fileDropController
        self.dragSessionController = dragSessionController
        updateChecksEnabled = isReleaseApp &&
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
#if DEBUG
        updateSettingsVisible = updateChecksEnabled ||
            ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_UPDATE_SETTINGS"] == "1"
#else
        updateSettingsVisible = updateChecksEnabled
#endif
        let reloadActiveLibrary: SyncedContentSettingsModel.CompletionAction = {
            try await libraries.refreshDevice(using: cliLifecycle)
        }
        let performSync: @MainActor @Sendable (Bool) async -> Void = { retry in
            guard let session = cloudServices.syncSession else { return }
            let syncStart = cloudServices.syncedContentSettings.recordSyncStarted()
            var stopIssue: SyncedContentSyncIssue?
            do {
                let result: SnipSnapCloudSyncResult
                if retry {
                    result = try await session.retrySynchronization()
                } else {
                    result = try await session.synchronize()
                }
                switch result {
                case .noChange:
                    break
                case .contentUpdated:
                    await model.reload()
                case .syncCompleted:
                    await model.reload()
                    cloudServices.syncedContentSettings.recordOutstandingSyncRecovered()
                case .syncScheduled:
                    break
                case .iCloudDataReset, .iCloudSignedOut, .iCloudAccountChanged:
                    let issue = result.syncStopIssue ?? .iCloudAccountChanged
                    stopIssue = issue
                    await model.suspendCLIActiveScope(in: cliRequestStore)
                    await model.clipboardHistory.resetCloudAccount()
                    try await reloadActiveLibrary()
                    cloudServices.syncedContentSettings.recordSyncStopped(issue)
                case .syncIssue(let issue):
                    cloudServices.syncedContentSettings.recordSyncFailure(issue)
                    return
                case .iCloudSyncSettingUp, .iCloudSyncEnabled:
                    guard await result.applyEnableProgress(to: cloudServices.syncedContentSettings,
                        started: syncStart, reload: reloadActiveLibrary) else { return }
                }
                cloudServices.syncedContentSettings.recordSyncCompleted()
                await model.clipboardHistory.syncNow()
            } catch {
                cloudServices.syncedContentSettings.recordSyncFailure(
                    SnipSnapCloudSyncIssueMapper.issue(for: error)
                )
                if let stopIssue { cloudServices.syncedContentSettings.recordSyncStopped(stopIssue) }
            }
        }
        let syncAction: SnipSnapCloudLifecycleHooks.SyncAction = {
            await performSync(false)
        }
        let retryAction: SnipSnapCloudSyncHandler.SyncAction = {
            await cloudServices.syncedContentSettings.performExplicitSync {
                await performSync(true)
            }
        }
        let scheduleAction: SnipSnapCloudSyncHandler.SyncAction = {
            await cloudServices.syncSession?.scheduleAutomaticSync()
        }
        let lifecycleScheduleAction: SnipSnapCloudLifecycleHooks.SyncAction = {
            await cloudServices.syncSession?.requestRemoteChanges()
            model.clipboardHistory.requestSync()
        }
        cloudLifecycleHooks = SnipSnapCloudLifecycleHooks(
            syncWhenPossible: lifecycleScheduleAction
        )
        let productionCloudSyncHandler = cloudServices.makeCloudSyncHandler(
            syncWhenPossible: syncAction,
            retrySyncWhenPossible: retryAction,
            scheduleSyncAfterLocalChange: scheduleAction
        )
#if DEBUG
        let simulatedCloudSyncHandler: SimulatedCloudSyncHandler? =
            usesSimulatedSyncSettings && productionCloudSyncHandler == nil
            ? SimulatedCloudSyncHandler(
                syncWhenPossible: syncAction,
                retrySyncWhenPossible: retryAction,
                scheduleSyncAfterLocalChange: scheduleAction
            )
            : nil
        let appCloudSyncHandler: (any OptionalCloudSyncHandling)? =
            simulatedCloudSyncHandler ?? productionCloudSyncHandler
        cloudSyncHandler = appCloudSyncHandler
        model.setCloudSyncHandler(appCloudSyncHandler)
#else
        cloudSyncHandler = productionCloudSyncHandler
        model.setCloudSyncHandler(productionCloudSyncHandler)
#endif
        updaterController = SPUStandardUpdaterController(
            startingUpdater: updateChecksEnabled,
            updaterDelegate: updateChannelSettings,
            userDriverDelegate: nil
        )
        if cloudSyncSession != nil {
            syncedContentSettings.setEnableCompletionAction(reloadActiveLibrary)
            syncedContentSettings.setDisableCompletionAction(reloadActiveLibrary)
        }
        super.init()
        libraries.connect(accounts, canSwitch: { [weak self] in
            guard let self else { return false }
            return !isFlushingBeforeTermination && coordinator.selectionCapturesInFlight == 0
                && !fileDropController.isTargeted && !dragSessionController.isDragging
        }, didSwitch: { [weak coordinator] in
            coordinator?.libraryDidChange()
        }, scopeChanged: { [weak self] in
            guard let self else { return }
            Task { await self.reloadActiveLibrary(refreshDevice: false) }
        })
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // As a test host the app runs in the background, so tests that show panels never take focus.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            NSApp.setActivationPolicy(.prohibited)
            var testHostFocus = ApplicationFocus.system
            testHostFocus.activateSnipSnap = {}
            testHostFocus.activate = { _ in }
            testHostFocus.postPaste = { _ in false }
            AppCoordinator.defaultApplicationFocus = testHostFocus
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        let rootView = SelectedLibraryView(libraries: coordinator.libraries) {
            [coordinator, fileDropController, dragSessionController, syncedContentSettings] model in
            ContentView(
                coordinator: coordinator,
                fileDropController: fileDropController,
                dragSessionController: dragSessionController,
                syncedContentSettings: syncedContentSettings
            )
            .environmentObject(model)
            .id(ObjectIdentifier(model))
        }
        .appFont(.body)
        .environment(\.libraryAccounts, accounts)
        .environmentObject(shortcutSettings)
        let hostingView = PanelFileDropHostingView(
            rootView: rootView,
            controller: fileDropController,
            dragSessionController: dragSessionController
        )
        let hostingController = NSViewController()
        hostingController.view = hostingView
        let panel = SnipSnapPanel.make(
            contentViewController: hostingController,
            frameAutosaveName: AppWindowDefaults.frameAutosaveName
        )
        coordinator.attachPanelWindow(panel)
        coordinator.start()
        accounts.foreground()
        // Start before this method returns: activation refreshes must join the startup check.
        let cliStartup = cliLifecycle.start(prepare: { [self] in
            guard let cloudSyncSession else { return }
            do {
                if let issue = try await cloudSyncSession.checkActiveAccount().syncStopIssue {
                    await deviceModel.clipboardHistory.resetCloudAccount()
                    syncedContentSettings.recordSyncStopped(issue)
                }
            } catch {
                // Quitting cancels the check; that is not a sync failure.
                guard !Task.isCancelled else { return }
                syncedContentSettings.recordSyncFailure(SnipSnapCloudSyncIssueMapper.issue(for: error))
            }
        }, reconcile: { [self] in
            let token = try await coordinator.libraries.reconcileCLI {
                if let cloudSyncSession {
                    let active = try await cloudSyncSession.activeLibrary()
                    await deviceModel.replaceLibrary(active.library, recoveryScope: active.recoveryScope)
                } else {
                    await deviceModel.reload()
                }
                shareListCatalogPublisher?.enqueue(deviceModel.lists, force: true)
            }
            try await cliRequests.pruneAbandoned()
            return token
        }, scheduleSync: { [cloudLifecycleHooks] in
            await cloudLifecycleHooks.run()
        })
        Task {
            do {
                try await cliStartup.value
            } catch is CancellationError {
                // Normal termination cancels an unfinished startup check.
            } catch {
                if !isFlushingBeforeTermination { coordinator.libraries.model.presentError(error, operation: "cli.readiness") }
            }
        }
        if let cloudSyncSession {
            let results = cloudSyncSession.automaticSyncResults
            automaticSyncTask = Task { @MainActor [weak self] in
                for await result in results {
                    guard let self, !Task.isCancelled else { return }
                    await self.handleAutomaticSyncResult(result)
                }
            }
        }
        cloudAccountObserver = NotificationCenter.default.addObserver(
            forName: SnipSnapCloudNotifications.accountChanged,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.cloudSyncHandler?.syncWhenPossible()
            }
        }
        cliRequestObserver = DistributedNotificationCenter.default().addObserver(
            forName: SnipCLIRequestStore.pendingNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.processPendingCLIRequests()
            }
        }
        cliCleanupTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled else { return }
                guard let self else { return }
                try? await self.cliRequests.pruneAbandoned()
                await self.restoreCLIAvailabilityIfNeeded()
            }
        }
        if !panel.restoredSavedFrame {
            panel.center()
        }
        mainPanel = panel
#if DEBUG
        if ProcessInfo.processInfo.environment["SNIP_SNAP_SHOW_PANEL_ON_LAUNCH"] == "1" {
            panel.makeKeyAndOrderFront(nil)
        }
#endif
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard mainPanel != nil else { return }
        accounts.foreground()
        // A finished reload runs the lifecycle hook, which asks for remote changes.
        Task { await self.reloadActiveLibrary() }
    }

    func applicationDidResignActive(_ notification: Notification) {
        accounts.background()
    }

    private func reloadActiveLibrary(refreshDevice: Bool = true) async {
        guard !isFlushingBeforeTermination else { return }
        do {
            if refreshDevice {
                try await coordinator.libraries.refreshDevice(using: cliLifecycle)
            } else {
                try await cliLifecycle.refresh()
            }
        } catch is CancellationError {
        } catch {
            if !isFlushingBeforeTermination { coordinator.libraries.model.presentError(error, operation: "cli.readiness") }
        }
    }

    private func restoreCLIAvailabilityIfNeeded() async {
        let ready = try? await cliRequests.appReadiness()
        guard ready?.scopeToken != coordinator.libraries.model.cliScopeToken else { return }
        await reloadActiveLibrary()
    }

    private func processPendingCLIRequests() async {
        guard !isFlushingBeforeTermination else { return }
        await cliRequests.processPending { [self] request in
            let model = coordinator.libraries.model
            guard request.scopeToken == model.cliScopeToken else { throw SnipCLIRequestError.scopeChanged }
            return try await model.whileUsingLibrary {
                if case .extended(.application(let action)) = request.action {
                    return try await cliApplicationHandler(for: model).handle(request, action: action)
                }
                return try await model.handleCLIRequest(request)
            }
        }
    }

    private func handleAutomaticSyncResult(_ result: SnipSnapCloudSyncResult) async {
        let model = deviceModel
        switch result {
        case .contentUpdated:
            await model.reload()
        case .syncCompleted:
            await model.reload()
            syncedContentSettings.recordOutstandingSyncRecovered()
            model.clipboardHistory.requestSync()
        case .syncScheduled:
            break
        case .iCloudDataReset, .iCloudSignedOut, .iCloudAccountChanged:
            await model.suspendCLIActiveScope(in: cliRequests)
            await model.clipboardHistory.resetCloudAccount()
            await reloadActiveLibrary()
            let issue = result.syncStopIssue ?? .iCloudAccountChanged
            syncedContentSettings.recordSyncStopped(issue)
        case .syncIssue(let issue):
            // An unresolved issue can arrive with downloaded snips.
            await model.reload()
            syncedContentSettings.recordSyncFailure(issue)
            return
        default:
            break
        }
    }



    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isFlushingBeforeTermination else { return .terminateLater }
        isFlushingBeforeTermination = true
        accounts.background()
        cliLifecycle.beginTermination()
        if let cloudAccountObserver {
            NotificationCenter.default.removeObserver(cloudAccountObserver)
            self.cloudAccountObserver = nil
        }
        automaticSyncTask?.cancel()
        automaticSyncTask = nil
        cliCleanupTask?.cancel()
        cliCleanupTask = nil
        coordinator.savePanelWindowFrame(using: AppWindowDefaults.frameAutosaveName)
        Task { @MainActor [self] in
            await coordinator.libraries.model.endCLIAppSession(cliLifecycle)
            coordinator.libraries.model.flushComposerDrafts()
            await deviceModel.clipboardHistory.flushPersistence()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

}

#if DEBUG
/// Stands in for the sync handler that simulated sync settings lack, so Settings and the CLI
/// reach the app's sync actions.
actor SimulatedCloudSyncHandler: OptionalCloudSyncHandling {
    private let syncAction: SnipSnapCloudSyncHandler.SyncAction
    private let retryAction: SnipSnapCloudSyncHandler.SyncAction
    private let scheduleAction: SnipSnapCloudSyncHandler.SyncAction

    init(
        syncWhenPossible: @escaping SnipSnapCloudSyncHandler.SyncAction,
        retrySyncWhenPossible: @escaping SnipSnapCloudSyncHandler.SyncAction,
        scheduleSyncAfterLocalChange: @escaping SnipSnapCloudSyncHandler.SyncAction
    ) {
        syncAction = syncWhenPossible
        retryAction = retrySyncWhenPossible
        scheduleAction = scheduleSyncAfterLocalChange
    }

    func syncWhenPossible() async { await syncAction() }
    func retrySyncWhenPossible() async { await retryAction() }
    func scheduleSyncAfterLocalChange() async { await scheduleAction() }
    func isCloudSyncActive() async throws -> Bool { true }
    func syncedAttachmentStates() async throws -> [UUID: SyncedAttachmentTransferState] { [:] }
    func prepareSyncedAttachment(_ id: UUID, for use: SyncedAttachmentUse) async throws -> URL {
        throw SnipLibraryError.transferUnsupported
    }
}
#endif

private struct UpdateCommands: Commands {
    let updaterController: SPUStandardUpdaterController

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                updaterController.checkForUpdates(nil)
            }
        }
    }
}

private struct SnipCommands: Commands {
    @ObservedObject private var commandFocus: PanelSnipCommandFocusState
    @ObservedObject private var panelDialogs: PanelDialogPresentationState
    @ObservedObject var applicationModel: AppModel
    let coordinator: AppCoordinator

    init(applicationModel: AppModel, coordinator: AppCoordinator) {
        _commandFocus = ObservedObject(wrappedValue: coordinator.snipCommandFocus)
        _panelDialogs = ObservedObject(wrappedValue: coordinator.panelDialogs)
        self.applicationModel = applicationModel
        self.coordinator = coordinator
    }

    // The AppKit panel is hosted outside the Settings scene's focused-value tree.
    private var model: AppModel? {
        commandFocus.isActive && coordinator.libraries.model === applicationModel ? applicationModel : nil
    }

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Button("Search") { coordinator.focusPanelSearch() }
                .keyboardShortcut("f", modifiers: .command)
        }
        CommandGroup(after: .newItem) {
            Button("Create Backup…") {
                BackupActions(model: applicationModel, coordinator: coordinator).createBackup()
            }
            .disabled(panelDialogs.isPresented)
            Button("Import Backup…") {
                BackupActions(model: applicationModel, coordinator: coordinator).importBackup()
            }
            .disabled(applicationModel.editingID != nil || panelDialogs.isPresented)
        }
        CommandMenu("Snips") {
            Button(SnipCommand.copy.title, systemImage: "doc.on.doc") { perform(.copy) }
                .keyboardShortcut(model == nil ? nil : KeyboardShortcut("c", modifiers: .command))
                .disabled(!isAvailable(.copy))
            Divider()
            Button(SnipCommand.edit.title) { perform(.edit) }
                .keyboardShortcut(model == nil ? nil : KeyboardShortcut("e", modifiers: .command))
                .disabled(!isAvailable(.edit))
            Button(SnipCommand.merge.title) { perform(.merge) }
                .appKeyboardShortcut(coordinator.shortcutSettings.chord(for: .merge))
                .disabled(!isAvailable(.merge))
            Button(SnipCompletionLanguage.toggle, systemImage: "checkmark") { perform(.toggleDone) }
                .appKeyboardShortcut(coordinator.shortcutSettings.chord(for: .toggleDone))
                .disabled(!isAvailable(.toggleDone))
            Divider()
            Button(SnipCommand.delete.title, systemImage: "trash", role: .destructive) { perform(.delete) }
                .keyboardShortcut(.delete, modifiers: [])
                .disabled(!isAvailable(.delete))
        }
    }

    private func isAvailable(_ command: SnipCommand) -> Bool {
        guard !panelDialogs.isPresented else { return false }
        guard let model else { return false }
        if command == .toggleDone, model.selectedSnips.contains(where: \.isPinned) { return false }
        return command.isAvailable(for: model.selection.count)
    }

    private func perform(_ command: SnipCommand) {
        guard let model else { return }
        SnipCommandDispatcher(model: model).perform(command)
    }
}

private struct BackupSettingsView: View {
    @Environment(\.libraryAccounts) private var accounts
    @ObservedObject var model: AppModel
    @ObservedObject private var panelDialogs: PanelDialogPresentationState
    let coordinator: AppCoordinator

    init(model: AppModel, coordinator: AppCoordinator) {
        self.model = model
        self.coordinator = coordinator
        _panelDialogs = ObservedObject(wrappedValue: coordinator.panelDialogs)
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Create a backup") {
                    Button("Create Backup…") {
                        BackupActions(model: model, coordinator: coordinator).createBackup()
                    }
                    .disabled(panelDialogs.isPresented)
                    .accessibilityIdentifier("create-backup")
                }
            } header: {
                HStack {
                    Text("Backups")
                    if let accounts, !accounts.accounts.isEmpty {
                        Text(accounts.selected?.name ?? LibraryAccountMenu.deviceName)
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("Save all your snips, lists, and attachments to a backup folder.")
            }

            Section {
                LabeledContent("Import a backup") {
                    Button("Import Backup…") {
                        BackupActions(model: model, coordinator: coordinator).importBackup()
                    }
                    .disabled(model.editingID != nil || panelDialogs.isPresented)
                    .accessibilityIdentifier("import-backup")
                }
            } footer: {
                Text("Merge a backup into your library. Your existing snips stay.")
            }
        }
        .formStyle(.grouped)
    }
}

@MainActor
private struct BackupActions {
    let model: AppModel
    let coordinator: AppCoordinator

    func importBackup() {
        guard coordinator.libraries.model === model, model.editingID == nil else { return }
        let panel = BackupImportOpenPanel.makePanel()
        coordinator.presentOpenPanel(panel) { urls in
            guard let url = urls?.first else { return }
            model.runLibraryTask { await model.previewBackupImport(from: url) }
        }
    }

    func createBackup() {
        guard coordinator.libraries.model === model else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "Create Backup")
        panel.prompt = String(localized: "Create Backup")
        panel.nameFieldStringValue = String(localized: "Snip Snap Backup")
        panel.canCreateDirectories = true
        coordinator.presentSavePanel(panel) { url in
            guard let url else { return }
            model.runLibraryTask {
                let didAccess = url.startAccessingSecurityScopedResource()
                defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
                do {
                    try await model.createBackup(at: url)
                } catch is CancellationError {
                    return
                } catch let error as ArchiveAttachmentPreparationError {
                    model.presentError(error.underlying, operation: "attachment.prepare")
                } catch {
                    model.presentError(error, operation: "backup.export")
                }
            }
        }
    }
}
