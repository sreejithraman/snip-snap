import AppKit
import SnipSnapCore
import XCTest
@testable import SnipSnap
@testable import SnipSnapCloud
@testable import SnipSnapPersistence

final class ClipboardDiagnosticProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [AppDiagnosticEvent] = []

    var recorder: AppDiagnosticRecorder {
        AppDiagnosticRecorder { [self] event in
            lock.withLock { storedEvents.append(event) }
        }
    }

    var events: [AppDiagnosticEvent] {
        lock.withLock { storedEvents }
    }
}

struct ClipboardSyncTestFailure: Error {}

/// The saved-snips namespace key the app passes as the clipboard generation, for a new sync
/// generation in one account.
func clipboardSyncGeneration(account: String = "account-A") -> String {
    let generation = UUID()
    let value = generation.uuidString.lowercased()
    let namespace = ICloudSyncNamespaceBinding(
        scope: "private",
        accountLineage: account,
        generation: generation,
        zones: [
            ICloudSyncZoneBinding(name: "snips-\(value)", ownerName: "_defaultOwner"),
            ICloudSyncZoneBinding(name: "payloads-\(value)", ownerName: "_defaultOwner"),
        ]
    )
    return SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: namespace)!.rawValue
}

/// The sync generation the app reports; a test changes it to adopt a new one.
@MainActor
final class ClipboardSyncGenerationSource {
    var current: String
    /// Each sync run, and each retry after a set-aside, asks once.
    private(set) var requestCount = 0

    init(_ current: String) {
        self.current = current
    }

    func generation() async -> String? {
        requestCount += 1
        return current
    }
}

/// Whether the app reports main sync on; a test turns it off to stop debounced syncs.
@MainActor
final class ClipboardMainSyncSwitch {
    var isOn = true
}

/// Holds the first upload, if asked, until the test resumes it; a cancelled run then uploads nothing.
actor ClipboardHeldUploadCloud: ClipboardCloudTransport {
    private var snapshot = ClipboardCloudSnapshot()
    private var holdsNextSave: Bool
    private var heldSave: CheckedContinuation<Void, Never>?

    init(holdsFirstUpload: Bool = true) {
        holdsNextSave = holdsFirstUpload
    }

    var uploadedEntryIDs: Set<UUID> { Set(snapshot.entries.keys) }
    var uploadedTombstoneIDs: Set<UUID> { Set(snapshot.tombstones.keys) }

    /// Waits for the upload to be held. On timeout it stops holding, so no later upload hangs.
    func uploadHeld(within timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while heldSave == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if heldSave == nil { holdsNextSave = false }
        return heldSave != nil
    }

    func resumeUpload() {
        heldSave?.resume()
        heldSave = nil
    }

    func fetch() -> ClipboardCloudSnapshot { snapshot }

    func save(_ incoming: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation) async throws {
        if holdsNextSave {
            holdsNextSave = false
            await withCheckedContinuation { heldSave = $0 }
        }
        try cancellation.check()
        snapshot = incoming
    }

}

/// Holds a step of a clipboard binding reset, fails one once, or holds a step and then fails it.
@MainActor
final class ClipboardBindingResetGate {
    private var holdsStep: ClipboardBindingResetStep?
    private var failsStep: ClipboardBindingResetStep?
    private var heldStep: CheckedContinuation<Void, Never>?

    init(holding step: ClipboardBindingResetStep? = nil, failingOnce failure: ClipboardBindingResetStep? = nil) {
        holdsStep = step
        failsStep = failure
    }

    func reach(_ step: ClipboardBindingResetStep) async throws {
        if step == holdsStep {
            holdsStep = nil
            await withCheckedContinuation { heldStep = $0 }
        }
        if step == failsStep {
            failsStep = nil
            throw ClipboardSyncTestFailure()
        }
    }

    /// Waits for the step to be held. On timeout it stops holding, so no later reset hangs.
    func stepHeld(within timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while heldStep == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if heldStep == nil { holdsStep = nil }
        return heldStep != nil
    }

    func release() {
        heldStep?.resume()
        heldStep = nil
    }
}

/// A history synced under its first sync generation, whose app now reports the second.
struct ClipboardGenerationFixture {
    let history: ClipboardHistory
    let pasteboard: NSPasteboard
    let historyDirectory: URL
    let bindingURL: URL
    let firstGeneration: String
    let secondGeneration: String
    let secondCloud: ClipboardHeldUploadCloud
    let generationSource: ClipboardSyncGenerationSource
    let mainSync: ClipboardMainSyncSwitch
}

@MainActor
final class ClipboardHistoryTests: XCTestCase {
    func makeContext(
        persistedEntries: [ClipboardEntry] = [],
        diagnostics: AppDiagnosticRecorder = AppDiagnosticRecorder.live,
        capture: (generalPasteboard: Bool, conversion: ClipboardEntryConversion)? = nil
    ) throws -> (
        history: ClipboardHistory,
        pasteboard: NSPasteboard,
        storeURL: URL,
        defaults: UserDefaults
    ) {
        let pasteboard = NSPasteboard(
            name: .init("world.sree.snipsnap.clipboard-tests.\(UUID().uuidString)")
        )
        let suite = "Snip SnapClipboardTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Snip SnapClipboardTests-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("clipboard.json")
        if !persistedEntries.isEmpty {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // The object format the shipped store writes; it no longer reads a bare entry array.
            try JSONEncoder().encode(ClipboardHistoryState(entries: persistedEntries))
                .write(to: storeURL, options: .atomic)
        }
        addTeardownBlock {
            pasteboard.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let history = capture.map { capture in
            ClipboardHistory(
                pasteboard: pasteboard,
                defaults: defaults,
                storeURL: storeURL,
                diagnostics: diagnostics,
                generalPasteboardName: capture.generalPasteboard ? pasteboard.name : .general,
                convertEntry: capture.conversion
            )
        } ?? ClipboardHistory(
            pasteboard: pasteboard,
            defaults: defaults,
            storeURL: storeURL,
            diagnostics: diagnostics
        )
        return (
            history,
            pasteboard,
            storeURL,
            defaults
        )
    }

    /// A context whose store folder exists, for tests that write source files beside the store.
    func makeContextWithStoreDirectory() throws -> (
        context: (history: ClipboardHistory, pasteboard: NSPasteboard, storeURL: URL, defaults: UserDefaults),
        directory: URL
    ) {
        let context = try makeContext()
        let directory = context.storeURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (context, directory)
    }

    func clipboardEntry(_ text: String) -> ClipboardEntry {
        ClipboardEntry(
            sourceApplication: "Tests",
            items: [
                ClipboardPayloadItem(
                    representations: [
                        ClipboardRepresentation(
                            type: NSPasteboard.PasteboardType.string.rawValue,
                            data: Data(text.utf8)
                        )
                    ]
                )
            ]
        )
    }

    func clipboardEntry(_ text: String, byteCount: Int) -> ClipboardEntry {
        let textData = Data(text.utf8)
        return ClipboardEntry(
            sourceApplication: "Tests",
            items: [
                ClipboardPayloadItem(
                    representations: [
                        ClipboardRepresentation(
                            type: NSPasteboard.PasteboardType.string.rawValue,
                            data: textData
                        ),
                        ClipboardRepresentation(
                            type: NSPasteboard.PasteboardType.png.rawValue,
                            data: Data(repeating: 0, count: max(byteCount - textData.count, 0))
                        )
                    ]
                )
            ]
        )
    }

    /// Starts a sync that adopts a new generation over `entries` and waits until `gate` holds it
    /// after the stored history is cleared.
    func syncHeldAtHistoryCleared(
        syncing entries: [ClipboardEntry],
        gate: ClipboardBindingResetGate,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> (fixture: ClipboardGenerationFixture, run: Task<Void, Never>) {
        let fixture = try await makeHistoryAdoptingANewSyncGeneration(
            syncing: entries, resetStep: { try await gate.reach($0) }
        )
        let history = fixture.history
        let run = Task { await history.syncNow() }
        let held = await gate.stepHeld()
        XCTAssertTrue(held, "The set-aside never cleared the stored history", file: file, line: line)
        return (fixture, run)
    }

    /// Syncs `older` under a first sync generation, then has the app report a second one.
    func makeHistoryAdoptingANewSyncGeneration(
        syncing older: [ClipboardEntry],
        diagnostics: AppDiagnosticRecorder = AppDiagnosticRecorder.live,
        resetStep: @escaping @MainActor (ClipboardBindingResetStep) async throws -> Void = { _ in }
    ) async throws -> ClipboardGenerationFixture {
        let firstGeneration = clipboardSyncGeneration()
        let secondGeneration = clipboardSyncGeneration()
        let firstCloud = ClipboardHeldUploadCloud(holdsFirstUpload: false)
        let secondCloud = ClipboardHeldUploadCloud(holdsFirstUpload: false)
        let context = try makeContext(diagnostics: diagnostics)
        let history = context.history
        let historyDirectory = context.storeURL.deletingLastPathComponent()
        let syncRoot = historyDirectory.appendingPathComponent("SyncMode", isDirectory: true)
        let service = ClipboardCloudSyncService(
            store: history.sharedStore, syncRootURL: syncRoot,
            makeTransport: { $0 == firstGeneration ? firstCloud : secondCloud },
            resetStep: resetStep
        )
        let source = ClipboardSyncGenerationSource(firstGeneration)
        let mainSync = ClipboardMainSyncSwitch()
        history.configureSync(
            containerIdentifier: "iCloud.org.example.snipsnap",
            rootURL: syncRoot,
            mainEnabled: { mainSync.isOn },
            generation: { await source.generation() },
            makeCloudService: { _, _, _ in service }
        )
        for entry in older { try await history.sharedStore.insert(entry) }
        history.setSyncEnabled(true)
        // Drops the debounced request, so each syncNow is the test's own run.
        history.stopSync()
        await history.syncNow()
        let firstUpload = await firstCloud.uploadedEntryIDs
        XCTAssertEqual(firstUpload, Set(older.map(\.id)))
        XCTAssertEqual(Set(history.entries.map(\.id)), Set(older.map(\.id)))
        source.current = secondGeneration
        return ClipboardGenerationFixture(
            history: history,
            pasteboard: context.pasteboard,
            historyDirectory: historyDirectory,
            bindingURL: syncRoot.appendingPathComponent("clipboard-account-binding.json"),
            firstGeneration: firstGeneration,
            secondGeneration: secondGeneration,
            secondCloud: secondCloud,
            generationSource: source,
            mainSync: mainSync
        )
    }

    /// The history set aside beside the active one, which must be the only one.
    func onlySetAsideHistory(in fixture: ClipboardGenerationFixture) async throws -> ClipboardHistoryState {
        let histories = try await setAsideHistories(in: fixture)
        XCTAssertEqual(histories.count, 1)
        return try XCTUnwrap(histories.first)
    }

    /// Every history set aside beside the active one. Each set-aside keeps its own file.
    func setAsideHistories(in fixture: ClipboardGenerationFixture) async throws -> [ClipboardHistoryState] {
        try await setAsideHistories(in: fixture.historyDirectory)
    }

    func setAsideHistories(in historyDirectory: URL) async throws -> [ClipboardHistoryState] {
        let files = try FileManager.default
            .contentsOfDirectory(at: historyDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("clipboard-quarantine-") }
        var histories: [ClipboardHistoryState] = []
        for file in files { histories.append(try await ClipboardHistoryStore(url: file).load()) }
        return histories
    }

    /// Copies `text` while saves fail, so the captured entry is only in memory.
    func captureWhileSavesFail(_ text: String, in fixture: ClipboardGenerationFixture) async throws -> ClipboardEntry {
        try failSaves(at: fixture.history.sharedStore.url)
        let copy = try await capture(text, in: fixture)
        XCTAssertNotNil(fixture.history.persistenceError)
        return copy
    }

    /// Makes every store save fail: a directory stands where the store file was.
    func failSaves(at storeURL: URL) throws {
        try FileManager.default.moveItem(at: storeURL, to: storeURL.appendingPathExtension("kept"))
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: false)
    }

    /// Undoes `failSaves(at:)`, putting the store file back.
    func restoreSaves(at storeURL: URL) throws {
        try FileManager.default.removeItem(at: storeURL)
        try FileManager.default.moveItem(at: storeURL.appendingPathExtension("kept"), to: storeURL)
    }

    /// Copies `text` and returns the entry the history captured from it.
    func capture(_ text: String, in fixture: ClipboardGenerationFixture) async throws -> ClipboardEntry {
        writeText(text, to: fixture.pasteboard)
        fixture.history.poll()
        await fixture.history.waitForPendingCapture()
        await fixture.history.flushPersistence()
        return try XCTUnwrap(fixture.history.entries.first { $0.text == text })
    }

    // `@nonobjc`: as an internal async XCTestCase method, emit-module rejects the non-escaping `condition`.
    @nonobjc func waitUntil(
        timeout: Duration = .seconds(5),
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    func writeText(_ text: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.setString(text, forType: .string))
    }

    func writeFileURLs(_ urls: [URL], to pasteboard: NSPasteboard) {
        let items = urls.map { url -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            return item
        }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects(items))
    }
}
