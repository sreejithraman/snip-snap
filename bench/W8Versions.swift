import Foundation
import Testing
import SnipSnapCore
import SnipSnapPersistence
@testable import SnipSnapCloud

// Throwaway: real builds of different versions take turns with one folder of synthetic history.
// W8_NEW is set for the build under test.

private func text(_ value: String, _ time: Double) -> ClipboardEntry {
    ClipboardEntry(capturedAt: Date(timeIntervalSince1970: time), sourceApplication: "Bench", items: [
        .init(representations: [.init(type: "public.utf8-plain-text", data: Data(value.utf8))])
    ])
}

private struct SharedCloudFile: Codable, Equatable {
    var entries: [UUID: Data] = [:]
    var tombstones: [UUID: Date] = [:]
    var retentionTombstones: [UUID: Date] = [:]
    var unpinnedThrough: [UUID: Date]?
    var serial = 0
}

/// iCloud stands in as one file, so every build sees what the last one left.
private actor FolderCloud: ClipboardCloudTransport {
    let url: URL
    private(set) var fetches = 0
    private(set) var saves = 0
    init(_ url: URL) { self.url = url }
    private func read() throws -> SharedCloudFile {
        guard FileManager.default.fileExists(atPath: url.path) else { return SharedCloudFile() }
        return try JSONDecoder().decode(SharedCloudFile.self, from: Data(contentsOf: url))
    }
    func fetch() async throws -> ClipboardCloudSnapshot {
        fetches += 1
        let file = try read(), version = file.serial == 0 ? nil : Data(String(file.serial).utf8)
        #if W8_B50 || W8_V061
        return ClipboardCloudSnapshot(entries: file.entries, tombstones: file.tombstones,
                                      retentionTombstones: file.retentionTombstones, version: version)
        #else
        return ClipboardCloudSnapshot(entries: file.entries, tombstones: file.tombstones, retentionTombstones: file.retentionTombstones,
                                      unpinnedThrough: file.serial == 0 ? [:] : file.unpinnedThrough, version: version)
        #endif
    }
    func save(_ snapshot: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation) async throws {
        saves += 1
        var file = SharedCloudFile(entries: snapshot.entries, tombstones: snapshot.tombstones,
                                   retentionTombstones: snapshot.retentionTombstones, serial: try read().serial + 1)
        #if !W8_B50 && !W8_V061
        file.unpinnedThrough = snapshot.unpinnedThrough
        #endif
        try JSONEncoder().encode(file).write(to: url, options: .atomic)
    }
    func deleteAll() async throws { fatalError("never asked for") }
}

@MainActor private func syncPass(_ sync: ClipboardCloudSyncService) async throws -> ClipboardHistoryState {
    #if W8_B50
    return try await sync.synchronize(mainSyncEnabled: true, clipboardSyncEnabled: true, generation: "bench")
    #else
    return try await sync.synchronize(generation: "bench", isEnabled: { true })
    #endif
}

@Suite(.serialized) @MainActor struct W8Versions {
    private static let environment = ProcessInfo.processInfo.environment
    private var folder: URL { URL(fileURLWithPath: Self.environment["W8_FOLDER"]!, isDirectory: true) }
    private var history: URL { folder.appendingPathComponent("clipboard.json") }
    private var build: String { Self.environment["W8_LABEL"] ?? "?" }

    private func contents() throws -> [String: Data] {
        var found: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            let file = folder.appendingPathComponent(path)
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { found[path] = try Data(contentsOf: file) }
        }
        return found
    }
    /// Files kept beside the history folder, so they never count as part of it.
    private func beside(_ suffix: String) -> URL {
        folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + suffix)
    }
    private func expected() throws -> ClipboardHistoryState {
        try JSONDecoder().decode(ClipboardHistoryState.self, from: Data(contentsOf: beside(".expected")))
    }
    private func remember(_ state: ClipboardHistoryState) throws {
        try JSONEncoder().encode(state).write(to: beside(".expected"))
        try JSONEncoder().encode(contents()).write(to: beside(".bytes"))
    }
    /// Compares every file with the bytes the new build left.
    private func byteReport() throws -> String {
        let before = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: beside(".bytes"))), after = try contents()
        let changed = before.filter { after[$0.key] != $0.value }.keys.sorted(), added = after.keys.filter { before[$0] == nil }.sorted()
        return "files=\(before.count) contentFiles=\(before.keys.filter { $0.hasPrefix("clipboard-content/") }.count) changedOrMissing=\(changed) added=\(added)"
    }
    private func encoded(_ state: ClipboardHistoryState) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try encoder.encode(state.entries)
    }
    private func refused(_ name: String, _ body: () async throws -> Void) async -> String {
        do { try await body(); return "\(name)=ACCEPTED" } catch is DecodingError { return "\(name)=refused" } catch { return "\(name)=\(error)" }
    }

    @Test func turn() async throws {
        guard let role = Self.environment["W8_ROLE"] else { return }
        let store = ClipboardHistoryStore(url: history)
        switch role {
        case "write":
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for index in 0..<105 { try await store.insert(text("clip \(index) " + String(repeating: "x", count: 2_000), Double(index))) }
            let source = folder.appendingPathComponent("source.txt"); try Data("file bytes".utf8).write(to: source)
            let file = ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 200), items: [
                .init(representations: [.init(type: "public.file-url", data: Data(source.absoluteString.utf8))])
            ])
            try await store.insert(file); try await store.setPinned(true, id: file.id)
            let entries = try await store.load().entries
            try await store.setPinned(true, id: entries[10].id); try await store.setPinned(true, id: entries[11].id)
            try await store.setPinned(false, id: entries[11].id); try await store.delete(id: entries[12].id)
            let state = try await store.load()
            print("RESULT versions role=write build=\(build) entries=\(state.entries.count) bytes=\(try Data(contentsOf: history).count)")
        #if W8_NEW
        case "convert":
            let original = try JSONDecoder().decode(ClipboardHistoryState.self, from: Data(contentsOf: history))
            let before = try Data(contentsOf: history)
            var expected = try await store.load()
            let loadedEqual = expected == original, untouched = try Data(contentsOf: history) == before
            let copy = text("first copy after the update", 300)
            expected.insert(copy); try await store.insert(copy)
            let reopened = try await ClipboardHistoryStore(url: history).load()
            let pin = reopened.entries.first { !$0.ownedFiles.isEmpty }
            let pinBytes = try pin.map { try String(contentsOf: store.files.url(for: $0.ownedFiles[0]), encoding: .utf8) }
            let sameBytes = try encoded(reopened) == encoded(expected)
            print("RESULT versions role=convert build=\(build) loadedEqual=\(loadedEqual) loadLeftFileAlone=\(untouched) convertedEqual=\(reopened == expected) sameEncoding=\(sameBytes) entries=\(reopened.entries.count) pinnedFile=\(pinBytes ?? "MISSING") indexBytes=\(try Data(contentsOf: history).count)")
            try remember(reopened)
        case "return":
            let expected = try self.expected(), beforeOpening = try byteReport()
            let loaded = try await store.load()
            if Self.environment["W8_AFTER_RESET"] == nil {
                print("RESULT versions role=return build=\(build) historyIsBack=\(loaded == expected) entries=\(loaded.entries.count) beforeOpening[\(beforeOpening)] afterOpening[\(try byteReport())]")
                // The next round starts from a history this build changed again.
                try await store.insert(text("copied after going back \(UUID())", 600))
                try remember(try await ClipboardHistoryStore(url: history).load())
            } else {
                let next = try await store.insert(text("after the update", 500))
                try await store.clearUnpinned()
                let asides = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("clipboard-quarantine-") }
                var kept: [Bool] = []
                for aside in asides {
                    let state = try await ClipboardHistoryStore(url: aside).load()
                    kept.append(state == expected && state.entries.flatMap(\.ownedFiles).allSatisfy { file in
                        let bytes = try? String(contentsOf: store.files.url(for: file), encoding: .utf8)
                        return bytes == "file bytes" || bytes == "remote bytes"
                    })
                }
                print("RESULT versions role=return-after-reset build=\(build) loaded=\(loaded.entries.map(\.plainText)) saved=\(next.entries.count) setAsideWhole=\(kept)")
            }
        case "sync":
            let before = try await store.load(), cloud = FolderCloud(beside(".cloud"))
            let removed = try JSONDecoder().decode(SharedCloudFile.self, from: Data(contentsOf: beside(".cloud"))).tombstones.keys
            let sync = ClipboardCloudSyncService(store: store, syncRootURL: folder, makeTransport: { _ in cloud })
            var passes = 0, settled = false
            while !settled, passes < 6 {
                passes += 1
                if case .unchanged = try await sync.synchronizeChanges(generation: "bench", isEnabled: { true }) { settled = true }
            }
            let after = try await ClipboardHistoryStore(url: history).load(), kept = Set(after.entries.map(\.id))
            let missing = before.entries.filter { !kept.contains($0.id) && !removed.contains($0.id) }
            let remote = after.entries.filter { $0.plainText == "from another device" || $0.fileURLs.contains { $0.lastPathComponent == "remote.txt" } }
            let bytes = try remote.flatMap(\.ownedFiles).map { try String(contentsOf: store.files.url(for: $0), encoding: .utf8) }
            print("RESULT versions role=sync build=\(build) entries=\(before.entries.count)->\(after.entries.count) deletedElsewhereGone=\(removed.allSatisfy { !kept.contains($0) }) deletedElsewhere=\(removed.filter { id in before.entries.contains { $0.id == id } }.count) fromOtherDevice=\(remote.count) itsFile=\(bytes) otherEntriesMissing=\(missing.count) missingPinned=\(missing.filter(\.isPinned).count) settledAfterPass=\(settled ? passes : -1)")
            try remember(after)
        #endif
        case "refuse":
            let known = try self.expected().entries
            let plain = known.first { !$0.isPinned && $0.ownedFiles.isEmpty }!, file = known.first { !$0.ownedFiles.isEmpty }!
            let pinned = known.first { $0.isPinned && $0.ownedFiles.isEmpty } ?? file
            // Another device's history: synced by this same build, so a refusal below isn't a broken stand-in.
            let otherRoot = beside(".other-device"), cloud = FolderCloud(beside(".cloud"))
            if !FileManager.default.fileExists(atPath: otherRoot.path) {
                try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
                let other = ClipboardHistoryStore(url: otherRoot.appendingPathComponent("clipboard.json"))
                let source = otherRoot.appendingPathComponent("remote.txt"); try Data("remote bytes".utf8).write(to: source)
                let remoteFile = ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 700), items: [
                    .init(representations: [.init(type: "public.file-url", data: Data(source.absoluteString.utf8))])
                ])
                try await other.insert(remoteFile); try await other.setPinned(true, id: remoteFile.id)
                try await other.insert(text("from another device", 710))
                try await other.merge(ClipboardHistoryState(tombstones: [pinned.id: Date()]))
                let synced = try await syncPass(ClipboardCloudSyncService(store: other, syncRootURL: otherRoot, makeTransport: { _ in cloud }))
                print("RESULT versions role=other-device build=\(build) entries=\(synced.entries.count) saves=\(await cloud.saves)")
            }
            let cloudBefore = try Data(contentsOf: beside(".cloud")), fetches = await cloud.fetches, saves = await cloud.saves
            let sync = ClipboardCloudSyncService(store: store, syncRootURL: folder, makeTransport: { _ in cloud })
            let clip = text("copied in the older build", 400)
            var results: [String] = []
            func attempt(_ name: String, _ body: () async throws -> Void) async throws {
                let outcome = await refused(name, body)
                results.append(outcome + (try byteReport().contains("changedOrMissing=[]") ? "" : "(CHANGED FILES)"))
            }
            try await attempt("open") { _ = try await store.load() }
            try await attempt("copy") { try await store.insert(clip) }
            try await attempt("repeatCopy") { try await store.insert(plain) }
            try await attempt("saveFromApp") { try await store.merge(ClipboardHistoryState(entries: [clip])) }
            try await attempt("pin") { try await store.togglePinned(id: plain.id) }
            try await attempt("unpin") { try await store.setPinned(false, id: pinned.id) }
            try await attempt("deletePinned") { try await store.delete(id: pinned.id) }
            try await attempt("deleteFile") { try await store.delete(id: file.id) }
            #if W8_MAIN
            try await attempt("edit") { _ = try await store.editText(of: plain, to: "edited in the older build") }
            #endif
            try await attempt("sync") { _ = try await syncPass(sync) }
            try await attempt("clear") { try await store.clearUnpinned() }
            try await attempt("syncAgain") { _ = try await syncPass(sync) }
            print("RESULT versions role=refuse build=\(build) \(results.joined(separator: " ")) \(try byteReport()) fetches=\(await cloud.fetches - fetches) uploads=\(await cloud.saves - saves) iCloudUnchanged=\(try Data(contentsOf: beside(".cloud")) == cloudBefore)")
        case "reset":
            let before = try contents()
            try JSONEncoder().encode("bound").write(to: folder.appendingPathComponent("clipboard-account-binding.json"))
            let sync = ClipboardCloudSyncService(store: store, containerIdentifier: "iCloud.invalid.bench", syncRootURL: folder)
            try await sync.resetAccountBinding()
            try await store.insert(text("copied after the reset", 450))
            let after = try contents()
            let lost = before.keys.filter { $0 != "clipboard.json" && after[$0] != before[$0] }
            let asides = after.keys.filter { $0.hasPrefix("clipboard-quarantine-") }
            print("RESULT versions role=reset build=\(build) otherFilesLost=\(lost.count) setAsideIsTheIndex=\(asides.map { after[$0] == before["clipboard.json"] }) activeHistory=\(try await store.load().entries.map(\.plainText))")
        default: fatalError(role)
        }
    }

    #if W8_NEW
    private func big(_ index: Int, writer: String = "w") -> ClipboardEntry {
        ClipboardEntry(capturedAt: Date(timeIntervalSince1970: Double(index)), items: [
            .init(representations: [.init(type: "public.png", data: Data("\(writer)-\(index)-".utf8) + Data(repeating: UInt8(index % 250), count: 200_000))])
        ], plainText: "\(writer)-\(index)")
    }

    /// Two processes insert into one history at once.
    @Test func writer() async throws {
        guard let writer = Self.environment["W8_WRITER"] else { return }
        let store = ClipboardHistoryStore(url: history)
        for index in 0..<45 {
            try await store.insert(big(index, writer: writer))
            let brief = big(1_000 + index, writer: writer)
            try await store.insert(brief); try await store.delete(id: brief.id)
        }
    }
    @Test func checkWriters() async throws {
        guard Self.environment["W8_CHECK_WRITERS"] != nil else { return }
        let state = try await ClipboardHistoryStore(url: history).load()
        print("RESULT two-processes entries=\(state.entries.count)/90 deletions=\(state.tombstones.count)/90 contentFiles=\(try contents().count - 1)")
    }

    /// Saves until the process kills itself.
    @Test func killed() async throws {
        guard let round = Self.environment["W8_KILL"].flatMap(Int.init) else { return }
        let store = ClipboardHistoryStore(url: history)
        let first = (try await store.load().entries.compactMap { Int($0.plainText.dropFirst(2)) }.max() ?? 0) + 1
        let delay = UInt32(20_000 + (round * 7_919) % 180_000)
        Thread.detachNewThread { usleep(delay); kill(getpid(), SIGKILL) }
        for index in first... {
            try await store.insert(big(index))
            try Data(String(index).utf8).write(to: folder.appendingPathComponent("acknowledged"))
        }
    }
    @Test func checkKilled() async throws {
        guard let round = Self.environment["W8_CHECK_KILL"] else { return }
        let before = try contents().count
        let state = try await ClipboardHistoryStore(url: history).load()
        let numbers = state.entries.compactMap { Int($0.plainText.dropFirst(2)) }.sorted()
        let acknowledged = (try? String(contentsOf: folder.appendingPathComponent("acknowledged"), encoding: .utf8)).flatMap(Int.init) ?? 0
        let whole = numbers == Array(max(1, (numbers.last ?? 0) - 99)..<((numbers.last ?? 0) + 1)) && (numbers.last ?? 0) >= acknowledged
        let left = try contents().count - 2 - state.entries.count - (state.retentionTombstones.count > 500 ? 1 : 0)
        print("RESULT killed round=\(round) entries=\(numbers.count) last=\(numbers.last ?? 0) acknowledged=\(acknowledged) whole=\(whole) leftoversBefore=\(before - (try contents().count)) leftoversAfter=\(left)")
    }

    /// `W8_DISK` is a small volume of its own.
    @Test func fullDisk() async throws {
        guard let path = Self.environment["W8_DISK"] else { return }
        let root = URL(fileURLWithPath: path).appendingPathComponent("library"); let filler = URL(fileURLWithPath: path).appendingPathComponent("filler")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("clipboard.json")
        func fill(leaving bytes: Int) throws {
            try? FileManager.default.removeItem(at: filler); sync()
            try FileManager.default.createDirectory(at: filler, withIntermediateDirectories: true)
            var files: [URL] = []
            while true {
                let file = filler.appendingPathComponent("\(files.count)")
                do { try Data((0..<262_144).map { _ in UInt8.random(in: 0...255) }).write(to: file) } catch { try? FileManager.default.removeItem(at: file); break }
                files.append(file)
            }
            for file in files.suffix(bytes / 262_144) { try FileManager.default.removeItem(at: file) }
            sync()
        }
        func attempt(_ name: String, _ store: ClipboardHistoryStore, _ clip: ClipboardEntry) async throws {
            let old = try await store.load(), bytes = try Data(contentsOf: url)
            var outcome = "SAVED"
            do { try await store.insert(clip) } catch { outcome = "\(error)" }
            let intact = try Data(contentsOf: url) == bytes, reopened = try await ClipboardHistoryStore(url: url).load() == old
            let staged = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("clipboard-content").path).filter { $0.hasPrefix("staged-") }.count) ?? 0
            let wrote = await store.traffic
            print("RESULT full-disk \(name) outcome=\(outcome.prefix(60)) indexUntouched=\(intact) historyStillLoads=\(reopened) stagedLeft=\(staged) filesWrittenBeforeFailing=\(wrote.filesWritten)")
        }
        try JSONEncoder().encode(ClipboardHistoryState(entries: (1...40).map { big($0) })).write(to: url)
        let store = ClipboardHistoryStore(url: url)
        try fill(leaving: 4_000_000)
        try await attempt("conversion", store, text("new", 500))
        try? FileManager.default.removeItem(at: filler)
        try await store.insert(text("new", 500))
        print("RESULT full-disk conversion-after-freeing entries=\(try await ClipboardHistoryStore(url: url).load().entries.count)/41")
        try fill(leaving: 1_500_000)
        let large = ClipboardEntry(items: [.init(representations: [.init(type: "public.png", data: Data((0..<4_000_000).map { _ in UInt8.random(in: 0...255) }))])])
        try await attempt("copy", store, large)
        try await store.delete(id: store.load().entries[0].id)
        print("RESULT full-disk delete-while-full entries=\(try await ClipboardHistoryStore(url: url).load().entries.count)/40")
    }
    #endif
}
