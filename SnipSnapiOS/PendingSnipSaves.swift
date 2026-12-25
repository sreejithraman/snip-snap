import Foundation
import Observation
import SnipSnapCore
import Synchronization

/// A snip the composer handed off before the library saved it. Its list shows it, but it can't be
/// edited, moved, or synced until it saves.
struct PendingSnip: Identifiable, Equatable {
    enum Phase: Equatable {
        /// Paste and Save is still reading the clipboard.
        case pasting
        case saving
        case failed
    }

    let requestID: UUID
    var listID: UUID
    var content: String
    var attachments: [URL]
    /// When Send or Paste and Save was tapped. The saved snip keeps it, however late it saves.
    let createdAt: Date
    var phase: Phase
    /// The share of its attachments' bytes the library has copied, or nil before the copy starts and for a
    /// snip without attachments.
    var progress: Double?

    var id: UUID { requestID }
}

/// A row among a list's Not Done snips. A pending snip's row, and its saved snip's row, share the request ID,
/// so the saved snip replaces the pending row in place.
enum OpenSnipRow: Identifiable {
    case snip(Snip, id: UUID)
    case pending(PendingSnip)

    var id: UUID {
        switch self {
        case .snip(_, let id): id
        case .pending(let pending): pending.requestID
        }
    }

    /// Puts each pending snip where its saved snip will go: by date among the open, unpinned snips, or above
    /// them in a manually sorted list. `snips` is already in `sortMode`'s order.
    static func rows(
        _ snips: [Snip], pending: [PendingSnip], handedOff: Set<UUID>, sortMode: SnipSortMode
    ) -> [OpenSnipRow] {
        var rows = snips.map { OpenSnipRow.snip($0, id: handedOff.contains($0.requestID) ? $0.requestID : $0.id) }
        // Bottom row first, so an insertion never shifts the index of a later one.
        let oldestFirst = pending.sorted { $0.createdAt < $1.createdAt }
        for pending in sortMode == .oldestFirst ? oldestFirst.reversed() : oldestFirst {
            let index = snips.firstIndex { snip in
                guard !snip.isPinned else { return false }
                return switch sortMode {
                case .chronological: snip.isDone || snip.createdAt < pending.createdAt
                case .oldestFirst: snip.isDone || snip.createdAt > pending.createdAt
                case .manual: true
                }
            } ?? snips.count
            rows.insert(.pending(pending), at: index)
        }
        return rows
    }
}

/// Counts what the library's copy reports on its own thread, for the main actor to read.
private final class CopiedBytes: Sendable {
    private let count = Mutex<Int64>(0)

    var value: Int64 { count.withLock { $0 } }

    func add(_ bytes: Int64) {
        count.withLock { $0 += bytes }
    }
}

/// Keeps each handed-off snip's text and attachments in its own folder until the library saves the snip
/// under the same request ID. A quit mid-save leaves the folder, and the next launch saves it; the library
/// saves a request ID once, so a quit after it saved adds no copy.
@MainActor
@Observable
final class PendingSnipSaves {
    private struct Record: Codable {
        let requestID: UUID
        let listID: UUID
        let content: String
        /// Paths inside the snip's folder.
        let attachments: [String]
        let createdAt: Date
    }

    private static let recordName = "record.json"

    private(set) var snips: [PendingSnip] = []
    /// Snips saved in this session. Their rows keep their pending row's identity, so each replaces its
    /// pending row in place.
    private(set) var savedRequestIDs: Set<UUID> = []
    @ObservationIgnored let directory: URL
    @ObservationIgnored private var hasResumed = false

    init(directory: URL) {
        self.directory = directory
    }

    static var defaultDirectory: URL {
        let root = URL.applicationSupportDirectory.appending(path: "SnipSnapPendingSnips", directoryHint: .isDirectory)
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if environment["SNIP_SNAP_UI_TESTING"] == "1", let storeName = environment["SNIP_SNAP_UI_TEST_STORE"] {
            return root.appending(path: "ui-test-\(storeName)", directoryHint: .isDirectory)
        }
#endif
        return root.appending(path: "library", directoryHint: .isDirectory)
    }

    /// A second Paste and Save during a read would save the same clipboard again.
    var isPasting: Bool { snips.contains { $0.phase == .pasting } }

    /// Request IDs whose rows use the request ID as their identity: pending snips, and those saved this session.
    var handedOffRequestIDs: Set<UUID> {
        savedRequestIDs.union(snips.map(\.requestID))
    }

    /// The pending snips `listID` shows. A snip whose list is gone shows in Inbox, where it saves, and one
    /// the library already has shows as its saved row instead.
    func snips(in listID: UUID, model: IOSAppModel) -> [PendingSnip] {
        guard !snips.isEmpty else { return [] }
        let listIDs = Set(model.lists.map(\.id))
        let saved = Set(model.snips.map(\.requestID))
        return snips.filter { snip in
            !saved.contains(snip.requestID)
                && (listIDs.contains(snip.listID) ? snip.listID : SnipList.inboxID) == listID
        }
    }

    /// Moves the draft's staged attachments into the new snip's folder, so a large file is never copied twice.
    func add(content: String, attachments: [URL], to listID: UUID) throws -> UUID {
        let snip = PendingSnip(
            requestID: UUID(), listID: listID, content: content, attachments: [], createdAt: Date(), phase: .saving
        )
        snips.append(try persisted(snip, moving: attachments))
        return snip.requestID
    }

    /// Shows a row from the tap; `finishPaste` fills it in once the clipboard is read.
    func beginPaste(to listID: UUID) -> UUID {
        let snip = PendingSnip(
            requestID: UUID(), listID: listID, content: "", attachments: [], createdAt: Date(), phase: .pasting
        )
        snips.append(snip)
        return snip.requestID
    }

    func finishPaste(_ requestID: UUID, content: String, attachments: [URL]) throws {
        guard let index = index(of: requestID) else { return }
        var snip = snips[index]
        snip.content = content
        snip.phase = .saving
        snips[index] = try persisted(snip, moving: attachments)
    }

    func cancelPaste(_ requestID: UUID) {
        snips.removeAll { $0.requestID == requestID && $0.phase == .pasting }
    }

    func save(_ requestID: UUID, using model: IOSAppModel) async {
        guard let snip = snips.first(where: { $0.requestID == requestID && $0.phase == .saving }) else { return }
        let total = snip.attachments.reduce(Int64(0)) { sum, url in
            sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        let copied = CopiedBytes()
        // Reads the copy's count about ten times a second while the library saves. The row spins until bytes
        // arrive, since a send queued behind another waits before its copy starts.
        let meter = total > 0 ? Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                let value = copied.value
                guard value > 0 else { continue }
                self?.show((min(Double(value) / Double(total), 1) * 100).rounded(.down) / 100, for: requestID)
            }
        } : nil
        let saved = await AttachmentCopyProgress.$report.withValue({ copied.add($0) }) {
            await model.createSnip(
                content: snip.content,
                in: snip.listID,
                attachmentURLs: snip.attachments,
                selectCreatedSnip: false,
                requestID: requestID,
                createdAt: snip.createdAt
            )
        }
        meter?.cancel()
        guard let index = index(of: requestID) else { return }
        if saved {
            snips.remove(at: index)
            savedRequestIDs.insert(requestID)
            try? FileManager.default.removeItem(at: folder(for: requestID))
        } else {
            snips[index].phase = .failed
            snips[index].progress = nil
        }
    }

    /// Whole percents, so the list redraws only when the ring moves.
    private func show(_ progress: Double, for requestID: UUID) {
        guard let index = index(of: requestID), snips[index].phase == .saving,
              snips[index].progress != progress else { return }
        snips[index].progress = progress
    }

    /// A snip whose list is gone saves to Inbox, where it shows.
    func retry(_ requestID: UUID, using model: IOSAppModel) async {
        guard let index = index(of: requestID), snips[index].phase == .failed else { return }
        snips[index].phase = .saving
        await moveToInboxIfListIsGone([snips[index]], using: model)
        await save(requestID, using: model)
    }

    /// Moves a failed snip's attachments into `stagingDirectory` and returns its text, their new places, and the
    /// names of those whose files are gone, or nil once it's no longer failed. Its folder stays until `discard`,
    /// once a draft holds them.
    func takeBack(
        _ requestID: UUID, into stagingDirectory: URL
    ) throws -> (content: String, attachments: [URL], missing: [String])? {
        guard let snip = snips.first(where: { $0.requestID == requestID && $0.phase == .failed }) else { return nil }
        // An attachment whose file is gone fails every retry, so the rest comes back without it.
        let attachments = snip.attachments.filter { FileManager.default.fileExists(atPath: $0.path) }
        let destinations = attachments.map { url in
            stagingDirectory
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
                .appending(path: url.lastPathComponent, directoryHint: .notDirectory)
        }
        try Self.move(attachments, to: destinations)
        // A second tap before the list redraws finds nothing to take back.
        snips.removeAll { $0.requestID == requestID }
        let missing = snip.attachments.filter { !attachments.contains($0) }.map(\.lastPathComponent)
        return (snip.content, destinations, missing)
    }

    func discard(_ requestID: UUID) {
        snips.removeAll { $0.requestID == requestID }
        try? FileManager.default.removeItem(at: folder(for: requestID))
    }

    /// Saves the snips an earlier launch handed off. One the library already has only loses its folder,
    /// and one whose list is gone saves to Inbox.
    func resume(using model: IOSAppModel) async {
        guard !hasResumed else { return }
        hasResumed = true
        let saved = Set(model.snips.map(\.requestID))
        // A snip sent before the library finished loading is already saving.
        let current = Set(snips.map(\.requestID))
        var resumed: [PendingSnip] = []
        for snip in storedSnips() where !current.contains(snip.requestID) {
            if saved.contains(snip.requestID) {
                try? FileManager.default.removeItem(at: folder(for: snip.requestID))
            } else {
                resumed.append(snip)
            }
        }
        snips.insert(contentsOf: resumed, at: 0)
        await moveToInboxIfListIsGone(resumed, using: model)
        for snip in resumed {
            await save(snip.requestID, using: model)
        }
    }

    /// The model shows only Inbox when the library can't be read, so this checks with the library first.
    private func moveToInboxIfListIsGone(_ pending: [PendingSnip], using model: IOSAppModel) async {
        let shown = Set(model.lists.map(\.id))
        guard pending.contains(where: { !shown.contains($0.listID) }),
              let saved = await model.savedListIDs() else { return }
        for snip in pending where !saved.contains(snip.listID) {
            if let index = index(of: snip.requestID) { snips[index].listID = SnipList.inboxID }
        }
    }

    private func index(of requestID: UUID) -> Int? {
        snips.firstIndex { $0.requestID == requestID }
    }

    private func folder(for requestID: UUID) -> URL {
        directory.appending(path: requestID.uuidString, directoryHint: .isDirectory)
    }

    /// Writes the record last, so a folder without one never held a handed-off snip. On a failed handoff whose files
    /// can't all move back, they stay in the folder until launch clears recordless folders.
    private func persisted(_ snip: PendingSnip, moving attachments: [URL]) throws -> PendingSnip {
        let folder = folder(for: snip.requestID)
        let paths = attachments.indices.map { "\($0)/\(attachments[$0].lastPathComponent)" }
        let destinations = paths.map { folder.appending(path: $0, directoryHint: .notDirectory) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.move(attachments, to: destinations)
        do {
            let record = Record(
                requestID: snip.requestID, listID: snip.listID, content: snip.content,
                attachments: paths, createdAt: snip.createdAt
            )
            try JSONEncoder().encode(record).write(to: folder.appending(path: Self.recordName), options: .atomic)
        } catch {
            try? Self.move(destinations, to: attachments)
            throw error
        }
        var persisted = snip
        persisted.attachments = destinations
        return persisted
    }

    /// A folder without a record is from a failed handoff or a quit mid-handoff, either of which left the draft's
    /// text in the composer.
    /// A record that can't be read yet, as before the first unlock, waits for a later launch.
    private func storedSnips() -> [PendingSnip] {
        let fileManager = FileManager.default
        let folders = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var stored: [PendingSnip] = []
        for folder in folders {
            let recordURL = folder.appending(path: Self.recordName)
            guard fileManager.fileExists(atPath: recordURL.path) else {
                try? fileManager.removeItem(at: folder)
                continue
            }
            guard let data = try? Data(contentsOf: recordURL),
                  let record = try? JSONDecoder().decode(Record.self, from: data) else { continue }
            stored.append(PendingSnip(
                requestID: record.requestID,
                listID: record.listID,
                content: record.content,
                attachments: record.attachments.map { folder.appending(path: $0, directoryHint: .notDirectory) },
                createdAt: record.createdAt,
                phase: .saving
            ))
        }
        return stored.sorted { $0.createdAt < $1.createdAt }
    }

    /// Moves every file or none: a failed move puts the earlier ones back.
    private static func move(_ sources: [URL], to destinations: [URL]) throws {
        let fileManager = FileManager.default
        for index in sources.indices {
            do {
                try fileManager.createDirectory(
                    at: destinations[index].deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try fileManager.moveItem(at: sources[index], to: destinations[index])
            } catch {
                for moved in 0..<index {
                    try? fileManager.moveItem(at: destinations[moved], to: sources[moved])
                }
                throw error
            }
        }
    }
}
