import XCTest
import SnipSnapCore
@testable import SnipSnap
@testable import SnipSnapPersistence

final class AppModelTests: StoreBackedTestCase {
    @MainActor
    func testInitialLoadRestoresSavedListAndSnips() async {
        let list = SnipList(id: UUID(), name: "Work", systemImage: "folder", position: 1)
        let snip = Snip(content: "Saved before launch", origin: .quickEntry, listID: list.id)
        let settings = defaults()
        settings.set(list.id.uuidString, forKey: AppModel.activeListDefaultsKey)
        let model = AppModel(
            library: InMemorySnipLibrary(snips: [snip], lists: [.inbox, list]),
            defaults: settings
        )

        await model.waitForInitialLoad()

        XCTAssertEqual(model.activeList, list)
        XCTAssertEqual(model.filteredSnips, [snip])
    }

    @MainActor
    func testAppearanceDefaultsToSystemAndPersistsAChoice() throws {
        let repository = try JSONSnipLibrary(fileURL: storeURL())
        let defaults = defaults()
        var model: AppModel? = AppModel(library: repository, defaults: defaults)

        XCTAssertEqual(model?.appearance, .system)

        model?.setAppearance(.dark)
        XCTAssertEqual(defaults.string(forKey: AppModel.appearanceDefaultsKey), "dark")

        model = AppModel(library: repository, defaults: defaults)
        XCTAssertEqual(model?.appearance, .dark)
    }

    @MainActor
    func waitUntil(
        timeout: Duration = .seconds(1),
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    /// Loads a model that reads and acts through `library` directly.
    @MainActor
    func loadedModel(over library: any SnipLibrary) async throws -> AppModel {
        let model = AppModel(
            library: library, defaults: defaults(), clipboardHistory: try privateClipboardHistory(),
            previewBackupImport: previewBackupImport
        )
        await model.reload()
        return model
    }

    /// Attachment cleanup waits while the clipboard holds a file, so a test that expects one can't
    /// use the developer's clipboard.
    @MainActor
    func privateClipboardHistory() throws -> ClipboardHistory {
        ClipboardHistory(
            pasteboard: NSPasteboard(name: .init("SnipSnapTests-private-\(UUID())")),
            defaults: defaults(),
            storeURL: try storeURL().deletingLastPathComponent().appendingPathComponent("clipboard.json")
        )
    }

    var previewBackupImport: SnipBackupImportPreviewer {
        { backupURL, target in
            try await SnipLibraryImport.preview(backupURL: backupURL, target: target)
        }
    }
}

final class MacDiagnosticRecorderProbe: @unchecked Sendable {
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

/// Pauses one attachment cleanup, such as the one that ends an Undo window.
actor GatedPruneLibrary: SnipLibrary {
    private let base: any SnipLibrary
    private var holdsNextPrune = false
    private var pruneStarted = false
    private var pruneContinuation: CheckedContinuation<Void, Never>?

    init(base: any SnipLibrary) {
        self.base = base
    }

    func snapshot(sortedBy sortMode: SnipSortMode) async -> SnipLibrarySnapshot {
        await base.snapshot(sortedBy: sortMode)
    }

    func checkedSnapshot(sortedBy sortMode: SnipSortMode) async throws -> SnipLibrarySnapshot {
        try await base.checkedSnapshot(sortedBy: sortMode)
    }

    func perform(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate {
        if case .pruneAttachments = command, holdsNextPrune {
            holdsNextPrune = false
            pruneStarted = true
            await withCheckedContinuation { pruneContinuation = $0 }
        }
        return try await base.perform(command, sortedBy: sortMode)
    }

    func holdNextPrune() { holdsNextPrune = true }

    func waitUntilPruneStarts() async {
        while !pruneStarted { await Task.yield() }
    }

    func resumePrune() {
        pruneContinuation?.resume()
        pruneContinuation = nil
    }
}

actor PausingPasteboardExportPreparer {
    private let returnsNonCancellationError: Bool
    private let throwsAfterRelease: Bool
    private var callCount = 0
    private var preparationStarted = false
    private var isReleased = false
    private var observedCancellation = false

    init(
        returnsNonCancellationError: Bool = false,
        throwsAfterRelease: Bool = false
    ) {
        self.returnsNonCancellationError = returnsNonCancellationError
        self.throwsAfterRelease = throwsAfterRelease
    }

    func prepare(text: String, attachmentURLs: [URL]) async throws -> SnipPasteboardExport {
        callCount += 1
        if callCount == 1 {
            preparationStarted = true
            while !isReleased, !Task.isCancelled {
                await Task.yield()
            }
            if Task.isCancelled {
                observedCancellation = true
                if returnsNonCancellationError {
                    throw CocoaError(.fileReadUnknown)
                }
            }
            if throwsAfterRelease {
                throw CocoaError(.fileReadUnknown)
            }
        }
        return try await SnipPasteboardExport.preparingClipboardExport(
            text: text,
            attachmentURLs: attachmentURLs
        )
    }

    func waitUntilPreparationStarts() async {
        while !preparationStarted {
            await Task.yield()
        }
    }

    func release() {
        isReleased = true
    }

    func didObserveCancellation() -> Bool {
        observedCancellation
    }

    func waitUntilCancellationIsObserved() async {
        while !observedCancellation {
            await Task.yield()
        }
    }
}
