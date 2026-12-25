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
    func loadedModel(over library: any SnipLibrary) async -> AppModel {
        let model = AppModel(library: library, defaults: defaults(), userActions: userActions(for: library))
        await model.reload()
        return model
    }

    func userActions(for library: any SnipLibrary) -> DirectSnipLibraryUserActions {
        DirectSnipLibraryUserActions(
            library: library,
            previewBackupImport: { backupURL, target in
                try await SnipLibraryImport.preview(backupURL: backupURL, target: target)
            }
        )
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

actor GatedDiscardUserActions: SnipLibraryUserActions {
    private let base: any SnipLibraryUserActions
    private var discardStarted = false
    private var discardContinuation: CheckedContinuation<Void, Never>?

    init(base: any SnipLibraryUserActions) {
        self.base = base
    }

    func performWithResult(
        sortedBy sortMode: SnipSortMode,
        decide: @escaping SnipLibraryDecision
    ) async throws -> SnipLibraryCommandResult {
        try await base.performWithResult(sortedBy: sortMode, decide: decide)
    }

    func deleteWithResult(
        ids: Set<UUID>,
        token: UUID,
        expectation: SnipLibraryExpectation?,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryCommandResult {
        try await base.deleteWithResult(ids: ids, token: token, expectation: expectation, sortedBy: sortMode)
    }

    func restoreDeletion(
        token: UUID,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate? {
        try await base.restoreDeletion(token: token, sortedBy: sortMode)
    }

    func discardDeletion(token: UUID, sortedBy sortMode: SnipSortMode) async {
        discardStarted = true
        await withCheckedContinuation { discardContinuation = $0 }
        await base.discardDeletion(token: token, sortedBy: sortMode)
    }

    func previewImport(backupURL: URL) async throws -> SnipImportPreview {
        try await base.previewImport(backupURL: backupURL)
    }

    func applyImport(
        _ preview: SnipImportPreview,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipImportResult {
        try await base.applyImport(preview, sortedBy: sortMode)
    }

    func waitUntilDiscardStarts() async {
        while !discardStarted { await Task.yield() }
    }

    func resumeDiscard() {
        discardContinuation?.resume()
        discardContinuation = nil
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
