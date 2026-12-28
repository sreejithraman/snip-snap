import AppKit
import SnipSnapCore
import SnipSnapCloud
import SnipSnapPersistence
import Foundation
import UniformTypeIdentifiers

extension ClipboardEntry {
    @MainActor
    func write(to pasteboard: NSPasteboard, asPlainText: Bool, ifChangeCountIs changeCount: Int) -> Int? {
        guard pasteboard.changeCount == changeCount else { return nil }
        let previous = PasteboardSnapshotStore.snapshot(pasteboard)
        let pasteboardItems: [NSPasteboardItem]
        if asPlainText {
            let item = NSPasteboardItem()
            guard supportsPlainText, item.setString(plainText, forType: .string) else { return nil }
            pasteboardItems = [item]
        } else {
            guard let original = originalPasteboardItems() else { return nil }
            pasteboardItems = original
        }
        guard pasteboard.changeCount == changeCount else { return nil }
        let writeCount = pasteboard.clearContents()
        guard pasteboard.writeObjects(pasteboardItems) else {
            if let previous {
                _ = PasteboardSnapshotStore.restore(previous, to: pasteboard, ifChangeCountIs: writeCount)
            }
            return nil
        }
        return writeCount
    }

    @MainActor
    private func originalPasteboardItems() -> [NSPasteboardItem]? {
        var pasteboardItems: [NSPasteboardItem] = []
        for payload in items {
            let item = NSPasteboardItem()
            for representation in payload.representations {
                guard item.setData(
                    representation.data,
                    forType: NSPasteboard.PasteboardType(representation.type)
                ) else { return nil }
            }
            pasteboardItems.append(item)
        }
        let hasRTFD = items.contains { payload in
            payload.representations.contains {
                $0.type == NSPasteboard.PasteboardType.rtfd.rawValue
            }
        }
        if !hasRTFD,
           let primaryIndex = items.firstIndex(where: {
               Self.extractMacAttributedText(from: $0) != nil
           }),
           let primaryText = Self.extractMacAttributedText(from: items[primaryIndex]) {
            let primary = pasteboardItems[primaryIndex]
            let readableFiles = fileURLs.filter { url in
                guard FileManager.default.isReadableFile(atPath: url.path),
                      let values = try? url.resourceValues(forKeys: [
                        .isRegularFileKey,
                        .isSymbolicLinkKey
                      ]) else { return false }
                return values.isRegularFile == true && values.isSymbolicLink != true
            }
            SnipPasteboardExport.addDeferredRichText(
                to: primary,
                attributedText: primaryText,
                attachmentURLs: readableFiles
            )
        }
        return pasteboardItems
    }

    @MainActor
    fileprivate static func extractMacText(from items: [ClipboardPayloadItem]) -> String {
        items.compactMap(extractMacText(from:))
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
    }

    @MainActor
    private static func extractMacText(from item: ClipboardPayloadItem) -> String? {
        if let value = item.representations.first(where: {
            $0.type == NSPasteboard.PasteboardType.string.rawValue
        }), let string = String(data: value.data, encoding: .utf8) {
            return string
        }
        return extractMacAttributedText(from: item)?.string
    }

    @MainActor
    private static func extractMacAttributedText(
        from item: ClipboardPayloadItem
    ) -> NSAttributedString? {
        for (type, documentType) in [
            (NSPasteboard.PasteboardType.rtf.rawValue, NSAttributedString.DocumentType.rtf),
            (NSPasteboard.PasteboardType.rtfd.rawValue, .rtfd),
            (NSPasteboard.PasteboardType.html.rawValue, .html)
        ] {
            guard let value = item.representations.first(where: { $0.type == type }),
                  let attributed = try? NSAttributedString(
                    data: value.data,
                    options: [.documentType: documentType],
                    documentAttributes: nil
                  ) else { continue }
            return documentType == .rtfd
                ? attributed.removingAttachments
                : attributed
        }
        if let value = item.representations.first(where: {
            $0.type == NSPasteboard.PasteboardType.string.rawValue
        }), let string = String(data: value.data, encoding: .utf8) {
            return NSAttributedString(string: string)
        }
        return nil
    }

}

private extension NSAttributedString {
    var removingAttachments: NSAttributedString {
        let text = NSMutableAttributedString(attributedString: self)
        var ranges: [NSRange] = []
        text.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: text.length)
        ) { value, range, _ in
            guard value != nil else { return }
            ranges.append(range)
        }
        for range in ranges.reversed() {
            text.deleteCharacters(in: range)
        }
        return text
    }
}

struct ClipboardSnipMaterialization: Sendable {
    let text: String
    let source: SnipSource?
    let fileURLs: [URL]
    let temporaryURLs: [URL]

    func removeTemporaryFiles() {
        for url in temporaryURLs {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

extension ClipboardEntry {
    func materializeForSnip(in directory: URL = FileManager.default.temporaryDirectory) throws
        -> ClipboardSnipMaterialization {
        var urls = fileURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
        var temporaryURLs: [URL] = []
        do {
            for image in standaloneImageRepresentations {
                let fileExtension = UTType(image.type)?.preferredFilenameExtension ?? "png"
                let url = directory
                    .appendingPathComponent("Snip Snap-\(UUID().uuidString).\(fileExtension)")
                try image.data.write(to: url)
                urls.append(url)
                temporaryURLs.append(url)
            }
        } catch {
            for url in temporaryURLs { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        return ClipboardSnipMaterialization(
            text: text,
            source: sourceApplication.map {
                SnipSource(applicationName: $0, windowTitle: nil, url: nil)
            },
            fileURLs: urls,
            temporaryURLs: temporaryURLs
        )
    }
}



private final class ClipboardPollingTimer: @unchecked Sendable {
    var timer: Timer?

    deinit {
        timer?.invalidate()
    }
}

private struct ClipboardCaptureSnapshot: Sendable {
    let items: [ClipboardPayloadItem]
    let plainText: String

    var byteCount: Int {
        items.flatMap(\.representations).reduce(0) { $0 + $1.data.count }
    }
}

@MainActor
private final class ClipboardCaptureReader {
    private let pasteboardName: NSPasteboard.Name

    init(pasteboardName: NSPasteboard.Name) {
        self.pasteboardName = pasteboardName
    }

    func capture(changeCount: Int, excluding applications: [String: String]) -> ClipboardCaptureSnapshot? {
        let pasteboard = NSPasteboard(name: pasteboardName)
        guard pasteboard.changeCount == changeCount,
              let pasteboardItems = pasteboard.pasteboardItems,
              !pasteboardItems.isEmpty,
              !pasteboardItems.contains(where: { Self.shouldIgnore($0.types) }) else { return nil }
        if !applications.isEmpty {
            let source = NSPasteboard.PasteboardType("org.nspasteboard.source")
            for item in pasteboardItems where item.types.contains(source) {
                if let id = item.string(forType: source), applications[id] != nil { return nil }
            }
        }
        var remainingBytes = ClipboardHistoryState.entryByteLimit
        let items = pasteboardItems.compactMap { pasteboardItem -> ClipboardPayloadItem? in
            let representations = Self.supportedTypes(in: pasteboardItem).compactMap {
                type -> ClipboardRepresentation? in
                guard remainingBytes > 0,
                      let data = pasteboardItem.data(forType: type),
                      data.count <= ClipboardHistoryState.representationByteLimit,
                      data.count <= remainingBytes else { return nil }
                remainingBytes -= data.count
                return ClipboardRepresentation(type: type.rawValue, data: data)
            }
            return representations.isEmpty ? nil : ClipboardPayloadItem(representations: representations)
        }
        guard pasteboard.changeCount == changeCount, !items.isEmpty else { return nil }
        return ClipboardCaptureSnapshot(
            items: items,
            plainText: ClipboardEntry.extractMacText(from: items)
        )
    }

    private static func supportedTypes(in item: NSPasteboardItem) -> [NSPasteboard.PasteboardType] {
        guard !item.types.contains(SnipPasteboardMarkdownFile.privateType) else { return [] }
        let supported: [NSPasteboard.PasteboardType] = [
            .string, .rtf, .rtfd, .html, .fileURL, .png, .tiff,
            .init(UTType.jpeg.identifier), .init(UTType.heic.identifier)
        ]
        return supported.filter(item.types.contains)
    }

    private static func shouldIgnore(_ types: [NSPasteboard.PasteboardType]) -> Bool {
        let ignored = [
            "org.nspasteboard.TransientType",
            "org.nspasteboard.ConcealedType",
            "org.nspasteboard.AutoGeneratedType",
            "com.agilebits.onepassword",
            "com.1password"
        ]
        return types.contains { type in ignored.contains { type.rawValue.contains($0) } }
    }
}

/// A pause or suppression hold ends any attempt, and only the current attempt can insert an entry.
private enum ClipboardCapture {
    /// Leaving the hold accepts the pasteboard as it is then, so changes made while held stay out.
    case held(ClipboardCaptureHolds)
    case watching(handledChangeCount: Int)
    case capturing(ClipboardCaptureAttempt)

    var isPaused: Bool {
        guard case .held(let holds) = self else { return false }
        return holds.isPaused
    }

    var attemptID: UUID? {
        guard case .capturing(let attempt) = self else { return nil }
        return attempt.id
    }
}

private struct ClipboardCaptureHolds {
    var isPaused: Bool
    var suppressions: Set<UUID> = []

    var isReleased: Bool { !isPaused && suppressions.isEmpty }
}

private struct ClipboardCaptureAttempt {
    enum Stage {
        case awaitingRead(handledChangeCount: Int)
        case converting
    }

    let id: UUID
    let changeCount: Int
    var stage: Stage
    let task: Task<Void, Never>

    var handledChangeCount: Int {
        switch stage {
        case .awaitingRead(let handledChangeCount): handledChangeCount
        case .converting: changeCount
        }
    }
}

/// Only the current run can change history or report an error.
private enum ClipboardSyncPhase: Equatable {
    case disabled
    case idle
    case syncing(id: UUID)
}

/// A set-aside is queued or running. Captures wait for the history that follows it, and
/// retired history takes no edit.
private enum ClipboardHistoryHandoff: Equatable {
    case none
    case settingAside(id: UUID, isRetired: Bool, captures: [ClipboardEntry])
}

/// Stays scheduled through the run it starts, so requests made meanwhile are absorbed.
private enum ClipboardSyncRequest {
    case idle(lastRequestedAt: Date)
    case scheduled(id: UUID, requestedAt: Date, task: Task<Void, Never>)

    var lastRequestedAt: Date {
        switch self {
        case .idle(let lastRequestedAt): lastRequestedAt
        case .scheduled(_, let requestedAt, _): requestedAt
        }
    }
}

/// Builds a clipboard entry off the main actor.
typealias ClipboardEntryConversion = @Sendable (
    _ build: @escaping @Sendable () -> ClipboardEntry
) async -> ClipboardEntry

enum ClipboardWriteOrigin {
    case history, merge
}

/// What Undo needs to bring deleted Clipboard entries back.
struct ClipboardDeletion {
    let entries: [ClipboardEntry]
    let files: [(ClipboardOwnedFile, Data)]
}

@MainActor
final class ClipboardHistory: ObservableObject {
    nonisolated static let backgroundProcessingThreshold = 256 * 1_024

    @Published private(set) var entries: [ClipboardEntry] = []
    var isPaused: Bool { capture.isPaused }
    static let historyLimits = [10, 25, 50, ClipboardHistoryState.limit]
    private static let historyLimitKey = "clipboardHistoryLimit"
    @Published private(set) var historyLimit: Int
    private static let imageSearchKey = "clipboardImageSearch"
    @Published private(set) var imageSearchEnabled: Bool
    private let imageIndex: ClipboardImageIndex
    private var searchTask: Task<Void, Never>?
    private var lastSearch: (query: String, options: ClipboardViewOptions, results: ClipboardSearchResults)?
    @Published private(set) var excludedApplications: [String: String]
    @Published private var skipAfterChangeCount: Int?
    var skipsNextCopy: Bool { skipAfterChangeCount != nil }
    var recordsMergedText: Bool {
        !isCaptureHeld && !skipsNextCopy && Bundle.main.bundleIdentifier.flatMap { excludedApplications[$0] } == nil
    }
    private let frontmostApplication: () -> (id: String?, name: String?)
    private nonisolated(unsafe) var deactivationObserver: NSObjectProtocol?
    private static let exclusionsKey = "clipboardExcludedApplications"
    @Published private(set) var persistenceError: String?
    var clipboardSyncEnabled: Bool { syncPhase != .disabled }
    var isSyncing: Bool {
        if case .syncing = syncPhase { true } else { false }
    }
    @Published private(set) var filePreviewRevision = 0
    @Published private(set) var syncError: String?
    @Published private(set) var pendingUploadIDs: Set<UUID> = [] {
        didSet { defaults.set(pendingUploadIDs.map(\.uuidString), forKey: "clipboardPendingUploadIDs") }
    }
    private var cloudService: ClipboardCloudSyncService?
    /// The entries in the last history the service returned, which an unchanged pass confirms again.
    private var syncedEntryIDs: Set<UUID> = []
    var cloudChecksAccount: Bool { cloudService?.checksAccount == true }
    private var mainSyncEnabled: (() -> Bool)?
    private var syncGeneration: (() async throws -> String?)?
    @Published private var syncPhase: ClipboardSyncPhase
    private var syncRequest = ClipboardSyncRequest.idle(lastRequestedAt: .distantPast)
    /// A sync is scheduled or running for the latest request.
    var hasPendingSyncRequest: Bool {
        if case .scheduled = syncRequest { true } else { false }
    }

    /// Where Clipboard entries and pasted snips are written.
    let pasteboard: NSPasteboard
    private let generalPasteboardName: NSPasteboard.Name
    private let convertEntry: ClipboardEntryConversion
    let sharedStore: ClipboardHistoryStore
    let ownedFileStore: ClipboardFileStore
    private var state = ClipboardHistoryState()
    private var handoff = ClipboardHistoryHandoff.none
    private var isHistoryRetired: Bool {
        if case .settingAside(_, let isRetired, _) = handoff { isRetired } else { false }
    }
    var onChange: (() -> Void)?
    private let captureReader: ClipboardCaptureReader
    private var capture: ClipboardCapture {
        willSet {
            if case .capturing(let attempt) = capture, newValue.attemptID != attempt.id {
                attempt.task.cancel()
            }
            if newValue.isPaused != capture.isPaused { objectWillChange.send() }
        }
    }
    private let pollingTimer = ClipboardPollingTimer()
    private let defaults: UserDefaults
    private let diagnostics: AppDiagnosticRecorder
    private var initialLoadTask: Task<Void, Never>?
    private var clearTask: Task<Void, Never>?
    /// Deletions Undo is putting back, by restore.
    private var restoring: [UUID: ClipboardDeletion] = [:]
    private var persistenceScheduleTask: Task<Void, Never>?
    private static let pausedDefaultsKey = "clipboardHistoryPaused"

    init(
        pasteboard: NSPasteboard = .app,
        defaults: UserDefaults = .standard,
        storeURL: URL = ClipboardHistory.defaultStoreURL(),
        diagnostics: AppDiagnosticRecorder = AppDiagnosticRecorder.live,
        generalPasteboardName: NSPasteboard.Name = NSPasteboard.app.name,
        imageIndex: ClipboardImageIndex = ClipboardImageIndex(),
        frontmostApplication: @escaping () -> (id: String?, name: String?) = {
            let app = NSWorkspace.shared.frontmostApplication
            return (app?.bundleIdentifier, app?.localizedName)
        },
        convertEntry: @escaping ClipboardEntryConversion = { build in
            await Task.detached(priority: .utility, operation: build).value
        }
    ) {
        self.pasteboard = pasteboard
        self.generalPasteboardName = generalPasteboardName
        self.convertEntry = convertEntry
        self.frontmostApplication = frontmostApplication
        imageSearchEnabled = defaults.object(forKey: Self.imageSearchKey) as? Bool ?? true
        self.imageIndex = imageIndex
        let limit = defaults.integer(forKey: Self.historyLimitKey)
        historyLimit = Self.historyLimits.contains(limit) ? limit : ClipboardHistoryState.limit
        excludedApplications = defaults.dictionary(forKey: Self.exclusionsKey) as? [String: String] ?? [:]
        self.defaults = defaults
        self.diagnostics = diagnostics
        pendingUploadIDs = Set((defaults.stringArray(forKey: "clipboardPendingUploadIDs") ?? []).compactMap(UUID.init(uuidString:)))
        sharedStore = ClipboardHistoryStore(url: storeURL)
        ownedFileStore = ClipboardFileStore(rootURL: storeURL.deletingLastPathComponent().appendingPathComponent("ClipboardFiles", isDirectory: true))
        captureReader = ClipboardCaptureReader(pasteboardName: pasteboard.name)
        syncPhase = defaults.bool(forKey: "clipboardSyncEnabled") ? .idle : .disabled
        capture = defaults.bool(forKey: Self.pausedDefaultsKey)
            ? .held(ClipboardCaptureHolds(isPaused: true))
            : .watching(handledChangeCount: pasteboard.changeCount)
        entries = []
        imageIndex.didUpdate = { [weak self] in
            self?.invalidateSearch()
            self?.objectWillChange.send()
        }
        initialLoadTask = Task { [weak self, sharedStore] in
            do {
                let loaded = try await sharedStore.load()
                guard !Task.isCancelled, let self else { return }
                self.mergeCommittedHistory(loaded)
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.diagnostics.record(.failure(
                    operation: "clipboard.load",
                    error: error,
                    visibility: .user
                ))
                self.persistenceError = String(
                    localized: "Couldn’t load clipboard history. Try again."
                )
            }
        }
        if pasteboard.name == generalPasteboardName {
            deactivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] notification in
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard let id = application?.bundleIdentifier else { return }
                MainActor.assumeIsolated { self?.applicationDidDeactivate(id) }
            }
        }
        pollingTimer.timer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    private static func defaultStoreURL() -> URL {
        if let overridePath = LocalSnipStorePaths.storePathOverride() {
            return URL(fileURLWithPath: overridePath, isDirectory: false)
                .deletingLastPathComponent()
                .appendingPathComponent("clipboard.json", isDirectory: false)
        }
        let fileManager = FileManager.default
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Snip Snap", isDirectory: true)
            .appendingPathComponent("clipboard.json", isDirectory: false)
    }

    deinit {
        if let deactivationObserver { NSWorkspace.shared.notificationCenter.removeObserver(deactivationObserver) }
        searchTask?.cancel()
        initialLoadTask?.cancel()
        persistenceScheduleTask?.cancel()
        if case .capturing(let attempt) = capture { attempt.task.cancel() }
    }

    func poll() {
        if cloudService != nil, clipboardSyncEnabled,
           Date().timeIntervalSince(syncRequest.lastRequestedAt) > 15 {
            requestSync()
        }
        captureChange(immediately: pasteboard.name != generalPasteboardName)
    }

    func setSkipsNextCopy(_ enabled: Bool) {
        guard !isPaused, enabled != skipsNextCopy else { return }
        if !enabled, !isCaptureHeld { consumeSkippedCopy(ifChangedTo: pasteboard.changeCount) }
        skipAfterChangeCount = enabled ? pasteboard.changeCount : nil
    }

    func setExcludedApplication(_ id: String, name: String?) {
        guard !id.isEmpty, excludedApplications[id] != name else { return }
        // Invalidate any read or conversion started under the previous rules.
        discardPendingCapture()
        excludedApplications[id] = name
        defaults.set(excludedApplications, forKey: Self.exclusionsKey)
    }

    func applicationDidDeactivate(_ id: String) {
        // A copy made just before the user switches apps can precede the next poll.
        guard excludedApplications[id] != nil else { return }
        discardPendingCapture()
    }

    private func discardPendingCapture() {
        guard !isCaptureHeld else { return }
        let count = pasteboard.changeCount
        consumeSkippedCopy(ifChangedTo: count)
        capture = .watching(handledChangeCount: count)
    }

    @discardableResult
    private func consumeSkippedCopy(ifChangedTo count: Int) -> Bool {
        guard let previous = skipAfterChangeCount, previous != count else { return false }
        skipAfterChangeCount = nil
        capture = .watching(handledChangeCount: count)
        return true
    }

    private func captureChange(immediately: Bool) {
        let changeCount = pasteboard.changeCount
        let handledChangeCount: Int
        switch capture {
        case .held:
            return
        case .watching(let handled):
            handledChangeCount = handled
        case .capturing(let attempt):
            guard attempt.changeCount != changeCount else { return }
            handledChangeCount = attempt.handledChangeCount
        }
        guard changeCount != handledChangeCount, !consumeSkippedCopy(ifChangedTo: changeCount) else { return }
        let source = frontmostApplication()
        if let id = source.id, excludedApplications[id] != nil {
            capture = .watching(handledChangeCount: changeCount)
            return
        }
        if immediately {
            captureImmediately(changeCount: changeCount, sourceApplication: source.name)
        } else {
            beginDeferredCapture(of: changeCount, handledChangeCount: handledChangeCount, sourceApplication: source.name)
        }
    }

    func clear() {
        if case .capturing(let attempt) = capture {
            capture = .watching(handledChangeCount: attempt.handledChangeCount)
        }
        dropWaitingCaptures()
        let previousClear = clearTask
        clearTask = Task { [weak self] in
            await previousClear?.value
            guard let self else { return }
            await initialLoadTask?.value
            guard !isHistoryRetired else { return }
            state.clearUnpinned()
            publishHistory()
            persist(
                errorMessage: String(localized: "Couldn’t clear clipboard history. Try again."),
                operation: "clipboard.clear"
            )
        }
    }

    func configureSync(containerIdentifier: String, rootURL: URL,
                       mainEnabled: @escaping () -> Bool,
                       generation: @escaping () async throws -> String?,
                       makeCloudService: @MainActor (_ store: ClipboardHistoryStore, _ containerIdentifier: String,
                                                     _ syncRootURL: URL) -> ClipboardCloudSyncService
                           = ClipboardCloudSyncService.init(store:containerIdentifier:syncRootURL:)) {
        cloudService = makeCloudService(sharedStore, containerIdentifier, rootURL)
        mainSyncEnabled = mainEnabled
        syncGeneration = generation
        onChange = { [weak self] in self?.requestSync() }
    }

    func stopSync() {
        stopSync(entering: clipboardSyncEnabled ? .idle : .disabled)
    }

    func status(for entry: ClipboardEntry) -> String? {
        guard !entry.fileURLs.isEmpty else { return nil }
        if !entry.isSyncEligible { return String(localized: "Only on this Mac") }
        guard clipboardSyncEnabled, mainSyncEnabled?() == true, pendingUploadIDs.contains(entry.id) else { return nil }
        if syncError != nil { return String(localized: "Upload failed") }
        return isSyncing ? String(localized: "Uploading…") : String(localized: "Waiting to sync")
    }

    var syncIsActive: Bool { clipboardSyncEnabled && mainSyncEnabled?() == true }

    func setSyncEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: "clipboardSyncEnabled")
        if enabled {
            if syncPhase == .disabled { syncPhase = .idle }
            pendingUploadIDs.formUnion(entries.filter(\.isSyncEligible).map(\.id))
            requestSync()
        } else {
            stopSync(entering: .disabled)
            syncError = nil
        }
    }

    func requestSync() {
        guard clipboardSyncEnabled, mainSyncEnabled?() == true,
              case .idle = syncRequest else { return }
        let id = UUID()
        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, case .scheduled(let scheduledID, _, _) = self.syncRequest,
                  scheduledID == id else { return }
            await syncNow(automatically: true)
            if case .scheduled(let scheduledID, let requestedAt, _) = syncRequest, scheduledID == id {
                syncRequest = .idle(lastRequestedAt: requestedAt)
            }
        }
        syncRequest = .scheduled(id: id, requestedAt: Date(), task: task)
    }

    /// An automatic sync leaves an upload iCloud refused to its growing delay. The user's doesn't,
    /// even when it joins a sync already running.
    func syncNow(automatically: Bool = false) async {
        if !automatically { cloudService?.endUploadDelay() }
        guard let cloudService, !isSyncing else { return }
        guard clipboardSyncEnabled, mainSyncEnabled?() == true else { cloudService.stop(); return }
        let run = ClipboardSyncPhase.syncing(id: UUID())
        syncPhase = run
        defer { if syncPhase == run { enterSyncPhase(.idle) } }
        do {
            await flushPersistence()
            guard syncPhase == run, let generation = try await syncGeneration?(),
                  syncPhase == run else { return }
            func synchronizeHistory() async throws -> ClipboardSyncResult {
                try await cloudService.synchronizeChanges(
                    generation: generation,
                    isEnabled: { [self] in syncIsActive }
                )
            }
            let result: ClipboardSyncResult
            do {
                result = try await synchronizeHistory()
            } catch ClipboardCloudError.syncGenerationChanged {
                // Set-aside history never uploads into the new sync generation.
                try await setAsideCloudHistory()
                guard syncPhase == run else { return }
                result = try await synchronizeHistory()
            }
            guard syncPhase == run else { return }
            if case .updated(let updated) = result {
                mergeCommittedHistory(updated)
                syncedEntryIDs = Set(updated.entries.map(\.id))
            }
            // Setting these redraws every clipboard view, so an idle pass leaves them alone.
            if !pendingUploadIDs.isDisjoint(with: syncedEntryIDs) { pendingUploadIDs.subtract(syncedEntryIDs) }
            if syncError != nil { syncError = nil }
            if case .unchanged = result { enterSyncPhase(.idle, restoredFiles: false) }
        } catch is CancellationError { }
        catch {
            guard syncPhase == run else { return }
            diagnostics.record(.failure(
                operation: "clipboard.sync",
                error: error,
                visibility: .user
            ))
            syncError = ClipboardSyncErrorMessage.sync(for: error)
        }
    }

    private func stopSync(entering next: ClipboardSyncPhase) {
        cloudService?.stop()
        if case .scheduled(_, let requestedAt, let task) = syncRequest {
            task.cancel()
            syncRequest = .idle(lastRequestedAt: requestedAt)
        }
        enterSyncPhase(next)
    }

    private func enterSyncPhase(_ next: ClipboardSyncPhase, restoredFiles: Bool = true) {
        guard syncPhase != next else { return }
        if restoredFiles, case .syncing = syncPhase {
            // Downloads may restore bytes without changing entry metadata or URLs.
            filePreviewRevision &+= 1
        }
        syncPhase = next
    }

    func resetCloudAccount() async {
        let token = beginSuppression()
        defer { endSuppression(token) }
        // Copies still waiting belong to the account being left, and base never recorded them.
        dropWaitingCaptures()
        let includingUnboundHistory = clipboardSyncEnabled
        stopSync()
        do {
            try await setAsideCloudHistory(includingUnboundHistory: includingUnboundHistory)
        } catch {
            diagnostics.record(.failure(
                operation: "clipboard.account_reset",
                error: error,
                visibility: .user
            ))
            syncError = ClipboardSyncErrorMessage.accountReset(for: error)
        }
    }

    private func setAsideCloudHistory(includingUnboundHistory: Bool = false) async throws {
        cloudService?.stop()
        let id = UUID()
        if case .settingAside(_, let isRetired, let captures) = handoff {
            handoff = .settingAside(id: id, isRetired: isRetired, captures: captures)
        } else {
            handoff = .settingAside(id: id, isRetired: false, captures: [])
        }
        try await queueHistoryWrite { [self] in
            let outcome: Result<Void, any Error>
            do {
                try await resetBindingAndReloadHistory(includingUnboundHistory: includingUnboundHistory)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            await endSetAside(id)
            try outcome.get()
        }.value
    }

    private func resetBindingAndReloadHistory(includingUnboundHistory: Bool) async throws {
        do {
            try await cloudService?.resetAccountBinding(includingUnboundHistory: includingUnboundHistory, settingAside: {
                // A failed save can leave entries only in memory, and the set-aside archives the disk file.
                do { _ = try await sharedStore.merge(state) }
                // An unreadable history file can't take a merge, so it's set aside as-is, as before.
                catch is DecodingError {}
                if case .settingAside(let current, _, let captures) = handoff {
                    handoff = .settingAside(id: current, isRetired: true, captures: captures)
                }
                state = ClipboardHistoryState()
                publishHistory()
            })
        } catch {
            // A reset that failed before removing the binding still blocks the new generation.
            if isHistoryRetired, let kept = try? await sharedStore.load() {
                mergeCommittedHistory(kept)
            }
            throw error
        }
        if isHistoryRetired {
            mergeCommittedHistory(try await sharedStore.load())
        }
        syncError = nil
    }

    /// Saves the waiting captures inside the link, so a set-aside queued behind it sets them aside with this history.
    private func endSetAside(_ id: UUID) async {
        guard case .settingAside(let current, _, let captures) = handoff else { return }
        handoff = current == id ? .none : .settingAside(id: current, isRetired: false, captures: [])
        guard !captures.isEmpty else { return }
        for waiting in captures { addToMemory(waiting) }
        await save()
    }

    func setImageSearchEnabled(_ enabled: Bool) {
        invalidateSearch()
        imageSearchEnabled = enabled
        defaults.set(enabled, forKey: Self.imageSearchKey)
        imageIndex.update(enabled ? entries : [])
    }

    func imageText(for entry: ClipboardEntry) -> String {
        imageIndex.text(for: entry)
    }

    func search(_ query: String, options: ClipboardViewOptions) -> ClipboardSearchResults {
        if let lastSearch, lastSearch.query == query, lastSearch.options == options {
            return lastSearch.results
        }
        invalidateSearch()
        // Small histories respond in the same keystroke. Keep multi-megabyte scans and
        // URL parsing off the main actor without retaining an actionable stale selection.
        if (!query.isEmpty || options.contentType == .links),
           entries.reduce(0, { $0 + $1.plainText.utf8.count }) > 512 * 1_024 {
            let extra = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, extraSearchText(for: $0)) })
            lastSearch = (query, options, .pending)
            searchTask = Task { [weak self, entries] in
                guard !Task.isCancelled else { return }
                let results = await ClipboardSearchResults.load(entries, query: query, options: options, extra: extra)
                guard !Task.isCancelled, let self else { return }
                self.searchTask = nil
                self.lastSearch = (query, options, results)
                self.objectWillChange.send()
            }
            return .pending
        }
        let results = ClipboardSearchResults(options.apply(to: entries), query: query, extraText: extraSearchText)
        lastSearch = (query, options, results)
        return results
    }

    private func invalidateSearch() {
        searchTask?.cancel()
        searchTask = nil
        lastSearch = nil
    }

    func extraSearchText(for entry: ClipboardEntry) -> String {
        imageText(for: entry)
    }

    func editText(of original: ClipboardEntry, to text: String) async throws {
        try await queueHistoryWrite { [self] in
            guard !isHistoryRetired, isCurrent(original) else {
                throw ClipboardEditError.changed
            }
            let updated = try await sharedStore.editText(of: original, to: text)
            guard !isHistoryRetired else { throw ClipboardEditError.changed }
            mergeCommittedHistory(updated)
            guard let edited = entries.first(where: { $0.id == original.id || $0.duplicateIDs.contains(original.id) }),
                  edited.plainText == text else { throw ClipboardEditError.changed }
            pendingUploadIDs.insert(edited.id)
            onChange?()
        }.value
    }

    func setHistoryLimit(_ limit: Int) {
        guard Self.historyLimits.contains(limit), historyLimit != limit else { return }
        defaults.set(limit, forKey: Self.historyLimitKey)
        historyLimit = limit
        if publishHistory() { persist() }
    }

    private func mergeCommittedHistory(_ committed: ClipboardHistoryState) {
        state.merge(committed)
        if publishHistory() { persist() }
    }

    @discardableResult
    private func publishHistory() -> Bool {
        invalidateSearch()
        let trimmed = state.limitUnpinned(to: historyLimit)
        entries = state.entries
        if imageSearchEnabled { imageIndex.update(entries) }
        if trimmed { pendingUploadIDs.formIntersection(entries.map(\.id)) }
        return trimmed
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        defaults.set(paused, forKey: Self.pausedDefaultsKey)
        if paused { skipAfterChangeCount = nil }
        var holds = captureHolds
        holds.isPaused = paused
        setCaptureHolds(holds)
    }

    func beginSuppression() -> UUID {
        let token = UUID()
        var holds = captureHolds
        holds.suppressions.insert(token)
        setCaptureHolds(holds)
        return token
    }

    func endSuppression(_ token: UUID) {
        guard case .held(var holds) = capture else { return }
        holds.suppressions.remove(token)
        setCaptureHolds(holds)
    }

    private var captureHolds: ClipboardCaptureHolds {
        guard case .held(let holds) = capture else { return ClipboardCaptureHolds(isPaused: false) }
        return holds
    }

    private func setCaptureHolds(_ holds: ClipboardCaptureHolds) {
        if holds.isReleased {
            resumeAfterInternalChange(pasteboard.changeCount)
        } else {
            capture = .held(holds)
        }
    }

    private func resumeAfterInternalChange(_ count: Int) {
        // An internal restore or a selection-capture handoff does not consume the user's skip.
        if skipsNextCopy { skipAfterChangeCount = count }
        capture = .watching(handledChangeCount: count)
    }

    var pasteboardChangeCount: Int { pasteboard.changeCount }

    /// Adds merged text at the top of the history without touching the clipboard.
    func addMergedText(_ text: String) -> ClipboardEntry? {
        let entry = ClipboardEntry(items: [ClipboardEntry.textPayload(text)])
        guard addToMemory(entry) else { return nil }
        persist()
        return entries.first { $0.hasSamePayload(as: entry) }
    }

    func restore(_ entry: ClipboardEntry) -> Bool {
        restoreWithChangeCount(entry, asPlainText: false) != nil
    }

    func restoreWithChangeCount(
        _ entry: ClipboardEntry, asPlainText: Bool, origin: ClipboardWriteOrigin = .history,
        ifChangeCountIs expected: Int? = nil
    ) -> Int? {
        let beforeResolving = expected ?? pasteboard.changeCount
        let resolved = resolvedEntry(entry)
        if !entry.ownedFiles.isEmpty,
           !resolved.fileURLs.allSatisfy({ FileManager.default.isReadableFile(atPath: $0.path) }) {
            diagnostics.record(.failure(
                operation: "clipboard.copy_file",
                errorCode: "clipboard.unreadable",
                visibility: .user
            ))
            persistenceError = String(localized: "This file isn’t on this Mac. Find the original file and copy it again.")
            return nil
        }
        guard let changeCount = resolved.write(
            to: pasteboard, asPlainText: asPlainText, ifChangeCountIs: beforeResolving
        ) else { return nil }
        // Merging creates a new copy. Restoring existing history leaves Skip Next Copy armed.
        if origin == .merge, !recordsMergedText {
            if !isCaptureHeld {
                consumeSkippedCopy(ifChangedTo: changeCount)
                resumeAfterInternalChange(changeCount)
            }
            return changeCount
        }
        ignoreCopy(on: pasteboard, changeCount: changeCount)
        var copied = entry
        copied.capturedAt = Date()
        copied.modifiedAt = copied.capturedAt
        insert(copied)
        return changeCount
    }

    func captureNow(from pasteboard: NSPasteboard) {
        guard pasteboard.name == self.pasteboard.name else { return }
        captureChange(immediately: true)
    }

    func resolve(_ reference: ClipboardEntryReference) -> ClipboardEntry? {
        guard let current = entry(id: reference.id), current.fingerprint == reference.fingerprint else { return nil }
        return current
    }

    func isCurrent(_ entry: ClipboardEntry) -> Bool {
        resolve(ClipboardEntryReference(entry)) != nil
    }

    /// Skip the write we just made without releasing a pause or suppression.
    func ignoreCopy(on pasteboard: NSPasteboard, changeCount: Int) {
        guard pasteboard.name == self.pasteboard.name, !isCaptureHeld else { return }
        resumeAfterInternalChange(changeCount)
    }

    /// Files the history needs, including what another copy of the app saved. Nil when that's
    /// unknown: the history can't be read, it's being set aside while new copies wait, or a capture
    /// is holding the clipboard's contents to put back.
    func filesInUse() async -> [URL]? {
        guard let stored = try? await sharedStore.load(), handoff == .none,
              captureHolds.suppressions.isEmpty else { return nil }
        return (stored.entries + entries + restoring.values.flatMap(\.entries)).flatMap(\.fileURLs)
    }

    func entry(id: UUID) -> ClipboardEntry? {
        entries.first { $0.id == id }
    }

    func flushPersistence() async {
        await clearTask?.value
        await initialLoadTask?.value
        await captureAttemptTask?.value
        await persistenceScheduleTask?.value

    }

    func dismissPersistenceError() {
        persistenceError = nil
    }

    func waitForPendingCapture() async {
        await captureAttemptTask?.value
    }

    private var captureAttemptTask: Task<Void, Never>? {
        guard case .capturing(let attempt) = capture else { return nil }
        return attempt.task
    }

    private var isCaptureHeld: Bool {
        if case .held = capture { true } else { false }
    }

    private func beginDeferredCapture(of changeCount: Int, handledChangeCount: Int, sourceApplication: String?) {
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await readDeferredCapture(id, sourceApplication: sourceApplication)
        }
        capture = .capturing(ClipboardCaptureAttempt(
            id: id,
            changeCount: changeCount,
            stage: .awaitingRead(handledChangeCount: handledChangeCount),
            task: task
        ))
    }

    private func readDeferredCapture(_ id: UUID, sourceApplication: String?) async {
        guard case .capturing(var attempt) = capture, attempt.id == id else { return }
        let snapshot = captureReader.capture(changeCount: attempt.changeCount, excluding: excludedApplications)
        guard let snapshot, pasteboard.changeCount == attempt.changeCount else {
            capture = .watching(handledChangeCount: attempt.changeCount)
            return
        }
        attempt.stage = .converting
        capture = .capturing(attempt)
        await finishCapture(id, snapshot: snapshot, sourceApplication: sourceApplication)
    }

    private func captureImmediately(changeCount: Int, sourceApplication: String?) {
        guard let snapshot = captureReader.capture(changeCount: changeCount, excluding: excludedApplications) else {
            capture = .watching(handledChangeCount: changeCount)
            return
        }
        guard snapshot.byteCount >= Self.backgroundProcessingThreshold else {
            capture = .watching(handledChangeCount: changeCount)
            admitCapture(ClipboardEntry(
                sourceApplication: sourceApplication,
                items: snapshot.items,
                plainText: snapshot.plainText
            ))
            return
        }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await finishCapture(id, snapshot: snapshot, sourceApplication: sourceApplication)
        }
        capture = .capturing(ClipboardCaptureAttempt(
            id: id,
            changeCount: changeCount,
            stage: .converting,
            task: task
        ))
    }

    private func finishCapture(
        _ id: UUID,
        snapshot: ClipboardCaptureSnapshot,
        sourceApplication: String?
    ) async {
        let entry = await convertEntry {
            ClipboardEntry(
                sourceApplication: sourceApplication,
                items: snapshot.items,
                plainText: snapshot.plainText
            )
        }
        guard case .capturing(let attempt) = capture, attempt.id == id else { return }
        capture = .watching(handledChangeCount: attempt.changeCount)
        guard pasteboard.changeCount == attempt.changeCount else { return }
        admitCapture(entry)
    }

    private func dropWaitingCaptures() {
        guard case .settingAside(let id, let isRetired, _) = handoff else { return }
        handoff = .settingAside(id: id, isRetired: isRetired, captures: [])
    }

    private func admitCapture(_ entry: ClipboardEntry) {
        guard case .settingAside(let id, let isRetired, var captures) = handoff else {
            insert(entry)
            return
        }
        captures.append(entry)
        handoff = .settingAside(id: id, isRetired: isRetired, captures: captures)
    }

    private func insert(_ entry: ClipboardEntry) {
        guard addToMemory(entry) else { return }
        persist()
    }

    /// Adds `entry` to the history in memory unless that history is retired, and returns whether it did.
    @discardableResult
    private func addToMemory(_ entry: ClipboardEntry) -> Bool {
        guard !isHistoryRetired else { return false }
        state.insert(entry)
        publishHistory()
        if let inserted = entries.first(where: { $0.hasSamePayload(as: entry) }), inserted.isSyncEligible {
            pendingUploadIDs.insert(inserted.id)
        }
        return true
    }

    private nonisolated static var saveFailureMessage: String {
        String(localized: "Couldn’t save clipboard history. Try again.")
    }

    private func persist(
        errorMessage: String = ClipboardHistory.saveFailureMessage,
        operation: StaticString = "clipboard.persist"
    ) {
        queueHistoryWrite { [self] in await save(errorMessage: errorMessage, operation: operation) }
    }

    private func save(
        errorMessage: String = ClipboardHistory.saveFailureMessage,
        operation: StaticString = "clipboard.persist"
    ) async {
        do {
            let persisted = try await sharedStore.merge(state)
            mergeCommittedHistory(persisted)
            onChange?()
        } catch {
            diagnostics.record(.failure(
                operation: operation,
                error: error,
                visibility: .user
            ))
            persistenceError = errorMessage
        }
    }

    /// Runs `write` after every earlier history write, so no two overlap. A write must not await
    /// another queued write.
    @discardableResult
    private func queueHistoryWrite<Value: Sendable>(
        _ write: @escaping @MainActor () async throws -> Value
    ) -> Task<Value, any Error> {
        let earlierWrites = [clearTask, initialLoadTask, captureAttemptTask, persistenceScheduleTask]
        let link = Task {
            for earlier in earlierWrites { await earlier?.value }
            return try await write()
        }
        persistenceScheduleTask = Task { _ = await link.result }
        return link
    }



    /// Deletes entries and keeps what Undo needs to bring them back: the entries,
    /// with their pins, and the bytes of the files Snip Snap owns for them.
    func deleteForUndo(ids: [UUID]) -> ClipboardDeletion? {
        guard !isHistoryRetired else { return nil }
        let deleted = ids.compactMap(entry(id:))
        guard !deleted.isEmpty else { return nil }
        var files: [(ClipboardOwnedFile, Data)] = []
        for file in deleted.flatMap(\.ownedFiles) {
            if let url = try? ownedFileStore.url(for: file), let data = try? Data(contentsOf: url) {
                files.append((file, data))
            }
        }
        for entry in deleted { state.delete(id: entry.id) }
        publishHistory()
        persist(
            errorMessage: String(localized: "Couldn’t delete this clipboard entry. Try again."),
            operation: "clipboard.delete"
        )
        return ClipboardDeletion(entries: deleted, files: files)
    }

    /// Undo: deleted IDs stay deleted on every device, so entries come back under new IDs
    /// with their content, capture date, pin and files.
    @discardableResult
    func restore(_ deletion: ClipboardDeletion) async -> [ClipboardEntry] {
        let id = UUID()
        restoring[id] = deletion
        defer { restoring[id] = nil }
        return (try? await queueHistoryWrite { [self] in
            guard !isHistoryRetired else { return [ClipboardEntry]() }
            for (file, data) in deletion.files { try? ownedFileStore.importOwnedFile(file, data: data) }
            let now = Date()
            let restored = deletion.entries.map { entry in
                ClipboardEntry(
                    capturedAt: entry.capturedAt, sourceApplication: entry.sourceApplication, items: entry.items,
                    plainText: entry.plainText, pinnedAt: entry.pinnedAt, modifiedAt: now,
                    sourceDeviceName: entry.sourceDeviceName, ownedFiles: entry.ownedFiles,
                    hasBeenShared: entry.hasBeenShared, payloadFingerprint: entry.payloadFingerprint
                )
            }
            for entry in restored { state.insert(entry) }
            publishHistory()
            let ids = Set(restored.map(\.id))
            pendingUploadIDs.formUnion(entries.filter { ids.contains($0.id) && $0.isSyncEligible }.map(\.id))
            persist()
            onChange?()
            return entries.filter { ids.contains($0.id) }
        }.value) ?? []
    }

    func delete(id: UUID) {
        guard !isHistoryRetired else { return }
        state.delete(id: id)
        publishHistory()
        persist(
            errorMessage: String(localized: "Couldn’t delete this clipboard entry. Try again."),
            operation: "clipboard.delete"
        )
    }

    func wouldRemoveOnUnpin(_ id: UUID) -> Bool {
        guard entry(id: id)?.isPinned == true else { return false }
        var projection = state
        projection.setPinned(false, id: id)
        _ = projection.limitUnpinned(to: historyLimit)
        return !projection.entries.contains { $0.id == id }
    }

    func togglePinned(id: UUID) async {
        do {
            try await queueHistoryWrite { [self] in
                let updated = try await sharedStore.togglePinned(id: id)
                mergeCommittedHistory(updated)
                if entry(id: id) != nil { pendingUploadIDs.insert(id) }
                onChange?()
            }.value
        } catch {
            diagnostics.record(.failure(
                operation: "clipboard.pin",
                error: error,
                visibility: .user
            ))
            persistenceError = ClipboardFileStore.pinFailureMessage(for: error)
        }
    }

    func resolvedEntry(_ entry: ClipboardEntry) -> ClipboardEntry {
        guard !entry.ownedFiles.isEmpty else { return entry }
        var result = entry
        var urls = ownedFileStore.resolvedFileURLs(for: entry).makeIterator()
        result.items = entry.items.map { item in
            ClipboardPayloadItem(representations: item.representations.map { representation in
                guard representation.type == NSPasteboard.PasteboardType.fileURL.rawValue,
                      let url = urls.next() else { return representation }
                return ClipboardRepresentation(type: representation.type, data: Data(url.absoluteString.utf8))
            })
        }
        return result
    }

    func waitForInitialLoad() async {
        await initialLoadTask?.value
    }

    /// CLI reads include the initial load and every pending capture/write. Retry
    /// any failed queued persistence before returning a durable snapshot.
    func checkedCLISnapshot() async throws -> [ClipboardEntry] {
        try await queueHistoryWrite { [self] in
            let loaded = try await sharedStore.merge(state)
            mergeCommittedHistory(loaded)
            persistenceError = nil
            return entries
        }.value
    }

    func checkedCLIEntry(id: UUID, revision: String) async throws -> ClipboardEntry {
        _ = try await checkedCLISnapshot()
        return try await sharedStore.checkedCLIEntry(id: id, revision: revision)
    }

    func performCLI(_ action: SnipCLIClipboardAction) async throws -> [ClipboardEntry] {
        _ = try await checkedCLISnapshot()
        switch action {
        case .setPaused(let paused, let revision):
            guard SnipCLIClipboardRevision.token(entries: entries, isPaused: isPaused) == revision else {
                throw SnipCLIClipboardError.historyChanged
            }
            setPaused(paused)
        case .restore(let id, let revision):
            let restored = try await queueHistoryWrite { [self] in
                let entry = try await sharedStore.checkedCLIEntry(id: id, revision: revision)
                state.merge(ClipboardHistoryState(entries: [entry]))
                return restore(entry)
            }.value
            guard restored else { throw SnipCLIClipboardError.copyFailed }
            do { _ = try await checkedCLISnapshot() }
            catch { throw SnipCLIOutcomeUncertain() }
        case .setPinned, .delete, .clear:
            try await queueHistoryWrite { [self] in
                let updated = try await sharedStore.performCLI(action, isPaused: isPaused)
                mergeCommittedHistory(updated)
                persistenceError = nil
                if case .setPinned(let id, _, _) = action, entry(id: id) != nil { pendingUploadIDs.insert(id) }
                onChange?()
            }.value
        default:
            throw SnipLibraryError.invalidCommand
        }
        return entries
    }

}
