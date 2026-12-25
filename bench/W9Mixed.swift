import Foundation
import Testing
import SnipSnapCore
import SnipSnapPersistence
@testable import SnipSnapCloud

// Throwaway: two builds, each in its own process, take turns syncing through one folder.

private struct SharedCloudFile: Codable {
    var entries: [UUID: Data] = [:]
    var tombstones: [UUID: Date] = [:]
    var retentionTombstones: [UUID: Date] = [:]
    var unpinnedThrough: [UUID: Date]?
    var serial = 0
}

private actor FolderCloud: ClipboardCloudTransport {
    let url: URL
    private(set) var uploads = 0
    init(_ folder: URL) { url = folder.appendingPathComponent("cloud.json") }
    private func read() throws -> SharedCloudFile {
        guard FileManager.default.fileExists(atPath: url.path) else { return SharedCloudFile() }
        return try JSONDecoder().decode(SharedCloudFile.self, from: Data(contentsOf: url))
    }
    func fetch() async throws -> ClipboardCloudSnapshot {
        let file = try read()
        let version = file.serial == 0 ? nil : Data(String(file.serial).utf8)
        #if W9_OLD
        return ClipboardCloudSnapshot(entries: file.entries, tombstones: file.tombstones,
                                      retentionTombstones: file.retentionTombstones, version: version)
        #else
        return ClipboardCloudSnapshot(entries: file.entries, tombstones: file.tombstones, retentionTombstones: file.retentionTombstones,
                                      unpinnedThrough: file.serial == 0 ? [:] : file.unpinnedThrough, version: version)
        #endif
    }
    func save(_ snapshot: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation) async throws {
        let before = try read()
        uploads += snapshot.entries.filter { before.entries[$0.key] != $0.value }.count
        var file = SharedCloudFile(entries: snapshot.entries, tombstones: snapshot.tombstones,
                                   retentionTombstones: snapshot.retentionTombstones, serial: before.serial + 1)
        #if !W9_OLD
        file.unpinnedThrough = snapshot.unpinnedThrough
        #endif
        try JSONEncoder().encode(file).write(to: url, options: .atomic)
    }
}

@Suite @MainActor struct W9Mixed {
    @Test func turns() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["W9_FOLDER"], let role = environment["W9_ROLE"], let seed = environment["W9_SEED"] else { return }
        let folder = URL(fileURLWithPath: path), root = folder.appendingPathComponent(role)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = ClipboardHistoryStore(url: root.appendingPathComponent("clipboard.json"))
        if role == "first" {
            #if !W9_OLD
            if seed == "files" {
                let sources = try (0..<3).map { index in
                    let url = root.appendingPathComponent("source-\(index).txt"); try Data("file \(index)".utf8).write(to: url); return url
                }
                let clip = ClipboardEntry(items: sources.map { .init(representations: [.init(type: "public.file-url", data: Data($0.absoluteString.utf8))]) })
                try await store.insert(clip); try await store.setPinned(true, id: clip.id)
            } else {
                let clip = ClipboardEntry(items: [.init(representations: [.init(type: "public.utf8-plain-text", data: Data("before".utf8))])])
                try await store.insert(clip)
                _ = try await store.editText(of: clip, to: "after")
            }
            #endif
        }
        let cloud = FolderCloud(folder)
        let sync = ClipboardCloudSyncService(store: store, syncRootURL: root, makeTransport: { _ in cloud })
        let turnURL = folder.appendingPathComponent("turn")
        func turn() -> Int { (try? String(contentsOf: turnURL, encoding: .utf8)).flatMap(Int.init) ?? 0 }
        var lastUploadTurn = -1
        for mine in stride(from: role == "first" ? 0 : 1, to: 40, by: 2) {
            let deadline = Date().addingTimeInterval(120)
            while turn() < mine { try #require(Date() < deadline); try await Task.sleep(for: .milliseconds(10)) }
            let before = await cloud.uploads
            _ = try await sync.synchronize(generation: "mixed", isEnabled: { true })
            if await cloud.uploads > before { lastUploadTurn = mine }
            try String(mine + 1).write(to: turnURL, atomically: true, encoding: .utf8)
        }
        let history = try await store.load()
        let contents = try history.entries.flatMap(\.ownedFiles).map { try String(contentsOf: store.files.url(for: $0), encoding: .utf8) }
        print("RESULT mixed seed=\(seed) role=\(role) build=\(environment["W9_BUILD"] ?? "?") passes=20 clipUploads=\(await cloud.uploads) lastUploadTurn=\(lastUploadTurn)/39 text=\(history.entries.map(\.plainText)) files=\(contents)")
    }
}
