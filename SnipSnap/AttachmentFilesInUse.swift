import AppKit
import SnipSnapCore

/// Stored attachment files that something besides a snip still points at, so attachment cleanup
/// keeps them. A later cleanup removes them once nothing here does.
@MainActor
final class AttachmentFilesInUse {
    private let drafts: ComposerDraftStore
    private let history: ClipboardHistory
    var filesInInlineEdit: () -> [URL] = { [] }

    init(drafts: ComposerDraftStore, history: ClipboardHistory) {
        self.drafts = drafts
        self.history = history
    }

    /// Nil when that's unknown: clipboard history can't be read, or the clipboard offers a file.
    /// The file isn't looked up, since asking another app for its data can stall.
    func attachmentIDs() async -> Set<UUID>? {
        await history.waitForInitialLoad()
        guard history.hasReadStoredHistory,
              let offered = history.pasteboard.pasteboardItems,
              !offered.contains(where: { $0.types.contains(.fileURL) }) else { return nil }
        let files = Array(drafts.attachmentURLs) + history.entries.flatMap(\.fileURLs) + filesInInlineEdit()
        // A stored file's folder is named for its attachment.
        return Set(files.compactMap { UUID(uuidString: $0.deletingLastPathComponent().lastPathComponent) })
    }
}
