import Foundation
import Synchronization
import Testing
import SnipSnapCore
@testable import SnipSnapPersistence

@Suite struct ClipboardHistoryFilesTests {
    // MARK: What a change costs

    @Test func eachChangeWritesOnlyWhatIsNewAndReadsNothing() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let images = (0..<100).map { entry(type: "public.png", data: Data(repeating: UInt8($0), count: 50_000), time: Double($0)) }
        try folder.writeWholeHistory(ClipboardHistoryState(entries: images))
        let store = folder.store()
        try await store.insert(text("converts the history", time: 200))
        try await store.togglePinned(id: images[50].id)

        func cost(_ change: () async throws -> Void) async throws -> (files: Int, bytes: Int, read: Int, flushes: Int) {
            let before = await store.traffic
            try await change()
            let after = await store.traffic
            return (after.filesWritten - before.filesWritten, after.bytesWritten - before.bytesWritten, after.bytesRead - before.bytesRead,
                    after.flushes - before.flushes)
        }
        let copy = try await cost { try await store.insert(text(String(repeating: "c", count: 1_000), time: 300)) }
        let repeated = try await cost { try await store.insert(entry(type: "public.png", data: Data(repeating: 60, count: 50_000), time: 301)) }
        let pinned = try await cost { try await store.togglePinned(id: images[70].id) }
        let deleted = try await cost { try await store.delete(id: images[71].id) }
        var shared = images[72]; shared.hasBeenShared = true
        let merged = try await cost { try await store.merge(ClipboardHistoryState(entries: [shared])) }
        let cleared = try await cost { try await store.clearUnpinned() }
        let unchanged = try await cost { try await store.merge(store.load()) }

        #expect(copy.files == 2 && copy.flushes == 4)
        #expect(repeated.flushes == 2)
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
            await #expect(throws: DecodingError.self) { try await store.save(ClipboardHistoryState()) }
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
                    guard ![.indexRead, .barrierFlush, .fullFlush].contains(step) else { return }
                    let copy = try folder.copy()
                    crashes.withLock { $0.append((step, copy)) }
                }
                try await change(store)
                let new = try await store.load()
                #expect(old != new)
                if name == "delete" {
                    #expect(!folder.ownedFileExists("pin/owned.txt"))
                    #expect(try !folder.contains("owned.txt"), "Its name is gone too")
                }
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
                    }
                    // A crash can leave a removed entry's copied file behind, but never takes a kept one's.
                    if found.entries.flatMap(\.ownedFiles).contains(owned) || name == "set aside" {
                        #expect(crash.ownedFileExists("pin/owned.txt"), context)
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

    @Test func aHistoryReplacedJustBeforeASaveIsKept() async throws {
        for stored in ["nothing", "the old format", "the new format"] {
            let folder = try Folder(); defer { folder.remove() }
            if stored != "nothing" { try folder.writeWholeHistory(ClipboardHistoryState(entries: [text("old", time: 1)])) }
            if stored == "the new format" { try await folder.store().insert(text("converts the history", time: 2)) }
            let store = folder.store { step in
                if step == .indexStaged {
                    try folder.writeWholeHistory(ClipboardHistoryState(entries: [text("from an older build", time: 3)]))
                }
            }
            await #expect(throws: POSIXError.self, "\(stored)") { try await store.insert(text("new", time: 4)) }
            #expect(try await folder.store().load().entries.map(\.plainText) == ["from an older build"], "\(stored)")
        }
    }

    @Test func aFirstHistoryAnOlderBuildWritesDuringAChangeIsKept() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let change: @Sendable (inout ClipboardHistoryState) throws -> Void = { state in
            try folder.writeWholeHistory(ClipboardHistoryState(entries: [text("from an older build", time: 1)]))
            state.insert(text("new", time: 2))
        }
        await #expect(throws: POSIXError.self) { try await folder.store().update(change) }
        #expect(try await folder.store().load().entries.map(\.plainText) == ["from an older build"])
    }

    @Test func aConversionThatDoesNotReadBackLeavesTheOldFile() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let old = try folder.writeWholeHistory(variedHistory())
        let damages = Mutex(true)
        let store = folder.store { step in
            guard step == .indexStaged, damages.withLock({ $0 }) else { return }
            let file = try #require(folder.contentFiles().first { !$0.lastPathComponent.hasPrefix("staged-") })
            try Data("damaged".utf8).write(to: file)
        }
        await #expect(throws: DecodingError.self) { try await store.insert(text("new", time: 600)) }
        #expect(try folder.contents() == ["clipboard.json": old])
        damages.withLock { $0 = false }
        let saved = try await store.insert(text("new", time: 600))
        #expect(try await folder.store().load() == saved)
    }

    @Test func leftoversStayUntilTheHistoryIsFlushedAndASetAsideCanBeRead() async throws {
        let folder = try Folder(); defer { folder.remove() }
        try await folder.store().insert(text("kept", time: 1))
        let leftover = folder.url.appendingPathComponent("clipboard-content/staged-leftover")
        try Data("leftover".utf8).write(to: leftover)
        let flushes = Mutex(false)
        let store = folder.store { step in
            if step == .barrierFlush || step == .fullFlush, !flushes.withLock({ $0 }) { throw POSIXError(.EIO) }
        }
        _ = try await store.load()
        #expect(try folder.contains("leftover"), "The history isn't flushed yet")
        let blocker = folder.url.appendingPathComponent("clipboard-quarantine-folder.json")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        flushes.withLock { $0 = true }
        _ = try await store.load()
        #expect(try folder.contains("leftover"), "The set-aside history can't be read")
        try FileManager.default.removeItem(at: blocker)
        _ = try await store.load()
        #expect(try !folder.contains("leftover"), "The same store tries again")
    }

    @Test func aFailedBarrierNeedsAFullFlushInstead() async throws {
        let folder = try Folder(); defer { folder.remove() }
        try await folder.store().insert(text("stored", time: 1))
        let before = try folder.contents()
        let failing = Mutex<Set<ClipboardHistoryStep>>([.barrierFlush, .fullFlush])
        let store = folder.store { step in
            if failing.withLock({ $0.contains(step) }) { throw POSIXError(.ENOTSUP) }
        }
        await #expect(throws: POSIXError.self) { try await store.insert(text("new", time: 2)) }
        #expect(try folder.contents() == before)
        failing.withLock { $0 = [.barrierFlush] }
        let saved = try await store.insert(text("new", time: 2))
        #expect(try await folder.store().load() == saved)
    }

    @Test func settingAsideFailsWhenItsLastFlushDoes() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let isReplaced = Mutex(false)
        let store = folder.store { step in
            if step == .indexReplaced { isReplaced.withLock { $0 = true } }
            if step == .barrierFlush || step == .fullFlush, isReplaced.withLock({ $0 }) { throw POSIXError(.EIO) }
        }
        let clip = text("set aside", time: 1)
        let original = try await folder.store().insert(clip)
        await #expect(throws: POSIXError.self) { try await store.setAside() }
        #expect(try await ClipboardHistoryStore(url: #require(folder.setAsideCopies().first)).load() == original)
        isReplaced.withLock { $0 = false }
        try await store.setAside()
        #expect(try await folder.store().load() == ClipboardHistoryState())
    }

    // MARK: Changes from outside

    /// A link to itself makes the lookup fail without the file being missing.
    @Test func aHistoryThatCannotBeLookedUpIsNotAnEmptyOne() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let store = folder.store()
        let saved = try await store.insert(text("stored", time: 1))
        let index = try Data(contentsOf: folder.history)
        let content = try folder.contentFiles()
        for blocked in [folder.history, try #require(content.first)] {
            let bytes = try Data(contentsOf: blocked)
            try FileManager.default.removeItem(at: blocked)
            try FileManager.default.createSymbolicLink(at: blocked, withDestinationURL: blocked)
            for reader in [store, folder.store()] {
                await #expect(throws: POSIXError.self) { try await reader.load() }
                await #expect(throws: POSIXError.self) { try await reader.insert(text("new", time: 2)) }
                await #expect(throws: POSIXError.self) { try await reader.merge(ClipboardHistoryState()) }
                await #expect(throws: POSIXError.self) { try await reader.save(ClipboardHistoryState()) }
                if blocked == folder.history {
                    await #expect(throws: POSIXError.self) { try await reader.setAside() }
                }
                #expect(await reader.revision == nil)
            }
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: blocked.path) == blocked.path)
            try FileManager.default.removeItem(at: blocked)
            try bytes.write(to: blocked)
            #expect(try Data(contentsOf: folder.history) == index)
            #expect(try await store.load() == saved)
        }
    }

    /// Loading drops or merges entries that break a rule. Their files stay while the index names them.
    @Test func openingAHistoryWithEntriesItDropsRemovesNoFileItNames() async throws {
        for damage in ["duplicate ID", "removed entry", "over the limit"] {
            let folder = try Folder(); defer { folder.remove() }
            let count = damage == "over the limit" ? ClipboardHistoryState.limit : 2
            let clips = (0..<count).map { text("clip \($0)", time: Double($0 + 10)) }
            try await folder.store().merge(ClipboardHistoryState(entries: clips))
            let other = try Folder(); defer { other.remove() }
            try await other.store().insert(text("one more", time: 1))
            let extra = try #require(other.contentFiles().first)
            try FileManager.default.copyItem(at: extra, to: folder.url.appendingPathComponent("clipboard-content/\(extra.lastPathComponent)"))
            let extraEntries = try #require(other.index()["history"] as? [[String: Any]])
            try folder.editIndex { index in
                var history = try #require(index["history"] as? [[String: Any]]) + extraEntries
                var details = try #require(history[count]["details"] as? [String: Any])
                if damage == "duplicate ID" { details["id"] = clips[0].id.uuidString }
                history[count]["details"] = details
                index["history"] = history
                if damage == "removed entry" {
                    let id = try #require(details["id"] as? String)
                    let none: [Any] = [], removal: [Any] = [id, 1e9]
                    index["recentRemovals"] = ["tombstones": removal, "retentionTombstones": none, "unpinnedThrough": none]
                }
            }

            let before = try folder.contents()
            let first = try await folder.store().load()
            #expect(first.entries.count == count, "\(damage)")
            #expect(try folder.contents() == before, "\(damage)")
            let store = folder.store()
            #expect(try await store.load() == first, "\(damage)")
            let changed = try await store.insert(text("a change", time: 500))
            #expect(try await folder.store().load() == changed, "\(damage)")
            try folder.expectOnlyNamedContent("\(damage)")
            #expect(try folder.contentFiles().count == changed.entries.count, "\(damage)")
        }
    }

    /// Most volumes ignore case, so the files are still there under a folder name that differs only in case.
    @Test func openingAHistoryWithItsFolderInAnotherCaseRemovesNothing() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let saved = try await folder.store().insert(text("stored", time: 1))
        try folder.editIndex { $0["folder"] = "Clipboard-content" }
        let before = try folder.contents()
        guard FileManager.default.fileExists(atPath: folder.url.appendingPathComponent("Clipboard-content").path) else {
            await #expect(throws: DecodingError.self) { try await folder.store().load() }
            #expect(try folder.contents() == before)
            return
        }
        for _ in 0..<2 { #expect(try await folder.store().load() == saved) }
        #expect(try folder.contents() == before)
        let changed = try await folder.store().insert(text("a change", time: 2))
        #expect(try await folder.store().load() == changed)
        #expect(try folder.contentFiles().count == 2)
    }

    @Test func anIndexWithNamesThisAppNeverWritesIsRefused() async throws {
        let folder = try Folder(); defer { folder.remove() }
        try await folder.store().insert(text("stored", time: 1))
        let original = try Data(contentsOf: folder.history)
        let name = try #require(folder.contentFiles().first).lastPathComponent
        try Data(contentsOf: #require(folder.contentFiles().first)).write(to: folder.url.appendingPathComponent(name))
        let names = ["", "../\(name)", ".lock", String(name.dropLast()), name + "0"]
        var cases: [(key: String, value: String)] = ["", ".", "..", ".hidden", "a/b", "/clipboard-content"].map { ("folder", $0) }
        for name in names { cases += [("content", name), ("olderRemovals", name)] }
        for (key, value) in cases {
            try original.write(to: folder.history)
            try folder.editIndex { index in
                guard key == "content" else { index[key] = value; return }
                var history = try #require(index["history"] as? [[String: Any]])
                history[0]["content"] = value
                index["history"] = history
            }
            let before = try folder.contents()
            let isAccepted = Mutex(false)
            let store = folder.store { step in if step == .indexRead { isAccepted.withLock { $0 = true } } }
            await #expect(throws: DecodingError.self, "\(key) \(value)") { try await store.load() }
            await #expect(throws: DecodingError.self, "\(key) \(value)") { try await store.insert(text("new", time: 2)) }
            #expect(!isAccepted.withLock { $0 }, "\(key) \(value) was used to look for a file")
            #expect(try folder.contents() == before)
        }
    }

    @Test func olderRemovalsAreCheckedAndRewrittenWhenTheyChange() async throws {
        let folder = try Folder(); defer { folder.remove() }
        var dates = Dictionary(uniqueKeysWithValues: (0..<600).map { (UUID(), Date(timeIntervalSince1970: Double($0))) })
        try folder.writeWholeHistory(ClipboardHistoryState(entries: [text("kept", time: 9_000)], tombstones: dates))
        let store = folder.store()
        try await store.insert(text("converts the history", time: 9_001))
        func older() throws -> URL {
            let name = try #require(folder.index()["olderRemovals"] as? String)
            return folder.url.appendingPathComponent("clipboard-content/\(name)")
        }
        let first = try older(), good = try Data(contentsOf: first)

        for damaged in [Data(good.dropLast()), nil] {
            if let damaged { try damaged.write(to: first) } else { try FileManager.default.removeItem(at: first) }
            await #expect(throws: DecodingError.self) { try await folder.store().load() }
            await #expect(throws: DecodingError.self) { try await store.insert(text("new", time: 9_002)) }
        }
        try good.write(to: first)

        let changed = try #require(dates.keys.first)
        dates[changed] = Date(timeIntervalSince1970: 50_000)
        try await store.delete(id: changed, at: Date(timeIntervalSince1970: 50_000))
        #expect(try older() == first, "One change fits in the index")
        #expect(try await folder.store().load().tombstones == dates)

        for id in dates.keys.prefix(50) where id != changed { dates[id] = nil }
        try await store.save(ClipboardHistoryState(entries: [text("kept", time: 9_000)], tombstones: dates))
        #expect(try older() != first)
        #expect(try await folder.store().load().tombstones == dates)
        for id in dates.keys.prefix(200) { dates[id] = nil }
        try await store.save(ClipboardHistoryState(entries: [text("kept", time: 9_000)], tombstones: dates))
        #expect(try folder.index()["olderRemovals"] == nil)
        #expect(try await folder.store().load().tombstones == dates)
        try folder.expectOnlyNamedContent()
    }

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

    @Test func changingNothingWritesNoHistory() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let store = folder.store()
        _ = try await store.load()
        try await store.merge(ClipboardHistoryState())
        try await store.clearUnpinned()
        try await store.togglePinned(id: UUID())
        try await store.setAside()
        #expect(try folder.contents().isEmpty)

        let whole = try folder.writeWholeHistory(variedHistory())
        try await folder.store().merge(folder.store().load())
        #expect(try folder.contents() == ["clipboard.json": whole])
    }

    /// Clipboard sync skips its work while the revision stays the same.
    @Test func everyChangeMovesTheRevisionAndNothingElseDoes() async throws {
        let folder = try Folder(); defer { folder.remove() }
        let store = folder.store()
        let clip = text("clip", time: 1), other = text("other", time: 2)
        try await store.merge(ClipboardHistoryState(entries: [clip, other]))
        var shared = other; shared.hasBeenShared = true
        let changes: [(name: String, change: @Sendable (ClipboardHistoryStore) async throws -> Void)] = [
            ("copy", { try await $0.insert(text("new", time: 3)) }),
            ("repeat copy", { try await $0.insert(text("clip", time: 4)) }),
            ("pin", { try await $0.setPinned(true, id: clip.id) }),
            ("unpin", { try await $0.setPinned(false, id: clip.id) }),
            ("merge", { [shared] in try await $0.merge(ClipboardHistoryState(entries: [shared])) }),
            ("delete", { try await $0.delete(id: other.id) }),
            ("clear", { try await $0.clearUnpinned() }),
        ]
        for (name, change) in changes {
            let before = try #require(await store.revision, "\(name)")
            try await store.merge(store.load())
            #expect(await store.revision == before, "\(name)")
            try await change(store)
            let after = try #require(await store.revision, "\(name)")
            #expect(after != before, "\(name)")
            #expect(try await folder.store().loadWithRevision().1 == after, "\(name)")
        }
    }

    /// Two copies of the Mac app make their first changes at once.
    @Test func theFirstPinCopiesItsFileOnceWhateverAnotherStoreDoes() async throws {
        for round in 0..<30 {
            let deletes = !round.isMultiple(of: 2)
            let folder = try Folder(); defer { folder.remove() }
            let source = folder.url.appendingPathComponent("source.txt")
            try Data("bytes".utf8).write(to: source)
            let clip = entry(type: "public.file-url", data: Data(source.absoluteString.utf8), time: 1)
            try folder.writeWholeHistory(ClipboardHistoryState(entries: [clip]))

            let pinning = folder.store(), changing = folder.store()
            async let pinned = pinning.togglePinned(id: clip.id)
            async let changed = deletes ? changing.delete(id: clip.id) : changing.insert(text("another", time: 2))
            _ = try await (pinned, changed)
            #expect(try folder.ownedFolders().count == (deletes ? 0 : 1), "round \(round)")
            try await pinning.delete(id: clip.id)
            #expect(try folder.ownedFolders().isEmpty, "round \(round)")
        }
    }

    // MARK: Removed content

    /// Mac Undo writes the file back before it saves the entry. Another copy of the app can open then.
    @Test func openingAHistoryKeepsAFileThatUndoJustPutBack() async throws {
        let folder = try Folder(); defer { folder.remove() }
        var pin = text("pin", time: 1)
        pin.ownedFiles = [try folder.ownFile("pin/owned.txt", "owned bytes")]
        let store = folder.store()
        try await store.insert(pin)
        try await store.delete(id: pin.id)
        #expect(!folder.ownedFileExists("pin/owned.txt"))
        _ = try folder.ownFile("pin/owned.txt", "owned bytes")
        _ = try await folder.store().load()
        #expect(folder.ownedFileExists("pin/owned.txt"))
    }

    /// The two texts have the same length and look the same, but their bytes differ.
    @Test func textIsComparedByItsBytes() async throws {
        let folder = try Folder(); defer { folder.remove() }
        var clip = text("body", time: 1)
        clip.plainText = "\u{E9}e\u{301}"
        let store = folder.store()
        try await store.insert(clip)
        clip.plainText = "e\u{301}\u{E9}"
        clip.modifiedAt = Date(timeIntervalSince1970: 2)
        try await store.save(ClipboardHistoryState(entries: [clip]))
        let stored = try #require(try await folder.store().load().entries.first)
        #expect(Array(stored.plainText.utf8) == Array(clip.plainText.utf8))
    }

    @Test func aNewerEntryWithStoredContentUsesTheFileThatIsThere() async throws {
        let folder = try Folder(); defer { folder.remove() }
        func shared(_ fingerprint: String, time: Double) -> ClipboardEntry {
            ClipboardEntry(capturedAt: Date(timeIntervalSince1970: time), items: [ClipboardEntry.textPayload("shared")], payloadFingerprint: fingerprint)
        }
        let store = folder.store()
        try await store.insert(shared("first", time: 1))
        let file = try #require(folder.contentFiles().first)
        let before = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
        let saved = try await store.insert(shared("second", time: 2))
        #expect(saved.entries.map(\.payloadFingerprint) == ["second", "first"])
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int == before)
        let reads = await store.traffic.filesRead
        #expect(try await store.load() == saved)
        #expect(await store.traffic.filesRead == reads)
        #expect(try await store.revision == folder.store().loadWithRevision().1)
    }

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

    @Test func aDamagedHistoryCanBeSetAsideAndKeepsTheFilesItNames() async throws {
        for isMissing in [false, true] {
            let folder = try Folder(); defer { folder.remove() }
            let store = folder.store()
            try await store.insert(text("damaged", time: 1))
            let damaged = try #require(folder.contentFiles().first)
            try await store.insert(text("whole", time: 2))
            let whole = try #require(folder.contentFiles().first { $0.lastPathComponent != damaged.lastPathComponent })
            if isMissing { try FileManager.default.removeItem(at: damaged) } else { try Data("damaged".utf8).write(to: damaged) }
            let index = try Data(contentsOf: folder.history), bytes = try Data(contentsOf: whole)

            try await store.setAside()
            #expect(try await folder.store().load() == ClipboardHistoryState())
            try await store.insert(text("afterwards", time: 3))
            #expect(try Data(contentsOf: #require(folder.setAsideCopies().first)) == index)
            #expect(try Data(contentsOf: whole) == bytes)
            #expect(FileManager.default.fileExists(atPath: damaged.path) != isMissing)
        }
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

    func index() throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: history)) as? [String: Any])
    }
    func editIndex(_ edit: (inout [String: Any]) throws -> Void) throws {
        var index = try self.index()
        try edit(&index)
        try JSONSerialization.data(withJSONObject: index).write(to: history)
    }

    func ownFile(_ path: String, _ value: String) throws -> ClipboardOwnedFile {
        let file = ClipboardOwnedFile(name: URL(fileURLWithPath: path).lastPathComponent, relativePath: path)
        try ClipboardFileStore(rootURL: url.appendingPathComponent("ClipboardFiles")).importOwnedFile(file, data: Data(value.utf8))
        return file
    }
    func ownedFolders() throws -> [String] {
        let root = url.appendingPathComponent("ClipboardFiles").path
        guard FileManager.default.fileExists(atPath: root) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: root)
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
