import Foundation
import SnipSnapCore

public actor ClipboardHistoryStore {
    public nonisolated let url: URL
    public nonisolated let files: ClipboardFileStore
    private let storage: ClipboardHistoryFiles
    /// How many times this store read and decoded the history file.
    package var loadCount: Int { storage.loadCount }
    package var traffic: ClipboardHistoryTraffic { storage.traffic }
    /// Nil when there is no readable history.
    package var revision: ClipboardHistoryRevision? { (try? storage.current(waitingForWriters: true))?.revision }

    public init(url: URL, fileStore: ClipboardFileStore? = nil) {
        self.init(url: url, fileStore: fileStore, onStep: { _ in })
    }

    package init(url: URL, fileStore: ClipboardFileStore? = nil,
                 onStep: @escaping @Sendable (ClipboardHistoryStep) throws -> Void) {
        let files = fileStore ?? ClipboardFileStore(rootURL: url.deletingLastPathComponent().appendingPathComponent("ClipboardFiles", isDirectory: true))
        self.url = url
        self.files = files
        storage = ClipboardHistoryFiles(url: url, ownedFiles: files, onStep: onStep)
    }

    public func load() throws -> ClipboardHistoryState { try loadWithRevision().0 }

    /// The history with the revision it was read from, or no revision if a file changed meanwhile.
    package func loadWithRevision() throws -> (ClipboardHistoryState, ClipboardHistoryRevision?) {
        storage.removeLeftovers()
        let current = try storage.current(waitingForWriters: true)
        return (current?.state ?? ClipboardHistoryState(), current?.revision)
    }

    /// Copies the history beside itself, then empties it, in one step, so no other store write
    /// lands between the copy and the empty save.
    public func setAside() throws {
        guard try storage.hasHistory else { return }
        try storage.whileOnlyWriter {
            try storage.copyAside()
            // The copy has everything, so an unreadable history can go too.
            try storage.commit(ClipboardHistoryState(), over: try? storage.current())
            // The caller forgets the account next, so its history must not come back.
            try storage.flushHistory()
        }
    }

    /// Replaces the stored history. One that can't be read stays, and this throws.
    public func save(_ state: ClipboardHistoryState) throws {
        try storage.whileOnlyWriter { try storage.commit(state, over: storage.current()) }
    }

    /// Applies `change` to the stored history and saves it before another writer can.
    @discardableResult
    func update(_ change: (inout ClipboardHistoryState) throws -> Void) throws -> ClipboardHistoryState {
        storage.removeLeftovers()
        var tried: (from: ClipboardHistoryState, to: ClipboardHistoryState)?
        if !storage.hasContentFolder {
            // Taking the lock creates the folder, which a change to nothing shouldn't.
            let stored = try storage.current(waitingForWriters: true)?.state ?? ClipboardHistoryState()
            var state = stored
            try change(&state)
            if state == stored { return stored }
            tried = (stored, state)
        }
        return try storage.whileOnlyWriter {
            let previous = try storage.current()
            var state = previous?.state ?? ClipboardHistoryState()
            // Changing it once more could copy a pinned file twice.
            if let tried, tried.from == state { state = tried.to } else { try change(&state) }
            try storage.commit(state, over: previous)
            return state
        }
    }

    @discardableResult public func merge(_ remote: ClipboardHistoryState) throws -> ClipboardHistoryState {
        try update { $0.merge(remote) }
    }

    @discardableResult public func insert(_ entry: ClipboardEntry) throws -> ClipboardHistoryState {
        try update { $0.insert(entry) }
    }

    /// Revalidate the payload and save the edit in one actor turn.
    public func editText(of original: ClipboardEntry, to text: String) throws -> ClipboardHistoryState {
        try update { try $0.editText(of: original, to: text) }
    }

    @discardableResult public func delete(id: UUID, at date: Date = Date()) throws -> ClipboardHistoryState {
        try update { $0.delete(id: id, at: date) }
    }

    @discardableResult public func clearUnpinned(at date: Date = Date()) throws -> ClipboardHistoryState {
        try update { $0.clearUnpinned(at: date) }
    }

    @discardableResult public func togglePinned(id: UUID, at date: Date = Date()) throws -> ClipboardHistoryState {
        try setPinned(id: id, at: date) { !$0.isPinned }
    }

    @discardableResult public func setPinned(_ pinned: Bool, id: UUID, at date: Date = Date()) throws -> ClipboardHistoryState {
        try setPinned(id: id, at: date) { _ in pinned }
    }

    private func setPinned(id: UUID, at date: Date, _ isPinned: (ClipboardEntry) -> Bool) throws -> ClipboardHistoryState {
        try update { state in
            guard var entry = state.entries.first(where: { $0.id == id }) else { return }
            let pinned = isPinned(entry)
            if pinned && !entry.fileURLs.isEmpty {
                entry = try files.preserveFiles(of: entry)
            }
            entry.pinnedAt = pinned ? (entry.pinnedAt ?? date) : nil; entry.modifiedAt = date
            state.replace(entry)
        }
    }
}
