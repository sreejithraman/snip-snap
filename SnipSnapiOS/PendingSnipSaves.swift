import Foundation
import Observation
import SnipSnapCore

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
    let createdAt: Date
    var phase: Phase

    var id: UUID { requestID }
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
        let listID = model.lists.contains(where: { $0.id == snip.listID }) ? snip.listID : SnipList.inboxID
        let saved = await model.createSnip(
            content: snip.content,
            in: listID,
            attachmentURLs: snip.attachments,
            selectCreatedSnip: false,
            requestID: requestID
        )
        guard let index = index(of: requestID) else { return }
        if saved {
            snips.remove(at: index)
            savedRequestIDs.insert(requestID)
            try? FileManager.default.removeItem(at: folder(for: requestID))
        } else {
            snips[index].phase = .failed
        }
    }

    func retry(_ requestID: UUID, using model: IOSAppModel) async {
        guard let index = index(of: requestID), snips[index].phase == .failed else { return }
        snips[index].phase = .saving
        await save(requestID, using: model)
    }

    /// Moves a failed snip's attachments into `stagingDirectory` and returns their new places. The snip
    /// stays until `discard`, once a draft holds them.
    func takeBack(_ snip: PendingSnip, into stagingDirectory: URL) throws -> [URL] {
        let destinations = snip.attachments.map { url in
            stagingDirectory
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
                .appending(path: url.lastPathComponent, directoryHint: .notDirectory)
        }
        try Self.move(snip.attachments, to: destinations)
        return destinations
    }

    func discard(_ requestID: UUID) {
        snips.removeAll { $0.requestID == requestID }
        try? FileManager.default.removeItem(at: folder(for: requestID))
    }

    /// Saves the snips an earlier launch handed off. One the library already has only loses its folder.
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
        for snip in resumed {
            await save(snip.requestID, using: model)
        }
    }

    private func index(of requestID: UUID) -> Int? {
        snips.firstIndex { $0.requestID == requestID }
    }

    private func folder(for requestID: UUID) -> URL {
        directory.appending(path: requestID.uuidString, directoryHint: .isDirectory)
    }

    /// Writes the record last, so a folder without one never held a handed-off snip.
    private func persisted(_ snip: PendingSnip, moving attachments: [URL]) throws -> PendingSnip {
        let folder = folder(for: snip.requestID)
        let paths = attachments.indices.map { "\($0)/\(attachments[$0].lastPathComponent)" }
        let destinations = paths.map { folder.appending(path: $0, directoryHint: .notDirectory) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try Self.move(attachments, to: destinations)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        do {
            let record = Record(
                requestID: snip.requestID, listID: snip.listID, content: snip.content,
                attachments: paths, createdAt: snip.createdAt
            )
            try JSONEncoder().encode(record).write(to: folder.appending(path: Self.recordName), options: .atomic)
        } catch {
            try? Self.move(destinations, to: attachments)
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        var persisted = snip
        persisted.attachments = destinations
        return persisted
    }

    /// A folder without a record is from a quit mid-handoff, which left the draft's text in the composer.
    private func storedSnips() -> [PendingSnip] {
        let fileManager = FileManager.default
        let folders = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var stored: [PendingSnip] = []
        for folder in folders {
            guard let data = try? Data(contentsOf: folder.appending(path: Self.recordName)),
                  let record = try? JSONDecoder().decode(Record.self, from: data) else {
                try? fileManager.removeItem(at: folder)
                continue
            }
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
