import Foundation
import Synchronization
import Testing
import SnipSnapCore
import SnipSnapPersistence

@Suite struct ClipboardHistoryFilesTests {
    // MARK: What a change costs

    @Test func eachChangeWritesOnlyWhatIsNewAndReadsNothing() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let images = (0..<100).map { entry(type: "public.png", data: Data(repeating: UInt8($0), count: 50_000), time: Double($0)) }
        try folder.writeWholeHistory(ClipboardHistoryState(entries: images))
        let store = folder.store()
        try await store.insert(text("converts the history", time: 200))
        try await store.togglePinned(id: images[50].id)

        func cost(_ change: () async throws -> Void) async throws -> (files: Int, bytes: Int, read: Int) {
            let before = await store.traffic
            try await change()
            let after = await store.traffic
            return (after.filesWritten - before.filesWritten, after.bytesWritten - before.bytesWritten, after.bytesRead - before.bytesRead)
        }
        let copy = try await cost { try await store.insert(text(String(repeating: "c", count: 1_000), time: 300)) }
        let repeated = try await cost { try await store.insert(entry(type: "public.png", data: Data(repeating: 60, count: 50_000), time: 301)) }
        let pinned = try await cost { try await store.togglePinned(id: images[70].id) }
        let deleted = try await cost { try await store.delete(id: images[71].id) }
        var shared = images[72]; shared.hasBeenShared = true
        let merged = try await cost { try await store.merge(ClipboardHistoryState(entries: [shared])) }
        let cleared = try await cost { try await store.clearUnpinned() }
        let unchanged = try await cost { try await store.merge(store.load()) }

        #expect(copy.files == 2)
        for change in [repeated, pinned, deleted, merged, cleared] { #expect(change.files == 1) }
        for change in [copy, repeated, pinned, deleted, merged, cleared] {
            #expect(change.bytes < 100_000, "The stored content is 5 MB")
            #expect(change.read == 0)
        }
        #expect(unchanged.files == 0 && unchanged.read == 0)
        #expect(try await folder.store().load() == store.load())
    }

    @Test func yearsOfRemovalDatesStayOutOfEachSave() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let dates = Dictionary(uniqueKeysWithValues: (0..<2_000).map { (UUID(), Date(timeIntervalSince1970: Double($0))) })
        try folder.writeWholeHistory(ClipboardHistoryState(
            entries: [text("kept", time: 9_000)], tombstones: dates, retentionTombstones: dates, unpinnedThrough: dates
        ))
        let store = folder.store()
        try await store.insert(text("converts the history", time: 9_001))
        let before = await store.traffic
        for _ in 0..<510 { try await store.delete(id: UUID(), at: Date(timeIntervalSince1970: 20_000)) }
        let after = await store.traffic
        #expect((after.bytesWritten - before.bytesWritten) / 510 < 40_000, "All the dates take about 260 KB")
        let stored = try await store.load()
        #expect(stored.tombstones.count == 2_510)
        #expect(try await folder.store().load() == stored)
        try await store.setAside()
        #expect(try await folder.store().load() == ClipboardHistoryState())
    }

    // MARK: Conversion

    @Test func historiesFromEarlierBuildsConvertAtTheFirstChangeAndStayEqual() async throws {
        for includesWithdrawals in [true, false] {
            let folder = try Folder(); defer { folder.remove() }
            let written = try folder.writeWholeHistory(variedHistory(), includingWithdrawals: includesWithdrawals)
            let original = try JSONDecoder().decode(ClipboardHistoryState.self, from: written)
            let store = folder.store()
            #expect(try await store.load() == original)
            _ = try await store.merge(original)
            #expect(try Data(contentsOf: folder.history) == written, "Reading or merging nothing new converts nothing")

            var expected = original
            let copy = text("first copy", time: 500)
            expected.insert(copy)
            try await store.insert(copy)

            #expect(try Data(contentsOf: folder.history).count < written.count)
            let reopened = try await folder.store().load()
            #expect(reopened == expected)
            #expect(try encoded(reopened) == encoded(expected))
        }
    }

    @Test func aHistoryThatCannotBeReadIsNeverReplaced() async throws {
        for broken in ["a newer format", "not json", "[]", "{\"format\":2}", ""] {
            let folder = try Folder(); defer { folder.remove() }
            try await folder.store().insert(text("stored", time: 1))
            let index = try String(contentsOf: folder.history, encoding: .utf8)
            let newer = index.replacingOccurrences(of: "\"format\":2", with: "\"format\":3")
            #expect(newer != index)
            let bytes = Data((broken == "a newer format" ? newer : broken).utf8)
            try bytes.write(to: folder.history)
            let content = try folder.contents()
            let store = folder.store()
            await #expect(throws: DecodingError.self) { try await store.load() }
            await #expect(throws: DecodingError.self) { try await store.insert(text("new", time: 2)) }
            await #expect(throws: DecodingError.self) { try await store.merge(ClipboardHistoryState()) }
            await #expect(throws: DecodingError.self) { try await store.clearUnpinned() }
            #expect(await store.revision == nil)
            #expect(try folder.contents() == content)
        }
    }

    /// Builds through 0.6.1 decode the history file as `ClipboardHistoryState` and leave it alone when that throws.
    @Test func earlierBuildsRefuseTheNewFormatEvenWhenItIsEmpty() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let store = folder.store()
        let clip = text("only", time: 1)
        for deletes in [false, true] {
            if deletes { try await store.delete(id: clip.id) } else { try await store.insert(clip) }
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(ClipboardHistoryState.self, from: Data(contentsOf: folder.history))
            }
        }
    }

    // MARK: Crashes, full disks and other writers

    @Test func aCrashAnywhereLeavesTheOldOrNewHistoryAndNoRemovedContent() async throws {
        let base = variedHistory()
        let pin = try #require(base.entries.first { $0.plainText == "pinned text" })
        let edited = try #require(base.entries.first { $0.plainText == "secret one" })
        let changes: [(name: String, change: @Sendable (ClipboardHistoryStore) async throws -> Void)] = [
            ("copy", { try await $0.insert(text("a new copy", time: 700)) }),
            ("delete", { try await $0.delete(id: pin.id) }),
            ("edit", { _ = try await $0.editText(of: edited, to: "after the edit") }),
            ("clear", { try await $0.clearUnpinned() }),
            ("set aside", { try await $0.setAside() }),
        ]
        for converted in [false, true] {
            for (name, change) in changes {
                let folder = try Folder(); defer { folder.remove() }
                let owned = try folder.ownFile("pin/owned.txt", "owned bytes")
                var history = base
                var withFile = pin; withFile.ownedFiles = [owned]; history.replace(withFile)
                try folder.writeWholeHistory(history)
                if converted { try await folder.store().insert(text("converts the history", time: 600)) }
                let old = try await folder.store().load()

                let crashes = Mutex<[(ClipboardHistoryStep, Folder)]>([])
                let store = folder.store { step in
                    guard step != .indexRead else { return }
                    let copy = try folder.copy()
                    crashes.withLock { $0.append((step, copy)) }
                }
                try await change(store)
                let new = try await store.load()
                #expect(old != new)
                let taken = crashes.withLock { $0 }
                #expect(taken.contains { $0.0 == .indexStaged } && taken.contains { $0.0 == .indexReplaced })

                for (step, crash) in taken {
                    defer { crash.remove() }
                    let context: Comment = "\(name), converted: \(converted), crash after \(String(describing: step))"
                    let relaunched = crash.store()
                    let found = try await relaunched.load()
                    let isCommitted = step == .indexReplaced || step == .unusedFileRemoved
                    #expect(found == (isCommitted ? new : old), context)
                    try crash.expectOnlyNamedContent(context)
                    if isCommitted, name != "set aside" {
                        #expect(try !crash.contains("secret one") || found.contains("secret one"), context)
                        #expect(crash.ownedFileExists("pin/owned.txt") == found.entries.flatMap(\.ownedFiles).contains(owned), context)
                    }
                    let next = try await relaunched.insert(text("after the crash", time: 800))
                    #expect(try await crash.store().load() == next, context)
                    try crash.expectOnlyNamedContent(context)
                }
            }
        }
    }

    @Test func aSaveThatFailsAnywhereChangesNothingAndCanBeRetried() async throws {
        for converted in [false, true] {
            for failing in [ClipboardHistoryStep.contentWritten, .indexStaged] {
                let folder = try Folder(); defer { folder.remove() }
                try folder.writeWholeHistory(variedHistory())
                if converted { try await folder.store().insert(text("converts the history", time: 600)) }
                let fails = Mutex(true)
                let store = folder.store { step in
                    if step == failing, fails.withLock({ $0 }) { throw POSIXError(.ENOSPC) }
                }
                let old = try await store.load()
                let files = try folder.contents()
                await #expect(throws: POSIXError.self) { try await store.insert(text("no room", time: 700)) }
                #expect(try folder.contents() == files)
                #expect(try await store.load() == old)
                fails.withLock { $0 = false }
                let saved = try await store.insert(text("no room", time: 700))
                #expect(try await folder.store().load() == saved)
            }
        }
    }

    @Test func twoWritersAndAReaderNeverLoseAnEntryOrSeeAMissingFile() async throws {
        let folder = try Folder(); defer { folder.remove() }
        try folder.writeWholeHistory(ClipboardHistoryState(entries: [text("from an earlier build", time: 1)]))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for writer in 0..<2 {
                group.addTask {
                    let store = folder.store()
                    for index in 0..<40 {
                        try await store.insert(text("writer \(writer) copy \(index)", time: Double(index + 2)))
                        let brief = text("writer \(writer) brief \(index)", time: 1_000)
                        try await store.insert(brief)
                        try await store.delete(id: brief.id, at: Date(timeIntervalSince1970: 2_000))
                    }
                }
            }
            group.addTask {
                let store = folder.store()
                for _ in 0..<200 {
                    let seen = try await store.load()
                    #expect(seen.contains("from an earlier build"))
                }
            }
            try await group.waitForAll()
        }
        let stored = try await folder.store().load()
        #expect(stored.entries.count == 81)
        #expect(stored.tombstones.count == 80)
        try folder.expectOnlyNamedContent()
    }

    @Test func aLoadStartsOverWhenTheHistoryIsReplacedWhileItReads() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let first = text("first", time: 1)
        try await folder.store().insert(first)
        let later = try folder.copy(); defer { later.remove() }
        try await later.store().insert(text("second", time: 2))
        try await later.store().delete(id: first.id)

        let reads = Mutex<Int?>(nil)
        let store = folder.store { step in
            guard step == .indexRead, reads.withLock({ $0 = $0.map { $0 + 1 }; return $0 }) == 1 else { return }
            for file in try folder.contentFiles() { try FileManager.default.removeItem(at: file) }
            for file in try later.contentFiles() {
                try FileManager.default.copyItem(at: file, to: folder.url.appendingPathComponent("clipboard-content/\(file.lastPathComponent)"))
            }
            try Data(contentsOf: later.history).write(to: folder.history, options: .atomic)
        }
        _ = try await store.load()
        try await folder.store().insert(text("gives the store something to read", time: 3))
        reads.withLock { $0 = 0 }
        let (loaded, revision) = try await store.loadWithRevision()
        #expect(loaded.entries.map(\.plainText) == ["second"])
        #expect(revision != nil)
        #expect(reads.withLock { $0 } == 2)
    }

    // MARK: Changes from outside

    @Test func contentDamagedOrRepairedInPlaceIsNoticed() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let store = folder.store()
        let saved = try await store.insert(text("content", time: 1))
        let file = try #require(folder.contentFiles().first)
        let good = try Data(contentsOf: file)
        let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate]!
        let (_, first) = try await store.loadWithRevision()
        #expect(first != nil)

        func rewrite(_ data: Data) throws {
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: data)
            try handle.close()
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        }
        try rewrite(Data(good.reversed()))
        #expect(await store.revision == nil)
        await #expect(throws: DecodingError.self) { try await store.load() }
        await #expect(throws: DecodingError.self) { try await store.insert(text("not saved", time: 2)) }
        let other = try Folder(); defer { other.remove() }
        try await other.store().insert(text("readable, but not what the index names", time: 1))
        try rewrite(Data(contentsOf: #require(other.contentFiles().first)))
        await #expect(throws: DecodingError.self) { try await store.load() }
        try rewrite(good)
        let (repaired, second) = try await store.loadWithRevision()
        #expect(repaired == saved)
        #expect(second != nil && second != first)

        try FileManager.default.removeItem(at: file)
        await #expect(throws: DecodingError.self) { try await store.load() }
    }

    @Test func onlyContentThatChangedIsReadAgain() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let store = folder.store()
        try await store.insert(entry(type: "public.png", data: Data(repeating: 1, count: 500_000), time: 1))
        try await folder.store().insert(text("from another process", time: 2))
        let before = await store.traffic
        #expect(try await store.load().contains("from another process"))
        let after = await store.traffic
        #expect(after.filesRead - before.filesRead == 2)
        #expect(after.bytesRead - before.bytesRead < 10_000)
    }

    // MARK: Removed content

    @Test func removedContentIsInNoFileAfterwards() async throws {
        let folder = try Folder(); defer { folder.remove() }
        try folder.writeWholeHistory(variedHistory())
        let store = folder.store()
        let entries = try await store.load().entries
        func id(_ value: String) throws -> ClipboardEntry { try #require(entries.first { $0.plainText == value }) }

        try await store.delete(id: id("pinned text").id)
        #expect(try !folder.contains("pinned text"))
        _ = try await store.editText(of: id("secret one"), to: "secret two")
        #expect(try !folder.contains("secret one"))
        #expect(try folder.contains("secret two"))
        for index in 0..<ClipboardHistoryState.limit { try await store.insert(text("filler \(index)", time: 900 + Double(index))) }
        #expect(try !folder.contains("secret two"), "Trimmed")
        try await store.clearUnpinned()
        #expect(try !folder.contains("filler"))
        try folder.expectOnlyNamedContent()
    }

    @Test func deletingAnEntryKeepsContentAnotherEntryShares() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let first = ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 1), items: [ClipboardEntry.textPayload("shared")], payloadFingerprint: "first")
        let second = ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 2), items: [ClipboardEntry.textPayload("shared")], payloadFingerprint: "second")
        let store = folder.store()
        try await store.merge(ClipboardHistoryState(entries: [first, second]))
        #expect(try folder.contentFiles().count == 1)
        try await store.delete(id: first.id)
        #expect(try await folder.store().load().entries.map(\.id) == [second.id])
        try await store.delete(id: second.id)
        #expect(try folder.contentFiles().isEmpty)
    }

    // MARK: Set-aside histories

    /// 0.6.1 can't decode the index, but its account reset copies the file aside and writes an empty history.
    @Test func aResetByAnEarlierBuildKeepsTheIndexItSetAsideWhole() async throws {
        let folder = try Folder(); defer { folder.remove() }
        try folder.writeWholeHistory(variedHistory())
        let original = try await folder.store().insert(text("converts the history", time: 600))
        let aside = folder.url.appendingPathComponent("clipboard-quarantine-\(UUID().uuidString).json")
        try FileManager.default.copyItem(at: folder.history, to: aside)
        try folder.writeWholeHistory(ClipboardHistoryState())

        let store = folder.store()
        #expect(try await store.load() == ClipboardHistoryState())
        let clip = text("after the update", time: 700)
        try await store.insert(clip)
        try await store.delete(id: clip.id)
        #expect(try !folder.contains("after the update"))
        #expect(try await ClipboardHistoryStore(url: aside).load() == original)
    }

    @Test func aSetAsideHistoryKeepsItsContentThroughFailedSavesAndDeletes() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let fails = Mutex(false)
        let store = folder.store { step in
            if step == .indexStaged, fails.withLock({ $0 }) { throw POSIXError(.ENOSPC) }
        }
        let clip = text("set aside", time: 1)
        let original = try await store.insert(clip)
        try await store.setAside()
        let aside = try #require(folder.setAsideCopies().first)

        fails.withLock { $0 = true }
        await #expect(throws: POSIXError.self) { try await store.insert(clip) }
        fails.withLock { $0 = false }
        #expect(try await ClipboardHistoryStore(url: aside).load() == original)
        try await store.insert(clip)
        try await store.delete(id: clip.id)
        #expect(try await ClipboardHistoryStore(url: aside).load() == original)
    }

    @Test func nothingIsRemovedWhileASetAsideHistoryCannotBeRead() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let store = folder.store()
        let clip = text("deleted", time: 1)
        try await store.insert(clip)
        let blocker = folder.url.appendingPathComponent("clipboard-quarantine-folder.json")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        try await store.delete(id: clip.id)
        #expect(try folder.contains("deleted"))
        try FileManager.default.removeItem(at: blocker)
        _ = try await folder.store().load()
        #expect(try !folder.contains("deleted"), "The next launch finishes the removal")
    }

    @Test func anUndecodableSetAsideHistoryKeepsTheContentItNames() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let store = folder.store()
        let named = text("named", time: 1)
        try await store.insert(named)
        try Data(contentsOf: folder.history).dropLast().write(to: folder.url.appendingPathComponent("clipboard-quarantine-cut.json"))
        let unnamed = text("unlisted", time: 2)
        try await store.insert(unnamed)
        try await store.clearUnpinned()
        #expect(try folder.contains("named"))
        #expect(try !folder.contains("unlisted"))
    }

    @Test func contentFilesTakeTheHistoryFilesPermissions() async throws {
        let folder = try Folder(); defer { folder.remove() }
        try folder.writeWholeHistory(variedHistory())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.history.path)
        try await folder.store().insert(text("private", time: 600))
        for file in try folder.contentFiles() + [folder.history] {
            #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        }
    }

    // MARK: Fixtures

    /// Every field an entry can have, and every kind of removal.
    private func variedHistory() -> ClipboardHistoryState {
        var pinned = text("pinned text", time: 100)
        pinned.pinnedAt = Date(timeIntervalSince1970: 101.25)
        pinned.sourceApplication = "Editor"; pinned.sourceDeviceName = "Mac"
        pinned.duplicateIDs = [UUID()]; pinned.hasBeenShared = true
        var fingerprinted = entry(type: "public.png", data: Data((0..<2_000).map { UInt8($0 % 251) }), time: 102)
        fingerprinted.payloadFingerprint = "from another device"
        fingerprinted.ownedFiles = [ClipboardOwnedFile(name: "missing.txt", relativePath: "dir/missing.txt", byteCount: 3)]
        var titled = text("body", time: 103)
        titled.plainText = "A title that isn’t the body: e\u{301} \u{0} \u{FEFF}"
        var state = ClipboardHistoryState(
            entries: [pinned, fingerprinted, titled, text("secret one", time: 104), text("edited later", time: 105),
                      ClipboardEntry(capturedAt: Date(timeIntervalSince1970: 107), items: [])],
            tombstones: [UUID(): Date(timeIntervalSince1970: 1.1)], retentionTombstones: [UUID(): Date(timeIntervalSince1970: 2.2)],
            unpinnedThrough: [UUID(): Date(timeIntervalSince1970: 3.3)]
        )
        try? state.editText(of: state.entries.first { $0.plainText == "edited later" }!, to: "edited", at: Date(timeIntervalSince1970: 106))
        return state
    }

    private func encoded(_ state: ClipboardHistoryState) throws -> [Data] {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return try state.entries.map { try encoder.encode($0) }
    }
}

private func entry(type: String, data: Data, time: Double) -> ClipboardEntry {
    ClipboardEntry(capturedAt: Date(timeIntervalSince1970: time), items: [.init(representations: [.init(type: type, data: data)])])
}

private func text(_ value: String, time: Double) -> ClipboardEntry {
    entry(type: "public.utf8-plain-text", data: Data(value.utf8), time: time)
}

private extension ClipboardHistoryState {
    func contains(_ value: String) -> Bool { entries.contains { $0.plainText == value } }
}

private struct Folder: Sendable {
    let url: URL
    var history: URL { url.appendingPathComponent("clipboard.json") }
    private var content: URL { url.appendingPathComponent("clipboard-content") }

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    private init(copying source: URL) throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.copyItem(at: source, to: url)
    }
    func copy() throws -> Folder { try Folder(copying: url) }
    func remove() { try? FileManager.default.removeItem(at: url) }

    func store(onStep: @escaping @Sendable (ClipboardHistoryStep) throws -> Void = { _ in }) -> ClipboardHistoryStore {
        ClipboardHistoryStore(url: history, onStep: onStep)
    }

    /// Writes the single-file format every tagged build through 0.6.1 writes.
    @discardableResult
    func writeWholeHistory(_ state: ClipboardHistoryState, includingWithdrawals: Bool = true) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        var data = try encoder.encode(state)
        if !includingWithdrawals {
            var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            object["unpinnedThrough"] = nil
            data = try JSONSerialization.data(withJSONObject: object)
        }
        try data.write(to: history, options: .atomic)
        return data
    }

    func ownFile(_ path: String, _ value: String) throws -> ClipboardOwnedFile {
        let file = ClipboardOwnedFile(name: URL(fileURLWithPath: path).lastPathComponent, relativePath: path)
        try ClipboardFileStore(rootURL: url.appendingPathComponent("ClipboardFiles")).importOwnedFile(file, data: Data(value.utf8))
        return file
    }
    func ownedFileExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent("ClipboardFiles/\(path)").path)
    }

    /// Every file by its path, without the lock.
    func contents() throws -> [String: Data] {
        var found: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) where !path.hasSuffix(".lock") {
            var isDirectory: ObjCBool = false
            let file = url.appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            found[path] = try Data(contentsOf: file)
        }
        return found
    }
    func contains(_ value: String) throws -> Bool {
        let forms = [Data(value.utf8), Data(Data(value.utf8).base64EncodedString().utf8)]
        return try contents().values.contains { data in forms.contains { data.range(of: $0) != nil } }
    }
    func contentFiles() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: content.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: content, includingPropertiesForKeys: nil).filter { $0.lastPathComponent != ".lock" }
    }
    func setAsideCopies() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("clipboard-quarantine-") }
    }

    /// Fails if the folder holds a content file that neither the history nor a set-aside copy names.
    func expectOnlyNamedContent(_ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let indexes = try (setAsideCopies() + [history]).map { try String(contentsOf: $0, encoding: .utf8) }
        let unnamed = try contentFiles().map(\.lastPathComponent).filter { name in !indexes.contains { $0.contains(name) } }
        #expect(unnamed.isEmpty, comment, sourceLocation: sourceLocation)
    }
}
