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
enum SnipSnapLauncher {
    private static let showOpenCopy = Notification.Name("world.sree.snipsnap.show-open-copy")
    private static var libraryLock: OpenLibraryLock?
    private static let rootURL = LocalSnipStorePaths(storeURL: SwiftDataSnipLibrary.defaultStoreURL()).rootDirectory

    /// Runs before the app delegate, which opens the library.
    static func main() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            switch OpenLibraryLock.take(rootURL: rootURL, isRunning: isOpen) {
            case .opened(let lock): libraryLock = lock
            case .openElsewhere(let instance): return show(instance)
            case .unavailable: break
            }
        }
        SnipSnapApp.main()
    }

    static func observeRequestsToShow(_ show: @escaping @MainActor @Sendable () -> Void) -> NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(
            forName: showOpenCopy, object: rootURL.path, queue: .main
        ) { _ in
            Task { @MainActor in show() }
        }
    }

    private static func isOpen(_ instance: SnipCLIAppInstance) -> Bool {
        guard instance.pid != ProcessInfo.processInfo.processIdentifier,
              let app = NSRunningApplication(processIdentifier: instance.pid) else { return false }
        return !app.isTerminated && app.launchDate == instance.launchDate
    }

    private static func show(_ instance: SnipCLIAppInstance?) {
        DistributedNotificationCenter.default().postNotificationName(
            showOpenCopy, object: rootURL.path, userInfo: nil, deliverImmediately: true
        )
        guard let instance else { return }
        NSRunningApplication(processIdentifier: instance.pid)?.activate()
        // Versions without the observer show their panel when opened again. At this copy's own path,
        // that could reach this copy instead.
        guard instance.applicationPath != Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        else { return }
        let opened = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: instance.applicationPath), configuration: NSWorkspace.OpenConfiguration()
        ) { _, _ in opened.signal() }
        _ = opened.wait(timeout: .now() + 5)
    }
}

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
                    deviceSync: appDelegate.deviceSync,
                    updateChannelSettings: appDelegate.updateChannelSettings,
                    updaterController: appDelegate.updateSettingsVisible
                        ? appDelegate.updaterController
                        : nil,
                    diagnostics: diagnosticSettings
                )
            }
#if DEBUG
            .background(BackgroundWindowPlacement())
#endif
            .environment(\.libraryAccounts, appDelegate.accounts)
            .environment(\.linkPreviews, appDelegate.linkPreviews)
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
    @Environment(\.linkPreviews) private var linkPreviews
    @ObservedObject var model: AppModel
    let shortcutSettings: ShortcutSettings
    let syncedContentSettings: SyncedContentSettingsModel
    let coordinator: AppCoordinator
    let deviceSync: DeviceLibrarySync?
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
                if let linkPreviews {
                    Section {
                        LinkPreviewSettingToggle(store: linkPreviews) { Text("Show link previews") }
                    } header: {
                        Text("Links")
                    } footer: {
                        LinkPreviewSettingNote()
                    }
                }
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
                            await deviceSync?.retry()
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
    let linkPreviews = LinkPreviewStore.live()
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
    let deviceSync: DeviceLibrarySync?
    private var cloudAccountObserver: NSObjectProtocol?
    private var cliRequestObserver: NSObjectProtocol?
    private var showRequestObserver: NSObjectProtocol?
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
            librarySync: model.librarySync,
            attachmentHandler: model.attachmentHandler,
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
            previewBackupImport: assembly.previewBackupImport,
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
                syncModeStore: assembly.syncModeStore,
                libraryUnavailable: assembly.libraryUnavailable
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
                libraryUnavailable: assembly.libraryUnavailable,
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
            libraryUnavailable: assembly.libraryUnavailable,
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
#if DEBUG
        if let displayID = BackgroundPanelLaunch.requestedDisplayID() {
            // The user's own shortcuts must not reach this copy, and permission prompts must not
            // open over their work.
            coordinator = AppCoordinator(
                model: model,
                shortcutSettings: shortcutSettings,
                makeHotKeyManager: { _ in InactiveHotKeyManager() },
                requestAccessibilityTrust: {},
                openAccessibilitySettings: {},
                applicationFocus: .neverMoving,
                floatingPanels: BackgroundPanelLaunch.floatingPanels(on: displayID)
            )
        } else {
            coordinator = AppCoordinator(model: model, shortcutSettings: shortcutSettings)
        }
#else
        coordinator = AppCoordinator(model: model, shortcutSettings: shortcutSettings)
#endif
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
        deviceSync = cloudServices.syncSession.map {
            DeviceLibrarySync(session: $0, settings: cloudServices.syncedContentSettings)
        }
        cloudLifecycleHooks = SnipSnapCloudLifecycleHooks { [deviceSync] in
            await deviceSync?.requestRemoteChanges()
            model.clipboardHistory.requestSync()
        }
        if let deviceSync {
            model.connectSync(deviceSync, attachmentHandler: cloudServices.attachmentHandler)
        }
        updaterController = SPUStandardUpdaterController(
            startingUpdater: updateChecksEnabled,
            updaterDelegate: updateChannelSettings,
            userDriverDelegate: nil
        )
        super.init()
        deviceSync?.connect(self)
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
            AppCoordinator.defaultApplicationFocus = .neverMoving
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
        .environment(\.linkPreviews, linkPreviews)
        .environmentObject(shortcutSettings)
        let hostingView = PanelFileDropHostingView(
            rootView: rootView,
            controller: fileDropController,
            dragSessionController: dragSessionController
        )
        let hostingController = NSViewController()
        hostingController.view = hostingView
#if DEBUG
        let backgroundDisplayID = BackgroundPanelLaunch.requestedDisplayID()
        let frameAutosaveName = backgroundDisplayID == nil ? AppWindowDefaults.frameAutosaveName : nil
#else
        let frameAutosaveName: NSWindow.FrameAutosaveName? = AppWindowDefaults.frameAutosaveName
#endif
        let panel = SnipSnapPanel.make(
            contentViewController: hostingController,
            frameAutosaveName: frameAutosaveName
        )
#if DEBUG
        // Before start(), which can show the panel. Without the display, quit instead of opening
        // where someone is working.
        if let displayID = backgroundDisplayID {
            guard let frame = BackgroundPanelLaunch.panelFrame(size: panel.frame.size, displayID: displayID) else {
                NSApp.terminate(nil)
                return
            }
            panel.setFrame(frame, display: false)
        }
#endif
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
                    try await deviceModel.replaceLibraryIfReadable(
                        try await cloudSyncSession.unreadActiveLibrary()
                    )
                    syncedContentSettings.showActiveSync()
                } else {
                    try await deviceModel.reloadIfReadable()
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
                if !isFlushingBeforeTermination { coordinator.libraries.presentReadinessFailure(error) }
            }
        }
        deviceSync?.startApplyingAutomaticResults()
        cloudAccountObserver = NotificationCenter.default.addObserver(
            forName: SnipSnapCloudNotifications.accountChanged,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.deviceSync?.sync()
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
        showRequestObserver = SnipSnapLauncher.observeRequestsToShow { [weak self] in
            self?.coordinator.reopenPanel()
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
        if !panel.restoredSavedFrame && frameAutosaveName != nil {
            panel.center()
        }
        mainPanel = panel
#if DEBUG
        if backgroundDisplayID != nil {
            panel.orderFrontRegardless()
        } else if ProcessInfo.processInfo.environment["SNIP_SNAP_SHOW_PANEL_ON_LAUNCH"] == "1" {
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
            if !isFlushingBeforeTermination { coordinator.libraries.presentReadinessFailure(error) }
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

    /// A Dock click, or opening the app while it's running.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        coordinator.reopenPanel()
        return false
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
        deviceSync?.stopApplyingAutomaticResults()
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

extension SnipSnapApplicationDelegate: DeviceLibrarySyncHost {
    func reloadLibraryContents(duringSync: Bool) async { await deviceModel.reload() }

    func adoptActiveLibrary() async throws {
        guard !isFlushingBeforeTermination else { throw CancellationError() }
        try await coordinator.libraries.refreshDevice(using: cliLifecycle)
    }

    func prepareForSyncStop() async {
        await deviceModel.suspendCLIActiveScope(in: cliRequests)
        await deviceModel.clipboardHistory.resetCloudAccount()
    }

    func syncClipboard(at moment: DeviceLibrarySyncMoment) async {
        switch moment {
        case .requestedSyncEnded(succeeded: true): await deviceModel.clipboardHistory.syncNow()
        case .requestedSyncEnded(succeeded: false): break
        case .automaticSyncSettled: deviceModel.clipboardHistory.requestSync()
        }
    }

    func automaticSyncStopCouldNotAdoptLibrary(_ error: any Error) {
        guard !(error is CancellationError), !isFlushingBeforeTermination else { return }
        coordinator.libraries.presentReadinessFailure(error)
    }
}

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
