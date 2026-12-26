import Darwin
import Foundation
import SnipSnapCore

/// Reads and writes the history file and the content files beside it (ADR 0033). Replacing the
/// history file commits a save. Everything it names is on disk before then, and nothing a committed
/// or set-aside history names is removed.
final class ClipboardHistoryFiles {
    struct Snapshot {
        var state: ClipboardHistoryState
        /// Nil if a file changed while it was read.
        var revision: ClipboardHistoryRevision?
        /// The folder with the named files, or nil for a whole history in one file.
        var folder: String?
        var contentNames: [UUID: String] = [:]
        var olderRemovals: (name: String, removals: ClipboardRemovals)?
        /// Every file the index on disk names, even for entries that loading dropped or merged.
        var fileNames: Set<String> = []
    }

    static let setAsidePrefix = "clipboard-quarantine-"
    /// Removals the index holds before they move to a file of their own. Each save rewrites them.
    private static let recentRemovalLimit = 500

    private let url: URL
    private let contentURL: URL
    private let ownedFiles: ClipboardFileStore
    private let onStep: (ClipboardHistoryStep) throws -> Void
    /// The history as last read or written, which stands while its revision does.
    private var latest: Snapshot?
    private var setAsides: [String: (version: ClipboardFileVersion, names: Set<String>)] = [:]
    private var removedLeftovers = false
    private(set) var loadCount = 0
    private(set) var traffic = ClipboardHistoryTraffic()

    init(url: URL, ownedFiles: ClipboardFileStore, onStep: @escaping (ClipboardHistoryStep) throws -> Void) {
        self.url = url
        self.ownedFiles = ownedFiles
        self.onStep = onStep
        contentURL = url.deletingLastPathComponent().appendingPathComponent(
            url.deletingPathExtension().lastPathComponent + "-content", isDirectory: true
        )
    }

    // MARK: Reading

    /// The stored history, or nil when there is none. It reads only files that changed since the
    /// last call. Another process can replace the history and remove files while this reads them,
    /// so it starts over when that happens, and in the end waits for the writers if asked to. The
    /// only writer must not ask.
    func current(waitingForWriters: Bool = false) throws -> Snapshot? {
        for attempt in 1... {
            if attempt == 3, waitingForWriters { return try whileOnlyWriter { try current() } }
            guard let version = try ClipboardFileVersion(of: url) else { latest = nil; return nil }
            if let latest, let revision = latest.revision, revision.index == version,
               try revision.content.allSatisfy({ try ClipboardFileVersion(of: location(of: $0.key, in: latest.folder)) == $0.value }) {
                return latest
            }
            do {
                loadCount += 1
                let snapshot = try read(url)
                guard snapshot.revision != nil || attempt == 3 else { continue }
                latest = snapshot
                return snapshot
            } catch where attempt < 3 && (try? ClipboardFileVersion(of: url)) != version {}
        }
        return nil
    }

    private func read(_ source: URL) throws -> Snapshot {
        let version = try ClipboardFileVersion(of: source)
        let index: ClipboardHistoryIndex
        switch try JSONDecoder().decode(ClipboardStoredHistory.self, from: contents(of: source)) {
        case .whole(let state):
            return try Snapshot(state: state, revision: revision(version, of: source))
        case .index(let stored):
            index = stored
        }
        try onStep(.indexRead)

        let known = unchangedContent(in: index.folder)
        var versions: [String: ClipboardFileVersion] = [:]
        var isStable = true
        func part<Value: Decodable>(_ name: String, known: Value?) throws -> Value {
            let file = location(of: name, in: index.folder)
            let before = try ClipboardFileVersion(of: file)
            if let known, let before, before == latest?.revision?.content[name] {
                versions[name] = before
                return known
            }
            let value: Value = try decodeContent(named: name, from: file)
            if let before, try before == ClipboardFileVersion(of: file) { versions[name] = before } else { isStable = false }
            return value
        }

        var stored: [UUID: (name: String, content: ClipboardStoredContent)] = [:]
        let entries = try index.history.map { item in
            let content = try part(item.content, known: known[item.content])
            var entry = item.details
            entry.items = content.items
            entry.plainText = content.plainText
            stored[entry.id] = (item.content, content)
            return entry
        }
        var olderRemovals: (name: String, removals: ClipboardRemovals)?
        if let name = index.olderRemovals {
            olderRemovals = (name, try part(name, known: latest?.olderRemovals.flatMap { $0.name == name ? $0.removals : nil }))
        }
        let removals = (olderRemovals?.removals ?? ClipboardRemovals()).applying(index.recentRemovals)
        let state = ClipboardHistoryState(
            entries: entries, tombstones: removals.tombstones,
            retentionTombstones: removals.retentionTombstones, unpinnedThrough: removals.unpinnedThrough
        )
        // Loading can drop or merge entries, so keep a name only for content that is still the same.
        let names = state.entries.compactMap { entry in
            stored[entry.id].flatMap { $0.content.matches(entry) ? (entry.id, $0.name) : nil }
        }
        return try Snapshot(state: state, revision: isStable ? revision(version, of: source, content: versions) : nil,
                            folder: index.folder, contentNames: Dictionary(uniqueKeysWithValues: names), olderRemovals: olderRemovals,
                            fileNames: index.fileNames)
    }

    private func revision(_ version: ClipboardFileVersion?, of source: URL,
                          content: [String: ClipboardFileVersion] = [:]) throws -> ClipboardHistoryRevision? {
        guard let version, try version == ClipboardFileVersion(of: source) else { return nil }
        return ClipboardHistoryRevision(index: version, content: content)
    }

    private func unchangedContent(in folder: String) -> [String: ClipboardStoredContent] {
        guard let latest, latest.folder == folder else { return [:] }
        return Dictionary(latest.state.entries.compactMap { entry in
            latest.contentNames[entry.id].map { ($0, ClipboardStoredContent(entry)) }
        }, uniquingKeysWith: { first, _ in first })
    }

    /// A missing or damaged file makes the whole history unreadable, so a part of it never passes
    /// for all of it.
    private func decodeContent<Value: Decodable>(named name: String, from file: URL) throws -> Value {
        func unreadable(_ reason: String, _ error: (any Error)? = nil) -> DecodingError {
            .dataCorrupted(.init(codingPath: [], debugDescription: reason, underlyingError: error))
        }
        let data: Data
        do { data = try contents(of: file) } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            throw unreadable("A clipboard content file is missing", error)
        }
        guard ClipboardFileName.content(for: data) == name else { throw unreadable("A clipboard content file is damaged") }
        return try PropertyListDecoder().decode(Value.self, from: data)
    }

    private func contents(of file: URL) throws -> Data {
        let data = try Data(contentsOf: file)
        traffic.filesRead += 1
        traffic.bytesRead += data.count
        return data
    }

    private func location(of name: String, in folder: String?) -> URL {
        guard let folder else { return contentURL.appendingPathComponent(name) }
        return url.deletingLastPathComponent().appendingPathComponent(folder, isDirectory: true).appendingPathComponent(name)
    }

    // MARK: Writing

    #if !os(macOS)
    private static let writers = NSLock()
    #endif

    /// Runs `body` while no other store writes. Two copies of the Mac app can share a history. On
    /// iOS only one app process writes it, and a file lock in the App Group can end the app (ADR 0031).
    func whileOnlyWriter<Value>(_ body: () throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(at: contentURL, withIntermediateDirectories: true)
        #if os(macOS)
        let lock = try SnipStoreFileLock(url: contentURL.appendingPathComponent(ClipboardFileName.lock))
        defer { withExtendedLifetime(lock) {} }
        #else
        Self.writers.lock()
        defer { Self.writers.unlock() }
        #endif
        return try body()
    }

    var hasHistory: Bool { get throws { try ClipboardFileVersion(of: url) != nil } }

    /// Whether anything was stored here in separate files. A history that never was gets no folder or lock.
    var hasContentFolder: Bool { FileManager.default.fileExists(atPath: contentURL.path) }

    /// Replaces `previous`, which must be what is stored now, or nil if there is no history or an
    /// unreadable one that was copied aside. Call it as the only writer.
    func commit(_ state: ClipboardHistoryState, over previous: Snapshot?) throws {
        let version = try ClipboardFileVersion(of: url)
        let stored = previous?.state ?? (version == nil ? ClipboardHistoryState() : nil)
        guard stored != state else { return }
        let names = try write(state, over: previous, version: version)
        guard flushFolder(url.deletingLastPathComponent()) else { return }
        // Only files the previous history owned go, so an import that isn't saved yet stays.
        let owned = Set(state.entries.flatMap(\.ownedFiles).map(\.relativePath))
        let dropped = previous?.state.entries.flatMap(\.ownedFiles).filter { !owned.contains($0.relativePath) } ?? []
        removeUnused(droppedFiles: dropped, keeping: names)
    }

    /// Returns the names of the files the new index names.
    private func write(_ state: ClipboardHistoryState, over previous: Snapshot?, version: ClipboardFileVersion?) throws -> Set<String> {
        let folder = contentURL.lastPathComponent
        let reusable = previous?.folder == folder ? previous : nil
        let mode = version?.mode
        var versions: [String: ClipboardFileVersion] = [:]
        var added: [URL] = []
        var isCommitted = false
        defer { if !isCommitted { for file in added { try? FileManager.default.removeItem(at: file) } } }

        /// Whether the file is still there to name.
        func keep(_ name: String) throws -> Bool {
            versions[name] = try reusable?.revision?.content[name] ?? ClipboardFileVersion(of: location(of: name, in: folder))
            return versions[name] != nil
        }
        func store(_ value: some Encodable) throws -> String {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(value)
            let name = ClipboardFileName.content(for: data)
            guard versions[name] == nil else { return name }
            if let reusable, reusable.fileNames.contains(name), try keep(name) { return name }
            let staged = contentURL.appendingPathComponent(ClipboardFileName.staged())
            added.append(staged)
            try writeDurably(data, to: staged, mode: mode)
            let file = location(of: name, in: folder)
            // One that exists already can belong to a set-aside history.
            if try ClipboardFileVersion(of: file) == nil { added.append(file) }
            try rename(staged, to: file)
            versions[name] = try ClipboardFileVersion(of: file)
            try onStep(.contentWritten)
            return name
        }

        let stored = Dictionary(reusable?.state.entries.map { ($0.id, $0) } ?? [], uniquingKeysWith: { first, _ in first })
        var names: [UUID: String] = [:]
        let history = try state.entries.map { entry in
            let content = ClipboardStoredContent(entry)
            let name: String
            if let kept = reusable?.contentNames[entry.id], let old = stored[entry.id], content.matches(old), try keep(kept) {
                name = kept
            } else {
                name = try store(content)
            }
            names[entry.id] = name
            var details = entry
            details.items = []
            details.plainText = ""
            return ClipboardHistoryIndex.Entry(details: details, content: name)
        }

        let removals = ClipboardRemovals(state)
        var olderRemovals = reusable?.olderRemovals
        var recentRemovals = removals.changes(since: olderRemovals?.removals ?? ClipboardRemovals())
        if let recent = recentRemovals, recent.count <= Self.recentRemovalLimit, try olderRemovals.map({ try keep($0.name) }) ?? true {
            // The older file still stands.
        } else if removals.count <= Self.recentRemovalLimit {
            olderRemovals = nil
            recentRemovals = removals
        } else {
            olderRemovals = (try store(removals), removals)
            recentRemovals = nil
        }
        if !added.isEmpty, !flushFolder(contentURL) { throw POSIXError(.EIO) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let index = try encoder.encode(ClipboardHistoryIndex(
            folder: folder, history: history, recentRemovals: recentRemovals ?? ClipboardRemovals(),
            olderRemovals: olderRemovals?.name
        ))
        let staged = contentURL.appendingPathComponent(ClipboardFileName.staged())
        added.append(staged)
        try writeDurably(index, to: staged, mode: mode)
        try onStep(.indexStaged)
        if let previous, previous.folder == nil {
            let copy = try read(staged)
            guard copy.state == state, copy.contentNames == names else { throw CocoaError(.fileWriteUnknown) }
        }
        let stagedVersion = try ClipboardFileVersion(of: staged)
        // An older build doesn't take the lock. This notices a file it wrote since the read, but not
        // one it writes later.
        guard try ClipboardFileVersion(of: url) == previous?.revision?.index ?? version else { throw POSIXError(.EAGAIN) }
        try rename(staged, to: url)
        isCommitted = true
        try? onStep(.indexReplaced)

        var snapshot = Snapshot(state: state, folder: folder, contentNames: names, olderRemovals: olderRemovals)
        snapshot.fileNames = Set(names.values).union(olderRemovals.map { [$0.name] } ?? [])
        if let version = try? ClipboardFileVersion(of: url), let stagedVersion, version.isSameFile(as: stagedVersion),
           versions.count == snapshot.fileNames.count {
            snapshot.revision = ClipboardHistoryRevision(index: version, content: versions)
        }
        latest = snapshot
        return snapshot.fileNames
    }

    private func writeDurably(_ data: Data, to file: URL, mode: mode_t?) throws {
        let descriptor = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode ?? 0o666)
        guard descriptor >= 0 else { throw Self.posixError() }
        defer { close(descriptor) }
        // The mask can clear bits that the history file has.
        if let mode, fchmod(descriptor, mode) != 0 { throw Self.posixError() }
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress! + written, bytes.count - written)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Self.posixError() }
                written += count
            }
        }
        guard flush(descriptor) else { throw Self.posixError() }
        traffic.filesWritten += 1
        traffic.bytesWritten += data.count
    }

    private func rename(_ source: URL, to destination: URL) throws {
        guard Darwin.rename(source.path, destination.path) == 0 else { throw Self.posixError() }
    }

    private func flushFolder(_ folder: URL) -> Bool {
        let descriptor = open(folder.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flush(descriptor)
    }

    /// Keeps later writes behind these, so a power failure can't save an index without the content
    /// it names. A plain `fsync` leaves that order to the drive, so it is no substitute.
    private func flush(_ descriptor: Int32) -> Bool {
        traffic.flushes += 1
        guard (try? onStep(.flushing)) != nil else { return false }
        return fcntl(descriptor, F_BARRIERFSYNC) == 0 || fcntl(descriptor, F_FULLFSYNC) == 0
    }

    static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    // MARK: Setting aside

    /// Copies the history file beside itself. The copy keeps every file it names.
    func copyAside() throws {
        guard try ClipboardFileVersion(of: url) != nil else { return }
        let copy = url.deletingLastPathComponent().appendingPathComponent("\(Self.setAsidePrefix)\(UUID().uuidString).json")
        try FileManager.default.copyItem(at: url, to: copy)
        let descriptor = open(copy.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.posixError() }
        defer { close(descriptor) }
        guard flush(descriptor), flushFolder(copy.deletingLastPathComponent()) else { throw Self.posixError() }
    }

    /// Makes sure a power failure can't bring back the history that was replaced.
    func flushHistory() throws {
        guard flushFolder(url.deletingLastPathComponent()) else { throw Self.posixError() }
    }

    // MARK: Removing

    /// Removes what a save cut short by a crash left in the content folder. It runs before anything
    /// else uses the store, until it succeeds once.
    func removeLeftovers() {
        guard !removedLeftovers, hasContentFolder else { return }
        try? whileOnlyWriter {
            guard let current = try current() else { return }
            // The crash can have come before the save's own flush.
            try flushHistory()
            removedLeftovers = removeUnused(keeping: current.folder == contentURL.lastPathComponent ? current.fileNames : [])
        }
    }

    /// Removes `droppedFiles` and every content file outside `names`, except those a set-aside
    /// history needs. Call it as the only writer, or a save in progress loses its files. Returns
    /// whether it removed all the content files it should.
    @discardableResult
    private func removeUnused(droppedFiles: [ClipboardOwnedFile] = [], keeping names: Set<String>) -> Bool {
        guard let content = try? FileManager.default.contentsOfDirectory(atPath: contentURL.path) else { return false }
        let unused = content.filter {
            ClipboardFileName.isStaged($0) || (ClipboardFileName.isContent($0) && !names.contains($0))
        }
        if unused.isEmpty, droppedFiles.isEmpty { return true }
        guard let needed = namesNeededBySetAsides(among: Set(unused + droppedFiles.map(\.relativePath))) else { return false }

        var removedAll = true
        for name in unused where !needed.contains(name) {
            do { try FileManager.default.removeItem(at: contentURL.appendingPathComponent(name)) } catch { removedAll = false }
            try? onStep(.unusedFileRemoved)
        }
        for file in droppedFiles where !needed.contains(file.relativePath) {
            guard let target = try? ownedFiles.url(for: file) else { continue }
            try? FileManager.default.removeItem(at: target)
            let parent = target.deletingLastPathComponent()
            if parent != ownedFiles.rootURL, (try? FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty) == true {
                try? FileManager.default.removeItem(at: parent)
            }
        }
        return removedAll
    }

    /// Nil when a set-aside history can't be read, since it could need any of them.
    private func namesNeededBySetAsides(among names: Set<String>) -> Set<String>? {
        let folder = url.deletingLastPathComponent()
        guard let siblings = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        var needed: Set<String> = []
        for sibling in siblings where sibling.hasPrefix(Self.setAsidePrefix) {
            let copy = folder.appendingPathComponent(sibling)
            let version = try? ClipboardFileVersion(of: copy)
            if let known = setAsides[sibling], known.version == version {
                needed.formUnion(known.names)
                continue
            }
            guard let version, let data = try? contents(of: copy) else { return nil }
            if let references = try? JSONDecoder().decode(ClipboardSetAsideReferences.self, from: data) {
                setAsides[sibling] = (version, references.names)
                needed.formUnion(references.names)
            } else {
                // An undecodable copy keeps every file whose name appears in its text.
                needed.formUnion(names.filter { !needed.contains($0) && Self.text(data, mentions: $0) })
            }
        }
        return needed
    }

    private static func text(_ data: Data, mentions name: String) -> Bool {
        var forms = [Data(name.utf8)]
        if let quoted = try? JSONEncoder().encode(name) { forms.append(quoted.dropFirst().dropLast()) }
        return forms.contains { !$0.isEmpty && data.range(of: $0) != nil }
    }
}
