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

@Suite(.serialized) @MainActor struct W8Versions {
    private static let environment = ProcessInfo.processInfo.environment
    private var folder: URL { URL(fileURLWithPath: Self.environment["W8_FOLDER"]!, isDirectory: true) }
    private var history: URL { folder.appendingPathComponent("clipboard.json") }
    private var build: String { Self.environment["W8_LABEL"] ?? "?" }

    private func contents() throws -> [String: Data] {
        var found: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) where !path.hasSuffix(".lock") {
            let file = folder.appendingPathComponent(path)
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { found[path] = try Data(contentsOf: file) }
        }
        return found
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
            try JSONEncoder().encode(reopened).write(to: folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + ".expected"))
        case "return":
            let expected = try JSONDecoder().decode(ClipboardHistoryState.self, from: Data(contentsOf: folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + ".expected")))
            let loaded = try await store.load()
            if Self.environment["W8_AFTER_RESET"] == nil {
                print("RESULT versions role=return build=\(build) historyIsBack=\(loaded == expected)")
            } else {
                let next = try await store.insert(text("after the update", 500))
                try await store.clearUnpinned()
                let asides = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("clipboard-quarantine-") }
                var kept: [Bool] = []
                for aside in asides {
                    let state = try await ClipboardHistoryStore(url: aside).load()
                    kept.append(state == expected && state.entries.flatMap(\.ownedFiles).allSatisfy { (try? Data(contentsOf: store.files.url(for: $0))) == Data("file bytes".utf8) })
                }
                print("RESULT versions role=return-after-reset build=\(build) loaded=\(loaded.entries.map(\.plainText)) saved=\(next.entries.count) setAsideWhole=\(kept)")
            }
        #endif
        case "refuse":
            let before = try contents()
            let clip = text("copied in the older build", 400)
            let id = UUID()
            var results: [String] = []
            results.append(await refused("load") { _ = try await store.load() })
            results.append(await refused("insert") { try await store.insert(clip) })
            results.append(await refused("merge") { try await store.merge(ClipboardHistoryState(entries: [clip])) })
            results.append(await refused("delete") { try await store.delete(id: id) })
            results.append(await refused("clear") { try await store.clearUnpinned() })
            results.append(await refused("pin") { try await store.togglePinned(id: id) })
            print("RESULT versions role=refuse build=\(build) \(results.joined(separator: " ")) folderUnchanged=\(try contents() == before)")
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
