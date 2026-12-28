import AppKit
import SnipSnapCore

/// Stored attachment files that something besides a snip still points at, so attachment cleanup
/// keeps them. A later cleanup removes them once nothing here does.
@MainActor
final class AttachmentFilesInUse {
    private let drafts: ComposerDraftStore
    private let history: ClipboardHistory
    /// Files in an open inline edit or a deletion the user can still undo. Nil while a copy is being
    /// prepared, which may write any file.
    var filesHeldByModel: () -> [URL]? = { [] }

    init(drafts: ComposerDraftStore, history: ClipboardHistory) {
        self.drafts = drafts
        self.history = history
    }

    /// Nil when that's unknown: clipboard history can't be read, the clipboard offers a file, or its
    /// contents are about to change.
    /// The file isn't looked up, since asking another app for its data can stall.
    func attachmentIDs() async -> Set<UUID>? {
        guard let filesInHistory = await history.filesInUse(),
              let filesHeld = filesHeldByModel(),
              let offered = history.pasteboard.pasteboardItems,
              !offered.contains(where: { $0.types.contains(.fileURL) }) else { return nil }
        let files = Array(drafts.attachmentURLs) + filesInHistory + filesHeld
        // A stored file's folder is named for its attachment.
        return Set(files.compactMap { UUID(uuidString: $0.deletingLastPathComponent().lastPathComponent) })
    }
}
