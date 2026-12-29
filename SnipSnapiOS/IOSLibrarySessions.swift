import Foundation
import Observation
import SnipSnapCloud
import SnipSnapCore

/// A library keeps its model, selected list, composer and share queue when it leaves the screen.
/// Only the device session owns native sync and clipboard history.
@MainActor
@Observable
final class IOSLibrarySessions {
    let accounts: LibraryAccounts
    let device: IOSAppSession
    private(set) var active: IOSAppSession
    @ObservationIgnored private var additional: [UUID: IOSAppSession] = [:]

    init(device: IOSAppSession, accounts: LibraryAccounts) {
        self.device = device
        self.accounts = accounts
        active = device
        device.model.rememberListSelection(!accounts.accounts.isEmpty, restoring: true)
        accounts.canSwitch = { [weak self] in self?.active.canLeaveLibrary == true }
        accounts.canSignOut = { [weak self] id in
            guard let session = self?.additional[id] else { return true }
            // Temporary attachments live only as long as this session. Text is flushed on switching.
            let drafts = session.composer.draftStore
            return session.canLeaveLibrary && !session.isImportingShares && drafts.draftListIDs().allSatisfy {
                drafts.draft(for: $0).attachments.isEmpty
            }
        }
        accounts.didSelect = { [weak self] account in
            guard let self else { return }
            device.model.rememberListSelection(true)
            active.leaveLibrary()
            active = account.map(session(for:)) ?? device
        }
        accounts.didSignOut = { [weak self] id in
            guard let self else { return }
            additional[id] = nil
            device.model.rememberListSelection(!self.accounts.accounts.isEmpty)
        }
        if let account = accounts.selected { active = session(for: account) }
    }

    private func session(for account: LibraryAccount) -> IOSAppSession {
        if let session = additional[account.id] { return session }
        let assembly = account.assembly
        let session = IOSAppSession(
            library: assembly.library,
            previewBackupImport: assembly.previewBackupImport,
            recoveryScope: account.recoveryScope,
            shareImports: account.shareImports,
            syncedContentSettings: account.settings,
            librarySync: account.librarySync,
            attachmentHandler: account.attachmentHandler,
            composer: CompactComposerStorage(
                defaults: account.defaults,
                pendingDirectory: account.rootURL.appending(path: "PendingSnips", directoryHint: .isDirectory)
            ),
            deviceSession: device,
            defaults: account.defaults
        )
        session.model.rememberListSelection(true, restoring: true)
        account.onReload = { [weak model = session.model, weak account] unread in
            guard let model else { return }
            if let unread {
                do {
                    try await model.replaceLibraryIfReadable(unread, sameAccount: true)
                } catch {
                    // Shows the error, and lets a later load recover.
                    await model.replaceLibrary(
                        unread.library, recoveryScope: account?.recoveryScope, sameAccount: true)
                }
            } else {
                await model.load()
            }
        }
        account.onDownload = { [weak model = session.model] in await model?.loadDuringSync() }
        additional[account.id] = session
        return session
    }
}

private extension IOSAppSession {
    var canLeaveLibrary: Bool {
        !model.holdsSnipEdit && model.editingListID == nil && !model.isCreatingList
            && !model.isPerformingGatheredAction && model.newListMoveRequest == nil
            && !model.hasPendingMutation && model.pendingImportPreview == nil
            && settingsBackupLifetime?.isBusy != true && !copyShare.isBusy
            && !composer.isStaging && !composer.isPresentingAttachment
            && !composer.pendingSnips.snips.contains { $0.phase != .failed }
    }

    func leaveLibrary() {
        composer.draftStore.flushText()
        model.yieldUnchangedSnipEdit()
        model.endSelectingSnips()
        model.selectedSnipID = nil
        model.isSearchPresented = false
        model.searchText = ""
        if let toast = model.toast {
            model.closeSnackbar(toast)
            model.dismissToast(toast)
        }
    }
}
