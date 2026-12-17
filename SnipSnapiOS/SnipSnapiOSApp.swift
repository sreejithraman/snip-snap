import SnipSnapCloud
import SnipSnapCore
import SnipSnapPersistence
import SwiftUI
import UIKit


@main
@MainActor
struct SnipSnapiOSApp: App {
    @UIApplicationDelegateAdaptor(IOSRuntimeTraceDelegate.self) private var runtimeTraceDelegate
    @Environment(\.scenePhase) private var scenePhase
    private let sessions: IOSLibrarySessions
    private let uiTestAttachmentURLs: [URL]
    private let seedsCopyShareFixtures: Bool
    private let shareProcessToken: String?

    init() {
        AppRuntimeTrace.applicationState(
            .launching, protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
        )
        AppTypography.configureNavigationBar()
        let startup = Self.makeLibrary()
        uiTestAttachmentURLs = startup.uiTestAttachmentURLs
        seedsCopyShareFixtures = startup.seedsCopyShareFixtures
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        shareProcessToken = environment["SNIP_SNAP_UI_TEST_SHARE_EXTENSION_PROCESS"] == "1"
            ? environment["SNIP_SNAP_UI_TEST_SHARE_TOKEN"]
            : nil
#else
        shareProcessToken = nil
#endif
        let cloudServices: SnipSnapCloudAppServices
#if DEBUG
        if ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_SYNC_ENABLE"] == "1" {
            cloudServices = SnipSnapCloudAppAssembly.simulatedLocalOnlyServices(
                rootURL: startup.syncModeRootURL,
                attachmentCacheRootURL: startup.attachmentCacheRootURL,
                sourceLibrary: startup.sourceLibrary,
                syncModeStore: startup.syncModeStore
            )
        } else if ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_SYNC_SETTINGS"] == "1" {
            cloudServices = SnipSnapCloudAppAssembly.simulatedServices(
                rootURL: startup.syncModeRootURL,
                syncModeStore: startup.syncModeStore
            )
        } else {
            cloudServices = SnipSnapCloudAppAssembly.services(
                rootURL: startup.syncModeRootURL,
                attachmentCacheRootURL: startup.attachmentCacheRootURL,
                sourceLibrary: startup.sourceLibrary,
                syncModeStore: startup.syncModeStore,
                containerIdentifier: Bundle.main.object(
                    forInfoDictionaryKey: "SnipSnapCloudKitContainerIdentifier"
                ) as? String
            )
        }
#else
        cloudServices = SnipSnapCloudAppAssembly.services(
            rootURL: startup.syncModeRootURL,
            attachmentCacheRootURL: startup.attachmentCacheRootURL,
            sourceLibrary: startup.sourceLibrary,
            syncModeStore: startup.syncModeStore,
            containerIdentifier: Bundle.main.object(
                forInfoDictionaryKey: "SnipSnapCloudKitContainerIdentifier"
            ) as? String
        )
#endif
        let syncActionBridge = IOSCloudSyncActionBridge()
        let productionCloudSyncHandler = cloudServices.makeCloudSyncHandler(
            syncWhenPossible: { await syncActionBridge.syncWhenPossible() },
            retrySyncWhenPossible: { await syncActionBridge.retrySyncWhenPossible() },
            scheduleSyncAfterLocalChange: {
                await syncActionBridge.scheduleSyncAfterLocalChange()
            }
        )
        let device = IOSAppSession(
            library: startup.library,
            userActions: startup.userActions,
            userActionsFactory: startup.userActionsFactory,
            recoveryScope: startup.recoveryScope,
            shareImports: startup.shareImports,
            startupError: startup.error,
            syncedContentSettings: cloudServices.syncedContentSettings,
            cloudSyncSession: cloudServices.syncSession,
            cloudSyncHandler: productionCloudSyncHandler,
            clipboardRootURL: startup.clipboardRootURL,
            clipboardSyncRootURL: startup.syncModeRootURL,
            clipboardContainerIdentifier: Bundle.main.object(forInfoDictionaryKey: "SnipSnapCloudKitContainerIdentifier") as? String
        )
        syncActionBridge.session = device
        let accounts = LibraryAccounts(
            libraryRootURL: startup.libraryRootURL,
            attachmentCacheRootURL: startup.attachmentCacheRootURL,
            shareRootURL: startup.shareImports == nil ? nil : startup.clipboardRootURL
        )
        sessions = IOSLibrarySessions(device: device, accounts: accounts)
    }

    var body: some Scene {
        WindowGroup {
            IOSLibraryView(
                sessions: sessions,
                uiTestAttachmentURLs: uiTestAttachmentURLs,
                seedsCopyShareFixtures: seedsCopyShareFixtures,
                shareProcessToken: shareProcessToken
            )
            .environment(\.libraryAccounts, sessions.accounts)
            .appFont(.body)
            .preferredColorScheme(Self.uiTestColorScheme)
            .task {
                // A restored additional account still needs native sync and unfinished device saves.
                let device = sessions.device
                guard sessions.active !== device else { return }
                await device.launch {
                    Task.immediate { await device.composer.resumePendingSnips(model: device.model) }
                }
            }
            .task {
                for await _ in NotificationCenter.default.notifications(named: SnipSnapCloudNotifications.accountChanged) {
                    await sessions.device.syncWhenPossible()
                }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                sessions.accounts.foreground()
            } else {
                sessions.accounts.background()
            }
            let state: AppRuntimeTrace.State = switch phase {
            case .active: .active
            case .inactive: .inactive
            case .background: .background
            @unknown default: .unknown
            }
            AppRuntimeTrace.applicationState(
                state, protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
            )
        }
    }

    /// UI tests force dark mode in the app rather than changing the whole simulator's setting.
    private static var uiTestColorScheme: ColorScheme? {
#if DEBUG
        ProcessInfo.processInfo.environment["SNIP_SNAP_UI_TEST_APPEARANCE"] == "dark" ? .dark : nil
#else
        nil
#endif
    }

    private static let libraryUnavailableMessage = String(
        localized: "Snip Snap couldn’t open the local library. It left your saved data unchanged."
    )

    private static func makeLibrary() -> IOSLibraryStartup {
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if environment["SNIP_SNAP_UI_TEST_RECOVERY"] == "1" {
            let library = RecoveryUITestSnipLibrary()
            return IOSLibraryStartup(
                library: library,
                sourceLibrary: library,
                userActions: DirectSnipLibraryUserActions(library: library),
                userActionsFactory: { DirectSnipLibraryUserActions(library: $0) },
                shareImports: nil,
                error: nil,
                uiTestAttachmentURLs: [],
                seedsCopyShareFixtures: false,
                recoveryScope: SnipRecoveryScope("ui-test|account-a|generation-a"),
                syncModeStore: nil,
                syncModeRootURL: FileManager.default.temporaryDirectory.appendingPathComponent(
                    "SnipSnap-Recovery-UI-Test-SyncMode", isDirectory: true
                ),
                libraryRootURL: FileManager.default.temporaryDirectory,
                clipboardRootURL: FileManager.default.temporaryDirectory,
                attachmentCacheRootURL: nil
            )
        }
#endif
        let storeURL: URL
        let privateLibrary = SnipLibraryLocation.appContainer(applicationSupportURL: .applicationSupportDirectory)
        let libraryRootURL: URL
        let syncModeRootURL: URL
        let clipboardRootURL: URL
        let attachmentCacheRootURL: URL?
        let shareImports: ShareImportStore?
#if DEBUG
        var uiTestShareStoreUnavailable = false
#endif

#if DEBUG
        let uiTestSharedRootURL: URL?
        if environment["SNIP_SNAP_UI_TESTING"] == "1" {
            let storeName = environment["SNIP_SNAP_UI_TEST_STORE"] ?? UUID().uuidString
            uiTestSharedRootURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(storeName, isDirectory: true)
        } else {
            uiTestSharedRootURL = nil
        }
#else
        let uiTestSharedRootURL: URL? = nil
#endif
        if let sharedRootURL = uiTestSharedRootURL ?? SnipSnapAppGroupContainer.resolve()?.url {
            let appGroupLibrary = SnipLibraryLocation.appGroup(sharedRootURL)
            let library = uiTestSharedRootURL == nil
                ? privateLibrary.adopt(from: appGroupLibrary)
                : appGroupLibrary
            libraryRootURL = library.libraryRootURL
            storeURL = library.storeURL
            syncModeRootURL = library.syncModeRootURL
            clipboardRootURL = sharedRootURL
            attachmentCacheRootURL = SnipSnapAppGroupContainer.cloudAttachmentCacheRootURL(
                in: sharedRootURL
            )
            shareImports = ShareImportStore(sharedRootURL: sharedRootURL)
#if DEBUG
            if uiTestSharedRootURL == nil {
                uiTestShareStoreUnavailable = prepareShareProcessStoreControl(
                    sharedRootURL: sharedRootURL,
                    environment: environment
                )
            }
#endif
        } else {
            libraryRootURL = privateLibrary.libraryRootURL
            storeURL = SwiftDataSnipLibrary.defaultStoreURL()
            syncModeRootURL = storeURL.deletingLastPathComponent()
                .appendingPathComponent("SyncMode", isDirectory: true)
            clipboardRootURL = storeURL.deletingLastPathComponent()
            shareImports = nil
            attachmentCacheRootURL = nil
        }

        do {
#if DEBUG
            if uiTestShareStoreUnavailable {
                throw SnipLibraryError.storeUnavailable
            }
#endif
#if DEBUG
            let seedsCopyShareFixtures = environment["SNIP_SNAP_UI_TEST_COPY_SHARE"] == "1"
            let fixtureURLs: [URL]
            if environment["SNIP_SNAP_UI_TEST_LIMIT_ATTACHMENTS"] == "1" {
                fixtureURLs = makeUITestLimitAttachmentFiles(nextTo: storeURL)
            } else if environment["SNIP_SNAP_UI_TEST_ATTACHMENTS"] == "1"
                        || seedsCopyShareFixtures
            {
                fixtureURLs = makeUITestAttachmentFiles(nextTo: storeURL)
            } else {
                fixtureURLs = []
            }
            let initializeSyncModeStore = environment["SNIP_SNAP_UI_TEST_SYNC_SETTINGS"] == "1"
#else
            let seedsCopyShareFixtures = false
            let fixtureURLs: [URL] = []
            let initializeSyncModeStore = false
#endif
            let sourceLibrary = try SwiftDataSnipLibrary(storeURL: storeURL)
            let assembly = SnipLibraryAssembly(
                library: sourceLibrary,
                syncModeRootURL: syncModeRootURL,
                attachmentCacheRootURL: attachmentCacheRootURL,
                initializeSyncModeStore: initializeSyncModeStore
            )
            return IOSLibraryStartup(
                library: assembly.library,
                sourceLibrary: sourceLibrary,
                userActions: assembly.userActions,
                userActionsFactory: assembly.userActionsFactory,
                shareImports: shareImports,
                error: assembly.libraryUnavailable ? Self.libraryUnavailableMessage : nil,
                uiTestAttachmentURLs: fixtureURLs,
                seedsCopyShareFixtures: seedsCopyShareFixtures,
                recoveryScope: assembly.recoveryScope,
                syncModeStore: assembly.syncModeStore,
                syncModeRootURL: syncModeRootURL,
                libraryRootURL: libraryRootURL,
                clipboardRootURL: clipboardRootURL,
                attachmentCacheRootURL: attachmentCacheRootURL
            )
        } catch {
            let sourceLibrary = SwiftDataSnipLibrary.unavailable(storeURL: storeURL)
            let assembly = SnipLibraryAssembly(
                library: sourceLibrary,
                syncModeRootURL: syncModeRootURL,
                attachmentCacheRootURL: attachmentCacheRootURL
            )
            return IOSLibraryStartup(
                library: assembly.library,
                sourceLibrary: sourceLibrary,
                userActions: assembly.userActions,
                userActionsFactory: assembly.userActionsFactory,
                shareImports: shareImports,
                error: Self.libraryUnavailableMessage,
                uiTestAttachmentURLs: [],
                seedsCopyShareFixtures: false,
                recoveryScope: assembly.recoveryScope,
                syncModeStore: assembly.syncModeStore,
                syncModeRootURL: syncModeRootURL,
                libraryRootURL: libraryRootURL,
                clipboardRootURL: clipboardRootURL,
                attachmentCacheRootURL: attachmentCacheRootURL
            )
        }
    }

#if DEBUG
    private static func prepareShareProcessStoreControl(
        sharedRootURL: URL,
        environment: [String: String]
    ) -> Bool {
        guard environment["SNIP_SNAP_UI_TEST_SHARE_EXTENSION_PROCESS"] == "1" else {
            return false
        }
        let markerURL = sharedRootURL.appendingPathComponent(
            "ShareProcessMainStoreUnavailable",
            isDirectory: false
        )
        if environment["SNIP_SNAP_UI_TEST_SHARE_STORE_REPAIR"] == "1" {
            try? FileManager.default.removeItem(at: markerURL)
        } else if environment["SNIP_SNAP_UI_TEST_SHARE_STORE_UNAVAILABLE"] == "1" {
            try? Data("unavailable".utf8).write(to: markerURL, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: markerURL)
        }
        return FileManager.default.fileExists(atPath: markerURL.path)
    }
#endif

#if DEBUG
    private static func makeUITestAttachmentFiles(nextTo storeURL: URL) -> [URL] {
        let directory = storeURL.deletingLastPathComponent()
            .appendingPathComponent("UITestFixtures", isDirectory: true)
        let imageURL = directory.appendingPathComponent("sample.png", isDirectory: false)
        let textURL = directory.appendingPathComponent("notes.txt", isDirectory: false)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let png = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 160))
                .pngData { context in
                    UIColor(red: 0.08, green: 0.55, blue: 0.62, alpha: 1).setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 240, height: 160))
                    UIColor(red: 1, green: 0.68, blue: 0.35, alpha: 1).setFill()
                    context.cgContext.fillEllipse(in: CGRect(x: 75, y: 35, width: 90, height: 90))
                }
            try png.write(to: imageURL, options: .atomic)
            try Data("A local file attachment".utf8).write(to: textURL, options: .atomic)
            return [imageURL, textURL]
        } catch {
            return []
        }
    }

    private static func makeUITestLimitAttachmentFiles(nextTo storeURL: URL) -> [URL] {
        let directory = storeURL.deletingLastPathComponent()
            .appendingPathComponent("UITestLimitFixtures", isDirectory: true)
        let first = directory.appendingPathComponent("over-limit-a.bin", isDirectory: false)
        let second = directory.appendingPathComponent("over-limit-b.bin", isDirectory: false)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            for (url, extraByteCount) in [(first, 1), (second, 2)] {
                _ = FileManager.default.createFile(atPath: url.path, contents: nil)
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(
                    atOffset: UInt64(
                        SnipSnapCloudAttachmentLimits.maximumFileBytes + Int64(extraByteCount)
                    )
                )
                try handle.close()
            }
            return [first, second]
        } catch {
            return []
        }
    }
#endif
}



@MainActor
final class IOSRuntimeTraceDelegate: NSObject, UIApplicationDelegate {
    func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
        AppRuntimeTrace.protectedDataWillBecomeUnavailable(
            currentlyAvailable: application.isProtectedDataAvailable
        )
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        AppRuntimeTrace.protectedDataAvailability(application.isProtectedDataAvailable)
    }
}
