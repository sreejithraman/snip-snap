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

    /// Nil when clipboard history can't be read, so the files it uses are unknown.
    func attachmentIDs() async -> Set<UUID>? {
        await history.waitForInitialLoad()
        guard history.hasReadStoredHistory else { return nil }
        let offered = await Self.filesOffered(by: history.pasteboard.name)
        let files = offered + Array(drafts.attachmentURLs)
            + history.entries.flatMap(\.fileURLs) + filesInInlineEdit()
        // A stored file's folder is named for its attachment.
        return Set(files.compactMap { UUID(uuidString: $0.deletingLastPathComponent().lastPathComponent) })
    }

    /// Reads the clipboard itself, since a snip, history or a restored selection can put a file there.
    private nonisolated static func filesOffered(by name: NSPasteboard.Name) async -> [URL] {
        await Task.detached {
            let pasteboard = NSPasteboard(name: name)
            guard pasteboard.types?.contains(.fileURL) == true else { return [] }
            return (pasteboard.pasteboardItems ?? []).compactMap { item in
                item.string(forType: .fileURL).flatMap(URL.init(string:))
            }
        }.value
    }
}
