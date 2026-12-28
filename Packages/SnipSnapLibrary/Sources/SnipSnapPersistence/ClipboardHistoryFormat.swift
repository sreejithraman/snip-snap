import CryptoKit
import Darwin
import Foundation
import SnipSnapCore

/// What the history file holds: each entry's details, and the names of the files that hold the
/// rest. A named file never changes, so a save writes only what is new and then replaces this.
struct ClipboardHistoryIndex: Codable {
    static let currentFormat = 2

    struct Entry: Codable {
        /// The entry without its items and text.
        var details: ClipboardEntry
        /// The file with this entry's `ClipboardStoredContent`.
        var content: String
    }

    var format = Self.currentFormat
    /// The folder beside the history file that holds the named files. A set-aside copy of this
    /// index keeps naming the folder it was written for.
    var folder: String
    /// Not called `entries`: builds through 0.6.1 read that key, and would take an empty list here
    /// for an empty history instead of refusing the file.
    var history: [Entry]
    var recentRemovals: ClipboardRemovals
    /// The file with the removals that were no longer recent when it was written.
    var olderRemovals: String?

    var fileNames: Set<String> { Set(history.map(\.content)).union(olderRemovals.map { [$0] } ?? []) }
}

/// An entry's items and text, written as nested lists: a keyed container's order varies, and equal
/// content must always give the same bytes, since they name the file.
struct ClipboardStoredContent: Codable {
    var items: [ClipboardPayloadItem]
    var plainText: String

    init(from decoder: any Decoder) throws {
        var values = try decoder.unkeyedContainer()
        plainText = try values.decode(String.self)
        items = []
        while !values.isAtEnd {
            var item = try values.nestedUnkeyedContainer()
            var representations: [ClipboardRepresentation] = []
            while !item.isAtEnd {
                representations.append(try ClipboardRepresentation(type: item.decode(String.self), data: item.decode(Data.self)))
            }
            items.append(ClipboardPayloadItem(representations: representations))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.unkeyedContainer()
        try values.encode(plainText)
        for item in items {
            var representations = values.nestedUnkeyedContainer()
            for representation in item.representations {
                try representations.encode(representation.type)
                try representations.encode(representation.data)
            }
        }
    }

    init(_ entry: ClipboardEntry) {
        items = entry.items
        plainText = entry.plainText
    }

    func matches(_ entry: ClipboardEntry) -> Bool {
        items == entry.items && plainText.utf8.elementsEqual(entry.plainText.utf8)
    }
}

/// The dates that stop removed entries and pins from coming back. History keeps them forever.
struct ClipboardRemovals: Codable {
    var tombstones: [UUID: Date] = [:]
    var retentionTombstones: [UUID: Date] = [:]
    var unpinnedThrough: [UUID: Date] = [:]

    var count: Int { tombstones.count + retentionTombstones.count + unpinnedThrough.count }

    /// What to store beside `older` to get these removals back, or nil if `older` has others.
    func changes(since older: ClipboardRemovals) -> ClipboardRemovals? {
        func changes(_ dates: [UUID: Date], since older: [UUID: Date]) -> [UUID: Date]? {
            guard older.keys.allSatisfy({ dates[$0] != nil }) else { return nil }
            return dates.filter { older[$0.key] != $0.value }
        }
        guard let tombstones = changes(tombstones, since: older.tombstones),
              let retentionTombstones = changes(retentionTombstones, since: older.retentionTombstones),
              let unpinnedThrough = changes(unpinnedThrough, since: older.unpinnedThrough) else { return nil }
        return ClipboardRemovals(tombstones: tombstones, retentionTombstones: retentionTombstones,
                                 unpinnedThrough: unpinnedThrough)
    }

    func applying(_ changes: ClipboardRemovals) -> ClipboardRemovals {
        ClipboardRemovals(
            tombstones: tombstones.merging(changes.tombstones) { $1 },
            retentionTombstones: retentionTombstones.merging(changes.retentionTombstones) { $1 },
            unpinnedThrough: unpinnedThrough.merging(changes.unpinnedThrough) { $1 }
        )
    }
}

extension ClipboardRemovals {
    init(_ state: ClipboardHistoryState) {
        self.init(tombstones: state.tombstones, retentionTombstones: state.retentionTombstones,
                  unpinnedThrough: state.unpinnedThrough)
    }
}

/// A history file in either format. Anything else throws a `DecodingError`, and no write replaces it.
enum ClipboardStoredHistory: Decodable {
    /// The whole history in one file, as every tagged build from v0.5.0-beta.50 through 0.6.1 writes.
    case whole(ClipboardHistoryState)
    case index(ClipboardHistoryIndex)

    private enum CodingKeys: CodingKey { case format }

    init(from decoder: any Decoder) throws {
        if let index = try Self.decodeIndex(from: decoder) {
            self = .index(index)
        } else {
            self = .whole(try ClipboardHistoryState(from: decoder))
        }
    }

    /// Nil for a file without a format number, which holds the whole history.
    static func decodeIndex(from decoder: any Decoder) throws -> ClipboardHistoryIndex? {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let format = try values.decodeIfPresent(Int.self, forKey: .format) else { return nil }
        guard format == ClipboardHistoryIndex.currentFormat else {
            throw DecodingError.dataCorruptedError(forKey: .format, in: values, debugDescription: "Unknown clipboard history format")
        }
        let index = try ClipboardHistoryIndex(from: decoder)
        guard !index.folder.isEmpty, !index.folder.hasPrefix("."), !index.folder.contains("/"),
              index.fileNames.allSatisfy(ClipboardFileName.isContent) else {
            throw DecodingError.dataCorruptedError(forKey: .format, in: values, debugDescription: "Invalid clipboard file name")
        }
        return index
    }
}

/// The files a set-aside history needs, read without decoding any content.
struct ClipboardSetAsideReferences: Decodable {
    let names: Set<String>

    private enum CodingKeys: CodingKey { case entries }
    private struct Entry: Decodable { var ownedFiles: [ClipboardOwnedFile]? }

    init(from decoder: any Decoder) throws {
        if let index = try ClipboardStoredHistory.decodeIndex(from: decoder) {
            names = index.fileNames.union(index.history.flatMap(\.details.ownedFiles).map(\.relativePath))
        } else {
            let entries = try decoder.container(keyedBy: CodingKeys.self).decode([Entry].self, forKey: .entries)
            names = Set(entries.flatMap { $0.ownedFiles ?? [] }.map(\.relativePath))
        }
    }
}

enum ClipboardFileName {
    private static let stagedPrefix = "staged-"
    static let lock = ".lock"

    static func content(for data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func isContent(_ name: String) -> Bool {
        name.utf8.count == 64 && name.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    static func staged() -> String { stagedPrefix + UUID().uuidString }
    static func isStaged(_ name: String) -> Bool { name.hasPrefix(stagedPrefix) }
}

/// One version of a file. A save replaces the file, and a rewrite in place moves its change time,
/// which no process can set back.
struct ClipboardFileVersion: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let size: off_t
    private let modified: [Int]
    private let changed: [Int]
    let mode: mode_t

    /// Nil only when there is no such file. Any other failure throws, so a history that can't be
    /// looked up never passes for an empty one.
    init?(of url: URL) throws {
        var status = stat()
        guard stat(url.path, &status) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw ClipboardHistoryFiles.posixError()
        }
        device = status.st_dev
        inode = status.st_ino
        size = status.st_size
        modified = [status.st_mtimespec.tv_sec, status.st_mtimespec.tv_nsec]
        changed = [status.st_ctimespec.tv_sec, status.st_ctimespec.tv_nsec]
        mode = status.st_mode & 0o777
    }

    /// Whether this is the same file, allowing for the change time a rename moves.
    func isSameFile(as other: ClipboardFileVersion) -> Bool {
        device == other.device && inode == other.inode && size == other.size && modified == other.modified
    }
}

/// One version of the stored history: its index and every file the index names.
package struct ClipboardHistoryRevision: Equatable, Sendable {
    let index: ClipboardFileVersion
    let content: [String: ClipboardFileVersion]
}

/// What a store read and wrote since it was created.
package struct ClipboardHistoryTraffic: Sendable {
    package var filesRead = 0
    package var bytesRead = 0
    package var filesWritten = 0
    package var bytesWritten = 0
    package var flushes = 0
}

/// A point where a test can copy the folder as a crash there would leave it, change it, or fail.
package enum ClipboardHistoryStep: Sendable {
    case indexRead, contentWritten, indexStaged, indexReplaced, unusedFileRemoved
    case barrierFlush, fullFlush
}
