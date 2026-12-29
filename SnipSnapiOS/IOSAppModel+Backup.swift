import Foundation
import SnipSnapCore
import SnipSnapPersistence

@MainActor
extension IOSAppModel {
    func backupImportSelectionFailed(_ error: any Error) -> String? {
        let nsError = error as NSError
        guard !(error is CancellationError),
              nsError.domain != NSCocoaErrorDomain || nsError.code != NSUserCancelledError else { return nil }
        diagnostics.record(.failure(operation: "backup.import_select", error: error, visibility: .user))
        return error.localizedDescription
    }

    func createBackup(at destination: URL) async throws {
        haptics.invalidatePendingFeedback()
        let archive = try await session.withExclusiveAccess { session in
            try await session.archive()
        }
        try await JSONSnipArchiveTransfer.write(archive, to: destination) { @MainActor [self] attachment in
            guard let url = await prepareAttachment(
                attachment.id,
                for: .export,
                fallbackLocalURL: archive.attachmentURLs[attachment.id],
                showsFailureAlert: false
            ) else {
                try Task.checkCancellation()
                throw SnipLibraryError.attachmentCopyFailed
            }
            return url
        }
    }

    func previewBackupImport(from url: URL) async throws {
        haptics.invalidatePendingFeedback()
        cancelBackupImport()
        let operation = backupImport.beginPreview()
        do {
            let preview = try await session.withExclusiveAccess { _ in
                try Task.checkCancellation()
                return try await stageBackupImport(from: url)
            }
            guard !Task.isCancelled, backupImport.present(preview, for: operation) else {
                await discardBackupImport(preview.id)
                throw CancellationError()
            }
        } catch {
            backupImport.failPreview(operation)
            if !(error is CancellationError) {
                diagnostics.record(.failure(operation: "backup.import_preview", error: error, visibility: .user))
            }
            throw error
        }
    }

    func confirmBackupImport() async throws {
        haptics.invalidatePendingFeedback()
        guard let preview = backupImport.beginConfirmation(keepingPreviewVisible: false) else { return }
        do {
            let imported = try await session.withExclusiveAccess { _ in
                try Task.checkCancellation()
                return try await applyBackupImport(preview.id, sortedBy: .chronological)
            }
            presentImportedBackup(imported)
            scheduleCloudSync()
        } catch {
            await discardBackupImport(preview.id)
            if !(error is CancellationError) {
                diagnostics.record(.failure(operation: "backup.import_apply", error: error, visibility: .user))
                await load()
            }
            throw error
        }
    }
}
