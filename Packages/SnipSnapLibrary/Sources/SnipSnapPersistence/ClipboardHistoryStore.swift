import Foundation
import SnipSnapCore

/// One version of the history file. Every save replaces the file, and a rewrite in place moves its
/// change time, which no process can set back.
package struct ClipboardHistoryRevision: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let size: off_t
    private let modified: [Int]
    private let changed: [Int]

    /// Nil when the file is missing or unreadable.
    fileprivate init?(fileAt url: URL) {
        var status = stat()
        guard stat(url.path, &status) == 0 else { return nil }
        device = status.st_dev
        inode = status.st_ino
        size = status.st_size
        modified = [status.st_mtimespec.tv_sec, status.st_mtimespec.tv_nsec]
        changed = [status.st_ctimespec.tv_sec, status.st_ctimespec.tv_nsec]
    }
}

public actor ClipboardHistoryStore {
    private static let setAsidePrefix = "clipboard-quarantine-"
    public nonisolated let url: URL
    public nonisolated let files: ClipboardFileStore
    /// How many times this store read and decoded the history file.
    package private(set) var loadCount = 0
    package var revision: ClipboardHistoryRevision? { ClipboardHistoryRevision(fileAt: url) }

    public init(url: URL, fileStore: ClipboardFileStore? = nil) {
        self.url = url
        files = fileStore ?? ClipboardFileStore(rootURL: url.deletingLastPathComponent().appendingPathComponent("ClipboardFiles", isDirectory: true))
    }

    public func load() throws -> ClipboardHistoryState {
        guard FileManager.default.fileExists(atPath: url.path) else { return ClipboardHistoryState() }
        loadCount += 1
        return try Self.decodeHistory(Data(contentsOf: url))
    }

    /// The history with the revision it was read from, or no revision if the file changed meanwhile.
    package func loadWithRevision() throws -> (ClipboardHistoryState, ClipboardHistoryRevision?) {
        let before = revision
        let state = try load()
        return (state, before == revision ? before : nil)
    }

    /// Reads only the object format every tagged build since v0.5.0-beta.50 writes. Anything else,
    /// such as the bare-array history of earlier builds, throws, and no write replaces it.
    private static func decodeHistory(_ data: Data) throws -> ClipboardHistoryState {
        try JSONDecoder().decode(ClipboardHistoryState.self, from: data)
    }

    /// Copies the history beside itself, then empties it, in one step, so no other store write
    /// lands between the copy and the empty save.
    public func setAside() throws {
        if FileManager.default.fileExists(atPath: url.path) {
            let copy = url.deletingLastPathComponent()
                .appendingPathComponent("\(Self.setAsidePrefix)\(UUID().uuidString).json")
            try FileManager.default.copyItem(at: url, to: copy)
        }
        try save(ClipboardHistoryState())
    }

    public func save(_ state: ClipboardHistoryState) throws {
        let previous = try? load()
        if previous == state { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        try encoder.encode(state).write(to: url, options: .atomic)
        if let previous { pruneRemovedFiles(previous: previous, current: state) }
    }

    private func pruneRemovedFiles(previous: ClipboardHistoryState, current: ClipboardHistoryState) {
        // Only remove files known to the previous committed history. Active imports
        // and failed saves must not lose bytes, and quarantine keeps its files.
        var retained = Set(current.entries.flatMap(\.ownedFiles).map(\.relativePath))
        let droppedFiles = previous.entries.flatMap(\.ownedFiles).filter { !retained.contains($0.relativePath) }
        guard !droppedFiles.isEmpty else { return }

        let directory = url.deletingLastPathComponent()
        guard let backups = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for backup in backups where backup.lastPathComponent.hasPrefix(Self.setAsidePrefix) {
            guard let data = try? Data(contentsOf: backup) else { return }
            if let state = try? Self.decodeHistory(data) {
                retained.formUnion(state.entries.flatMap(\.ownedFiles).map(\.relativePath))
                continue
            }
            // An undecodable copy keeps every file whose path appears in its text.
            for path in droppedFiles.map(\.relativePath)
            where !retained.contains(path) && Self.text(data, mentions: path) {
                retained.insert(path)
            }
        }
        for file in droppedFiles where !retained.contains(file.relativePath) {
            guard let target = try? files.url(for: file) else { continue }
            try? FileManager.default.removeItem(at: target)
            let parent = target.deletingLastPathComponent()
            if parent != files.rootURL, (try? FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty) == true {
                try? FileManager.default.removeItem(at: parent)
            }
        }
    }

    private static func text(_ data: Data, mentions path: String) -> Bool {
        var forms = [Data(path.utf8)]
        if let quoted = try? JSONEncoder().encode(path) { forms.append(quoted.dropFirst().dropLast()) }
        return forms.contains { !$0.isEmpty && data.range(of: $0) != nil }
    }

    @discardableResult public func merge(_ remote: ClipboardHistoryState) throws -> ClipboardHistoryState {
        var local = try load(); local.merge(remote); try save(local); return local
    }

    @discardableResult public func insert(_ entry: ClipboardEntry) throws -> ClipboardHistoryState {
        var state = try load(); state.insert(entry); try save(state); return state
    }

    /// Revalidate the payload and save the edit in one actor turn.
    public func editText(of original: ClipboardEntry, to text: String) throws -> ClipboardHistoryState {
        var state = try load()
        try state.editText(of: original, to: text)
        try save(state)
        return state
    }

    @discardableResult public func delete(id: UUID, at date: Date = Date()) throws -> ClipboardHistoryState {
        var state = try load(); state.delete(id: id, at: date); try save(state); return state
    }

    @discardableResult public func clearUnpinned(at date: Date = Date()) throws -> ClipboardHistoryState {
        var state = try load(); state.clearUnpinned(at: date); try save(state); return state
    }

    @discardableResult public func togglePinned(id: UUID, at date: Date = Date()) throws -> ClipboardHistoryState {
        let state = try load()
        guard let entry = state.entries.first(where: { $0.id == id }) else { return state }
        return try setPinned(!entry.isPinned, id: id, at: date)
    }

    @discardableResult public func setPinned(_ pinned: Bool, id: UUID, at date: Date = Date()) throws -> ClipboardHistoryState {
        var state = try load()
        guard var entry = state.entries.first(where: { $0.id == id }) else { return state }
        if pinned && !entry.fileURLs.isEmpty {
            entry = try files.preserveFiles(of: entry)
        }
        entry.pinnedAt = pinned ? (entry.pinnedAt ?? date) : nil; entry.modifiedAt = date
        state.replace(entry); try save(state); return state
    }
}
