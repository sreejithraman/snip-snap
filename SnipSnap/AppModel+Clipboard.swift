import AppKit
import Foundation
import SnipSnapCore

extension AppToast {
    static func deletedClipboardEntries(count: Int) -> Self {
        Self(
            systemImage: "trash",
            message: count == 1
                ? String(localized: "Clipboard entry deleted")
                : String(localized: "\(count) clipboard entries deleted"),
            action: .undoDelete,
            duration: .seconds(6)
        )
    }

    static func merged(count: Int, entries: Bool) -> Self {
        Self(
            systemImage: "arrow.triangle.merge",
            message: entries
                ? String(localized: "Merged \(count) entries")
                : String(localized: "Merged \(count) snips")
        )
    }
}

@MainActor
extension AppModel {
    /// Joins text entries by new lines into a new entry at the top. The originals stay.
    func mergeClipboardEntries(_ entries: [ClipboardEntry]) -> ClipboardEntry? {
        guard let text = ClipboardEntry.joinedText(entries),
              let merged = clipboardHistory.addMergedText(text) else { return nil }
        showSnackbarUnlessActionable(.merged(count: entries.count, entries: true))
        return merged
    }

    /// Adds entries to a list as snips, in the order given: from Add to List or a drop on its tab.
    func saveClipboardEntries(_ entries: [ClipboardEntry], to listID: UUID) async {
        for entry in entries { _ = await saveClipboardEntry(entry, to: listID) }
    }

    /// Deletes without asking and offers Undo for a few seconds, as deleting snips does.
    /// As in a list, the entry being edited stays.
    func deleteClipboardEntries(_ ids: [UUID]) {
        let ids = ids.filter { $0 != editingClipboardEntryID }
        guard let deletion = clipboardHistory.deleteForUndo(ids: ids) else { return }
        let toast = AppToast.deletedClipboardEntries(count: deletion.entries.count)
        // Only the latest deletion can be undone; a new one replaces it.
        clipboardUndo = (toast.id, deletion)
        // Nothing offers a snip deletion's Undo once its toast is replaced.
        if let replaced = self.toast, replaced.action == .undoDelete { dismissToast(replaced) }
        showSnackbar(toast)
    }

    /// Restores the deleted entries if the toast is this deletion's.
    func undoClipboardDeletion(_ toast: AppToast) async -> Bool {
        guard let pending = clipboardUndo, pending.toastID == toast.id else { return false }
        clipboardUndo = nil
        closeSnackbar(toast)
        await clipboardHistory.restore(pending.deletion)
        return true
    }

    @discardableResult
    func copySelection() -> Bool {
        copySnipsAndMarkDone(selectedSnips)
    }

    @discardableResult
    func copySnipsAndMarkDone(_ snips: [Snip]) -> Bool {
        guard !snips.isEmpty else { return false }
        runLibraryTask { _ = await self.copySnipsAndMarkDoneNow(snips) }
        return true
    }

    @discardableResult
    func copySnipsAndMarkDoneNow(
        _ snips: [Snip],
        to pasteboard: NSPasteboard = .app
    ) async -> Bool {
        let current = currentSnips(for: snips)
        let versions = copiedSnipVersions(current)
        return await copyBeforeCommandLock(
            current,
            to: pasteboard,
            requiresMutation: !versions.isEmpty
        ) {
            await setDoneWithoutCopyUnlocked(
                true,
                ids: Set(versions.keys),
                versions: versions,
                copyToast: .copied(count: current.count)
            )
        }
    }

    private func currentSnips(for requested: [Snip]) -> [Snip] {
        let currentByID = Dictionary(uniqueKeysWithValues: snips.map { ($0.id, $0) })
        return requested.compactMap { currentByID[$0.id] }
    }

    func copiedSnipVersions(_ snips: [Snip]) -> [UUID: Date] {
        Dictionary(uniqueKeysWithValues: snips.lazy.filter {
            !$0.isPinned && !$0.isDone
        }.map { ($0.id, $0.updatedAt) })
    }

    func copyBeforeCommandLock(
        _ snips: [Snip],
        to pasteboard: NSPasteboard,
        requiresMutation: Bool = true,
        mutation: @MainActor @Sendable () async -> Bool
    ) async -> Bool {
        guard !snips.isEmpty else { return false }
        let (token, task) = startClipboardWrite(snips, feedback: .silent, to: pasteboard)
        let copied = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard copied else { return false }
        guard requiresMutation else {
            if clipboardWrites.isCurrent(token) { snackbarAndErrors.showUnlessActionable(.copied(count: snips.count)) }
            return true
        }
        return await withCommandLock {
            guard clipboardWrites.isCurrent(token) else { return true }
            let failureID = latestFailure?.id
            let markedDone = await mutation()
            if latestFailure?.id == failureID { snackbarAndErrors.showUnlessActionable(.copied(count: snips.count)) }
            return markedDone
        }
    }

    @discardableResult
    func placeOnClipboard(
        _ placement: ClipboardPlacement,
        feedback: ClipboardPlacementFeedback = .notify,
        to pasteboard: NSPasteboard = .app
    ) -> Bool {
        switch placement {
        case .snips(let snips):
            guard !snips.isEmpty else { return false }
            _ = startClipboardWrite(
                snips,
                feedback: feedback,
                to: pasteboard
            )
            return true
        case .clipboardEntry(let entry):
            return placeClipboardEntry(entry, feedback: feedback)
        }
    }

    @discardableResult
    func placeOnClipboardNow(
        _ placement: ClipboardPlacement,
        feedback: ClipboardPlacementFeedback = .notify,
        to pasteboard: NSPasteboard = .app
    ) async -> Bool {
        switch placement {
        case .snips(let snips):
            guard !snips.isEmpty else { return false }
            let task = startClipboardWrite(
                snips,
                feedback: feedback,
                to: pasteboard
            ).task
            return await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        case .clipboardEntry(let entry):
            return placeClipboardEntry(entry, feedback: feedback)
        }
    }

    @discardableResult
    func placeClipboardEntry(
        _ entry: ClipboardEntry,
        feedback: ClipboardPlacementFeedback = .notify
    ) -> Bool {
        writeClipboardEntry(entry, feedback: feedback, asPlainText: false) != nil
    }

    func writeClipboardEntry(
        _ entry: ClipboardEntry,
        feedback: ClipboardPlacementFeedback,
        asPlainText: Bool,
        origin: ClipboardWriteOrigin = .history,
        ifChangeCountIs expected: Int? = nil
    ) -> Int? {
        clipboardWrites.supersede()
        let failureID = latestFailure?.id
        guard let changeCount = clipboardHistory.restoreWithChangeCount(
            entry, asPlainText: asPlainText, origin: origin, ifChangeCountIs: expected
        ) else {
            // The floating Next controls report their own failure without taking focus.
            if expected != nil { return nil }
            presentError(
                String(localized: "Couldn’t set the clipboard. Try again."),
                operation: "clipboard.write", diagnosticCode: "pasteboard.writeFailed"
            )
            return nil
        }
        dismissCopyFailure(matching: failureID)
        if feedback == .notify {
            clipboardCopyPulse = ClipboardCopyPulse(entryID: entry.id)
        }
        return changeCount
    }

    private func startClipboardWrite(
        _ snips: [Snip],
        feedback: ClipboardPlacementFeedback,
        to pasteboard: NSPasteboard
    ) -> (token: ClipboardWriteSequence.Token, task: Task<Bool, Never>) {
        let changeCount = pasteboard.changeCount
        return clipboardWrites.begin { token in
            let write = SnipClipboardWrite(
                token: token,
                pasteboard: pasteboard,
                expectedChangeCount: changeCount
            )
            let failureID = latestFailure?.id
            return Task {
                defer { clipboardWrites.finish(token) }
                let copied = await placeSnipsOnClipboard(snips, with: write)
                guard copied, !Task.isCancelled, clipboardWrites.isCurrent(token) else { return copied }
                dismissCopyFailure(matching: failureID)
                if feedback == .notify { snackbarAndErrors.showUnlessActionable(.copied(count: snips.count)) }
                return copied
            }
        }
    }

    private func placeSnipsOnClipboard(
        _ snips: [Snip],
        with write: SnipClipboardWrite
    ) async -> Bool {
        let pasteboard = write.pasteboard
        guard !snips.isEmpty else { return false }
        let attachments = attachmentPreparation.unique(snips.flatMap(\.attachments))
        let prepared: [UUID: URL]
        do {
            prepared = try await prepareAttachments(attachments, for: .copy)
        } catch is CancellationError {
            return false
        } catch {
            if shouldPresentClipboardError(for: write) {
                presentError(error, operation: "attachment.prepare")
            }
            return false
        }
        let export: SnipPasteboardExport
        do {
            let text = SnipFormatter.formatForClipboard(snips: snips)
            guard clipboardWrites.isCurrent(write.token),
                  write.leavesPasteboardUnchanged else { return false }
            export = try await preparePasteboardExport(
                text,
                attachments.compactMap { prepared[$0.id] }
            )
        } catch is CancellationError {
            return false
        } catch {
            if shouldPresentClipboardError(for: write) {
                presentError(error, operation: "clipboard.export")
            }
            return false
        }
        guard !Task.isCancelled,
              clipboardWrites.isCurrent(write.token),
              write.leavesPasteboardUnchanged else { return false }
        let objects = export.pasteboardWriters()
        let writeChangeCount = pasteboard.clearContents()
        let copied = pasteboard.writeObjects(objects)
        if additionalAccountID != nil {
            // Even a partially written pasteboard must stay out of device history.
            clipboardHistory.ignoreCopy(on: pasteboard, changeCount: writeChangeCount)
        }
        if copied {
            export.retainStagedResources(
                untilPasteboardChanges: pasteboard,
                from: writeChangeCount
            )
            if additionalAccountID == nil { clipboardHistory.captureNow(from: pasteboard) }
        } else {
            presentError(
                String(localized: "Couldn’t copy that content. Try again."),
                operation: "clipboard.write", diagnosticCode: "pasteboard.writeFailed"
            )
        }
        return copied
    }

    private func shouldPresentClipboardError(for write: SnipClipboardWrite) -> Bool {
        !Task.isCancelled
            && clipboardWrites.isCurrent(write.token)
            && write.leavesPasteboardUnchanged
    }

    func waitForPendingClipboardWrite() async {
        _ = await clipboardWrites.pendingTask?.value
    }
}
