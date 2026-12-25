import AppKit
import SnipSnapCore

/// Stored attachment files that something besides a snip still points at, so attachment cleanup
/// keeps them. A later cleanup removes them once nothing here does.
@MainActor
final class AttachmentFilesInUse {
    private struct Copy {
        let files: [URL]
        let pasteboard: NSPasteboard
        let changeCount: Int
    }

    private let drafts: ComposerDraftStore
    private let history: ClipboardHistory
    private var lastCopy: Copy?
    var filesInInlineEdit: () -> [URL] = { [] }

    init(drafts: ComposerDraftStore, history: ClipboardHistory) {
        self.drafts = drafts
        self.history = history
    }

    func recordCopy(of files: [URL], on pasteboard: NSPasteboard, changeCount: Int) {
        lastCopy = Copy(files: files, pasteboard: pasteboard, changeCount: changeCount)
    }

    func attachmentIDs() async -> Set<UUID> {
        await history.waitForInitialLoad()
        if let copy = lastCopy, copy.pasteboard.changeCount != copy.changeCount { lastCopy = nil }
        let files = Array(drafts.attachmentURLs) + history.entries.flatMap(\.fileURLs)
            + filesInInlineEdit() + (lastCopy?.files ?? [])
        // A stored file's folder is named for its attachment.
        return Set(files.compactMap { UUID(uuidString: $0.deletingLastPathComponent().lastPathComponent) })
    }
}
