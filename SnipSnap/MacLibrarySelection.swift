import Combine
import Foundation
import SnipSnapCloud
import SnipSnapCore
import SnipSnapPersistence

/// The device library couldn't be read. Its own error says so, unless a more specific one is shown.
struct DeviceLibraryReadFailure: AppDiagnosticErrorCodeProviding {
    let underlying: any Error
    var appDiagnosticCode: String { diagnosticErrorCode(underlying) }
}

/// One panel and one set of app-wide commands follow the selected library.
/// Native iCloud work and the clipboard always belong to the device model.
@MainActor
final class MacLibrarySelection: ObservableObject {
    let device: AppModel
    @Published private(set) var model: AppModel
    private var additional: [UUID: AppModel] = [:]
    private var scopeChanged: @MainActor () -> Void = {}
    private var needsDeviceReconciliation = true

    init(device: AppModel) {
        self.device = device
        model = device
    }

    func panelSyncTarget(
        for displayed: AppModel, selected: LibraryAccount?, deviceSettings: SyncedContentSettingsModel?
    ) -> (model: AppModel, settings: SyncedContentSettingsModel?) {
        guard displayed.restingFocusTarget != .clipboard, let selected else { return (device, deviceSettings) }
        return (displayed, selected.settings)
    }

    func connect(
        _ accounts: LibraryAccounts,
        canSwitch: @escaping @MainActor () -> Bool,
        didSwitch: @escaping @MainActor () -> Void = {},
        scopeChanged: @escaping @MainActor () -> Void
    ) {
        self.scopeChanged = scopeChanged
        accounts.canSwitch = { [weak self] in
            self?.model.canLeaveLibrary == true && canSwitch()
        }
        accounts.canSignOut = { [weak self] id in
            guard let model = self?.additional[id] else { return true }
            // Text is flushed on switch. An attachment draft needs its live store.
            return model.canLeaveLibrary && model.composerDrafts.draftListIDs().allSatisfy {
                model.composerDraft(for: $0).attachments.isEmpty
            }
        }
        accounts.didSelect = { [weak self] account in
            guard let self else { return }
            select(account)
            didSwitch()
            scopeChanged()
        }
        accounts.didSignOut = { [weak self] id in self?.additional[id] = nil }
        if let selected = accounts.selected { select(selected) }
    }

    private func select(_ account: LibraryAccount?) {
        let next = account.map(model(for:)) ?? device
        guard next !== model else { return }
        model.flushComposerDrafts()
        model.exitSearch()
        model.clipboardFilter = ""
        model.selection = []
        if let toast = model.toast {
            model.closeSnackbar(toast)
            model.dismissToast(toast)
        }
        model.clearPendingUndoToast()
        next.setAppearance(model.appearance)
        next.clipboardViewOptions = model.clipboardViewOptions
        model = next
    }

    private func model(for account: LibraryAccount) -> AppModel {
        if let existing = additional[account.id] { return existing }
        let assembly = account.assembly
        let catalog = account.shareImports.map { ShareListCatalogPublisher(imports: $0) }
        let library = AppModel(
            library: assembly.library,
            defaults: account.defaults,
            appearanceDefaults: device.appearanceDefaults,
            clipboardHistory: device.clipboardHistory,
            additionalAccountID: account.id,
            recoveryScope: account.recoveryScope,
            librarySync: account.librarySync,
            attachmentHandler: account.attachmentHandler,
            previewBackupImport: assembly.previewBackupImport,
            publishShareDestinations: catalog.map { publisher in
                { lists in publisher.enqueue(lists) }
            }
        )
        library.cliDialogIsPresented = device.cliDialogIsPresented
        account.onReload = { [weak self, weak library] active in
            guard let library else { return }
            if let active {
                await library.replaceLibrary(active.library, recoveryScope: active.recoveryScope)
                if self?.model === library { self?.scopeChanged() }
            } else {
                await library.reload()
            }
        }
        account.onDownload = { [weak library] in await library?.reload() }
        additional[account.id] = library
        return library
    }

    /// Undo ends when the app quits, so other running copies can clean up its files.
    func forgetDeletions() async {
        for model in [device] + additional.values { await model.session.forgetDeletion() }
    }

    // Readiness also runs on account switches. Only a native lifecycle event
    // should replace the device session and invalidate its undo and selection.
    func refreshDevice(using lifecycle: SnipCLIAppLifecycle) async throws {
        needsDeviceReconciliation = true
        try await lifecycle.refresh()
    }

    func reconcileCLI(reloadDevice: () async throws -> Void) async throws -> String {
        if needsDeviceReconciliation {
            needsDeviceReconciliation = false
            do {
                try await reloadDevice()
            } catch {
                needsDeviceReconciliation = true
                device.presentLibraryFailure(error)
                throw error is CancellationError ? error : DeviceLibraryReadFailure(underlying: error)
            }
        }
        let selected = model
        await selected.waitForInitialLoad()
        return selected.cliScopeToken
    }

    func presentReadinessFailure(_ error: any Error) {
        let readFailure = error as? DeviceLibraryReadFailure
        if readFailure != nil, device.showsLibraryFailure { return }
        // A model shows one error at a time, so its own library or recovery error stays.
        guard readFailure == nil, !model.showsRecoveryFailure, model !== device || !device.showsLibraryFailure else {
            device.diagnostics.record(.failure(
                operation: "cli.readiness", error: readFailure?.underlying ?? error, visibility: .background))
            return
        }
        model.presentError(error, operation: "cli.readiness")
    }
}
