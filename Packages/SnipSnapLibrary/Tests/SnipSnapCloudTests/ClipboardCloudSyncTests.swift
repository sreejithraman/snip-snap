import CloudKit
import Foundation
import Observation
import Synchronization
import Testing
import SnipSnapCore
import SnipSnapPersistence
@testable import SnipSnapCloud

private actor ClipboardTestCloud: ClipboardCloudTransport {
    var snapshot = ClipboardCloudSnapshot()
    var serial = 0
    var unavailable = false
    var conflictOnce = false
    var rateLimitedFetches = 0
    var rateLimitedSaves = 0
    var fetchObserver: (@Sendable () -> Void)?
    var fetchRequests = 0
    var pauseSave = false
    var paused: CheckedContinuation<Void, Never>?
    var pausedSaveError: (any Error)?
    var pauseFetch = false
    var pausedFetch: CheckedContinuation<Void, Never>?
    func pauseNextSave() { pauseSave = true }
    /// Pauses the next save, which throws `error` once resumed.
    func pauseNextSave(thenThrow error: any Error) { pauseSave = true; pausedSaveError = error }
    func hasPaused() -> Bool { paused != nil }
    func resumeSave() { paused?.resume(); paused = nil }
    /// Waits for a save to pause. On timeout it disarms the pause, so no later save hangs.
    func savePaused(within timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while paused == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        if paused == nil { pauseSave = false; pausedSaveError = nil }
        return paused != nil
    }
    func pauseNextFetch() { pauseFetch = true }
    func resumeFetch() { pausedFetch?.resume(); pausedFetch = nil }
    /// Waits for a fetch to pause. On timeout it disarms the pause, so no later fetch hangs.
    func fetchPaused(within timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while pausedFetch == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        if pausedFetch == nil { pauseFetch = false }
        return pausedFetch != nil
    }
    func setUnavailable(_ value: Bool) { unavailable = value }
    func setConflict() { conflictOnce = true }
    func rateLimitFetches(_ count: Int) { rateLimitedFetches = count }
    func rateLimitSaves(_ count: Int) { rateLimitedSaves = count }
    func observeFetches(_ observer: @escaping @Sendable () -> Void) { fetchObserver = observer }
    func fetchCount() -> Int { fetchRequests }
    func fetch() async throws -> ClipboardCloudSnapshot {
        fetchRequests += 1
        fetchObserver?()
        if pauseFetch {
            pauseFetch = false
            await withCheckedContinuation { pausedFetch = $0 }
        }
        if rateLimitedFetches > 0 {
            rateLimitedFetches -= 1
            throw Self.rateLimited()
        }
        if unavailable { throw ClipboardCloudError.unavailable }
        return snapshot
    }
    func save(_ incoming: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation) async throws {
        if pauseSave {
            pauseSave = false
            await withCheckedContinuation { paused = $0 }
            if let error = pausedSaveError { pausedSaveError = nil; throw error }
        }
        try cancellation.check()
        if rateLimitedSaves > 0 {
            rateLimitedSaves -= 1
            throw Self.rateLimited()
        }
        if unavailable { throw ClipboardCloudError.unavailable }
        if conflictOnce { conflictOnce = false; throw ClipboardCloudError.conflict }
        guard incoming.version == snapshot.version else { throw ClipboardCloudError.conflict }
        serial += 1; snapshot = incoming; snapshot.version = Data(String(serial).utf8)
    }
    private static func rateLimited() -> CKError {
        CKError(_nsError: NSError(
            domain: CKErrorDomain,
            code: CKError.Code.requestRateLimited.rawValue,
            userInfo: [CKErrorRetryAfterKey: 10]
        ))
    }
}

/// The device's current iCloud account, which a test can switch, and how often the service checked
/// it. After `holdNextCheck(for:)`, the next check waits for `release(answering:)`; later ones answer
/// at once. A hold that isn't released in time ends by itself, so a regression fails instead of hanging.
private final class ClipboardTestAccount: ICloudAccountStateSource {
    private struct Account {
        var state: ICloudAccountState
        var checks = 0
        var holdsNextCheck = false
        var checksBeforeHold = 0
        var heldCheck: CheckedContinuation<ICloudAccountState, Never>?
        var heldCheckWaiters: [CheckedContinuation<Void, Never>] = []
        var holdDeadline: Task<Void, Never>?
        var holdTimedOut = false
        var isHolding: Bool { holdsNextCheck || heldCheck != nil }
    }
    private let account: Mutex<Account>

    init(_ state: ICloudAccountState) {
        account = Mutex(Account(state: state))
    }

    var checks: Int { account.withLock { $0.checks } }

    func switchTo(_ state: ICloudAccountState) {
        account.withLock { $0.state = state }
    }

    /// Whether a hold ended at its deadline instead of by `release(answering:)`.
    var holdTimedOut: Bool { account.withLock { $0.holdTimedOut } }

    /// Holds the next check after `skipped` checks that answer at once. Without `release(answering:)`
    /// within `timeout`, the hold ends: a held check answers with the current state, and
    /// `checkHeld()` returns.
    func holdNextCheck(after skipped: Int = 0, for timeout: Duration = .seconds(5)) {
        let deadline = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.endHold(answering: nil)
        }
        account.withLock { account in
            account.holdsNextCheck = true
            account.checksBeforeHold = skipped
            account.holdDeadline = deadline
        }
    }

    /// Returns once the held check is waiting for its answer, or the hold has ended.
    func checkHeld() async {
        await withCheckedContinuation { waiter in
            let waits = account.withLock { account in
                guard account.holdsNextCheck else { return false }
                account.heldCheckWaiters.append(waiter)
                return true
            }
            if !waits { waiter.resume() }
        }
    }

    /// Switches to `state` and answers the held check with it.
    func release(answering state: ICloudAccountState) {
        endHold(answering: state)
    }

    /// Ends the hold. With no `state`, the deadline passed, and a held check gets the current state.
    private func endHold(answering state: ICloudAccountState?) {
        let ended: (answer: ICloudAccountState, check: CheckedContinuation<ICloudAccountState, Never>?,
                    waiters: [CheckedContinuation<Void, Never>], deadline: Task<Void, Never>?) =
            account.withLock { account in
                if let state {
                    account.state = state
                } else if account.isHolding {
                    account.holdTimedOut = true
                }
                defer {
                    account.holdsNextCheck = false
                    account.heldCheck = nil
                    account.heldCheckWaiters = []
                    account.holdDeadline = nil
                }
                return (account.state, account.heldCheck, account.heldCheckWaiters, account.holdDeadline)
            }
        if state != nil { ended.deadline?.cancel() }
        ended.check?.resume(returning: ended.answer)
        for waiter in ended.waiters { waiter.resume() }
    }

    func currentAccountState() async -> ICloudAccountState {
        await withCheckedContinuation { check in
            let outcome: (answer: ICloudAccountState?, waiters: [CheckedContinuation<Void, Never>]) =
                account.withLock { account in
                    account.checks += 1
                    guard account.holdsNextCheck else { return (account.state, []) }
                    guard account.checksBeforeHold == 0 else {
                        account.checksBeforeHold -= 1
                        return (account.state, [])
                    }
                    account.holdsNextCheck = false
                    account.heldCheck = check
                    defer { account.heldCheckWaiters = [] }
                    return (nil, account.heldCheckWaiters)
                }
            if let answer = outcome.answer { check.resume(returning: answer) }
            for waiter in outcome.waiters { waiter.resume() }
        }
    }
}

@MainActor private struct ClipboardClient {
    let root: URL
    let store: ClipboardHistoryStore
    let files: ClipboardFileStore
    let sync: ClipboardCloudSyncService
    init(_ cloud: ClipboardTestCloud, retry: CloudKitOperationRetry = CloudKitOperationRetry(),
         resetStep: @escaping @MainActor (ClipboardBindingResetStep) async throws -> Void = { _ in },
         accountState: (any ICloudAccountStateSource)? = nil) {
        self.init(retry: retry, resetStep: resetStep, accountState: accountState, makeTransport: { _ in cloud })
    }
    init(retry: CloudKitOperationRetry = CloudKitOperationRetry(),
         resetStep: @escaping @MainActor (ClipboardBindingResetStep) async throws -> Void = { _ in },
         accountState: (any ICloudAccountStateSource)? = nil,
         onStoreStep: @escaping @Sendable (ClipboardHistoryStep) throws -> Void = { _ in },
         makeTransport: @escaping @Sendable (String) -> any ClipboardCloudTransport) {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        files = ClipboardFileStore(rootURL: root.appendingPathComponent("ClipboardFiles"))
        store = ClipboardHistoryStore(url: root.appendingPathComponent("clipboard.json"), fileStore: files, onStep: onStoreStep)
        sync = ClipboardCloudSyncService(store: store, syncRootURL: root, makeTransport: makeTransport,
                                         accountState: accountState, retry: retry, resetStep: resetStep)
    }
    var bindingURL: URL { root.appendingPathComponent("clipboard-account-binding.json") }
    /// A new service on the same root and store, as after the old one is discarded.
    init(reopening previous: ClipboardClient, _ cloud: ClipboardTestCloud) {
        self.init(reopening: previous, makeTransport: { _ in cloud })
    }
    init(reopening previous: ClipboardClient,
         makeTransport: @escaping @Sendable (String) -> any ClipboardCloudTransport) {
        root = previous.root
        files = previous.files
        store = previous.store
        sync = ClipboardCloudSyncService(store: store, syncRootURL: root, makeTransport: makeTransport)
    }
    @discardableResult func run(enabled: Bool = true, scope: String = "account-generation-A") async throws -> ClipboardHistoryState {
        try await run(scope: scope, isEnabled: { enabled })
    }
    @discardableResult func run(scope: String = "account-generation-A", isEnabled: @escaping @MainActor @Sendable () -> Bool) async throws -> ClipboardHistoryState {
        try await sync.synchronize(generation: scope, isEnabled: isEnabled)
    }
    /// One pass as the Mac app runs it: the history it returned, or nil when nothing changed.
    func runForChanges(scope: String = "account-generation-A") async throws -> ClipboardHistoryState? {
        switch try await sync.synchronizeChanges(generation: scope, isEnabled: { true }) {
        case .updated(let history), .skipped(let history): history
        case .unchanged: nil
        }
    }
    /// Pins a clip of new files, one for each text.
    func pinFiles(_ texts: [String]) async throws -> ClipboardEntry {
        let folder = root.appendingPathComponent("source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let clip = ClipboardEntry(items: try texts.enumerated().map { index, text in
            let source = folder.appendingPathComponent("\(index).txt")
            try Data(text.utf8).write(to: source)
            return ClipboardPayloadItem(representations: [
                ClipboardRepresentation(type: "public.file-url", data: Data(source.absoluteString.utf8))
            ])
        })
        try await store.insert(clip)
        try await store.setPinned(true, id: clip.id)
        return clip
    }
    /// Syncs until a pass changes nothing.
    func settle() async throws {
        for _ in 0..<6 where try await runForChanges() == nil { return }
        Issue.record("The history never settled")
    }
    /// Runs on the caller's actor up to the sync's first suspension, so a sync blocked on a
    /// stopped run is already waiting when this returns.
    func startRun(isEnabled: @escaping @MainActor @Sendable () -> Bool = { true }) -> Task<ClipboardHistoryState, any Error> {
        Task.immediate { try await self.run(isEnabled: isEnabled) }
    }
}

/// The payload as every build before this one encodes and decodes it.
private struct OlderClipboardPayload: Codable {
    var entry: ClipboardEntry
    var files: [UUID: Data]
}

@MainActor @Observable private final class ClipboardOptIn {
    var isOn = true
}

/// An opt-in the service's Observations watch can't see change.
@MainActor private final class ClipboardUnobservedOptIn {
    var isOn = true
}

/// Checks `condition` until it holds or `timeout` passes, and returns whether it holds.
@MainActor private func eventually(within timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// Ends the test, cancelling `run`, if its save doesn't pause.
private func requireSavePaused<Success: Sendable>(
    _ cloud: ClipboardTestCloud,
    during run: Task<Success, any Error>
) async throws {
    let paused = await cloud.savePaused()
    if !paused { run.cancel() }
    try #require(paused, "The save never paused")
}

/// The saved-snips namespace key the apps pass as the clipboard generation.
private func namespaceKey(cloudScope: String = "private", account: String, generation: UUID) -> String {
    let value = generation.uuidString.lowercased()
    return ICloudSyncNamespaceBinding(
        scope: cloudScope,
        accountLineage: account,
        generation: generation,
        zones: [
            ICloudSyncZoneBinding(name: "snips-\(value)", ownerName: CKCurrentUserDefaultName),
            ICloudSyncZoneBinding(name: "payloads-\(value)", ownerName: CKCurrentUserDefaultName),
        ]
    ).namespaceKey.rawValue
}

/// The entry IDs in each clipboard history set aside under `root`.
private func setAsideEntryIDs(in root: URL) async throws -> [[UUID]] {
    let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("clipboard-quarantine-") }
    var histories: [[UUID]] = []
    for file in files {
        histories.append(try await ClipboardHistoryStore(url: file).load().entries.map(\.id))
    }
    return histories
}

/// Where a crash interrupts a set-aside: after copying the history, or after emptying the store.
enum ClipboardSetAsideCrash: CaseIterable, Sendable {
    case afterCopy, afterEmptySave
}

@Suite @MainActor struct ClipboardCloudSyncTests {
    @Test func payloadReferencesUseRandomNamesAndDetectManifestConflicts() throws {
        let data = Data("private clipboard content".utf8)
        let first = ClipboardCloudPayloadReference(data: data)
        let second = ClipboardCloudPayloadReference(data: data)
        #expect(UUID(uuidString: first.recordName) != nil)
        #expect(first.recordName != second.recordName)
        #expect(first.digest == second.digest)
        let id = CKRecord.ID(recordName: "manifest")
        let partial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [id: CKError(.serverRecordChanged)]])
        #expect(CloudKitClipboardTransport.isConflict(partial, recordID: id))
        let missing = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [id: CKError(.unknownItem)]])
        #expect(CloudKitClipboardTransport.isConflict(missing, recordID: id), "The version's record is gone")
        #expect(!CloudKitClipboardTransport.isConflict(missing, recordID: CKRecord.ID(recordName: "payload")))
        #expect(!CloudKitClipboardTransport.isConflict(CKError(.networkFailure), recordID: id))
    }

    @Test func trimmingAnUnpinKeepsTheOldPinFromReturningFromASecondClient() async throws {
        let cloud = ClipboardTestCloud()
        let a = ClipboardClient(cloud)
        let b = ClipboardClient(cloud)
        defer {
            try? FileManager.default.removeItem(at: a.root)
            try? FileManager.default.removeItem(at: b.root)
        }
        let pin = entry("old", pinned: true)
        let recent = entry("recent")
        try await a.store.insert(pin)
        try await a.store.insert(recent)
        try await a.run()
        try await b.run()
        var local = try await a.store.setPinned(false, id: pin.id)
        let didTrim = local.limitUnpinned(to: 1)
        #expect(didTrim)
        try await a.store.save(local)

        let first = try await a.run()
        #expect(first.entries.map(\.id) == [recent.id])
        let uploaded = try await cloud.fetch()
        #expect(uploaded.unpinnedThrough?[pin.id] == pin.pinnedAt)
        #expect(uploaded.tombstones[pin.id] == nil)
        #expect(try await b.run().entries.map(\.id) == [recent.id])
        #expect(try await a.run().entries.map(\.id) == [recent.id])
    }

    @Test func legacyUnpinSurvivesASecondClientReplayingTheOldPin() async throws {
        let cloud = ClipboardTestCloud()
        let a = ClipboardClient(cloud)
        let b = ClipboardClient(cloud)
        defer {
            try? FileManager.default.removeItem(at: a.root)
            try? FileManager.default.removeItem(at: b.root)
        }
        let pin = entry("withdrawn", pinned: true)
        try await a.store.insert(pin)
        try await a.run()
        try await b.run()
        var legacy = try await cloud.fetch()
        let data = try #require(legacy.entries[pin.id])
        var payload = try JSONDecoder().decode(ClipboardCloudPayload.self, from: data)
        payload.entry.pinnedAt = nil
        let unpin = pin.capturedAt.addingTimeInterval(1)
        payload.entry.modifiedAt = unpin
        legacy.entries[pin.id] = try JSONEncoder().encode(payload)
        legacy.unpinnedThrough = nil
        try await cloud.save(legacy, cancellation: ClipboardCloudCancellation())
        let first = try await a.run()
        #expect(first.entries.map(\.isPinned) == [false])
        #expect(first.unpinnedThrough[pin.id] == unpin)
        let second = try await b.run()
        #expect(second.entries.map(\.isPinned) == [false])
        try await b.store.clearUnpinned(at: unpin.addingTimeInterval(1))
        try await b.run()
        #expect(try await a.run().entries.isEmpty)
    }

    @Test func anIndependentPinSurvivesAnotherClientsEarlierUnpinAndClear() async throws {
        let cloud = ClipboardTestCloud()
        let a = ClipboardClient(cloud)
        let b = ClipboardClient(cloud)
        defer {
            try? FileManager.default.removeItem(at: a.root)
            try? FileManager.default.removeItem(at: b.root)
        }
        var pin = entry("same")
        pin.pinnedAt = Date(timeIntervalSince1970: 1)
        let other = entry("same", pinned: true)
        try await a.store.insert(other)
        try await a.store.setPinned(false, id: other.id)
        try await b.store.insert(pin)
        try await a.run()
        try await b.run()
        try await a.run()
        try await a.store.clearUnpinned()
        #expect(try await a.run().entries.map(\.pinnedAt) == [pin.pinnedAt])
        #expect(try await b.run().entries.map(\.pinnedAt) == [pin.pinnedAt])
    }

    @Test func anEditedPinDoesNotRegainItsOldTextWhenAnOfflineAliasSyncs() async throws {
        let cloud = ClipboardTestCloud()
        let a = ClipboardClient(cloud)
        let b = ClipboardClient(cloud)
        defer {
            try? FileManager.default.removeItem(at: a.root)
            try? FileManager.default.removeItem(at: b.root)
        }
        // Device B still has the independent copy whose ID lost the deduplication tie.
        let copies = [entry("original", pinned: true), entry("original")].sorted { $0.id.uuidString < $1.id.uuidString }
        try await b.store.insert(copies[1])
        let local = ClipboardHistoryState(entries: copies)
        let original = try #require(local.entries.first)
        #expect(original.isPinned)
        #expect(original.duplicateIDs.contains(copies[1].id))
        try await a.store.save(local)
        let result = try await a.store.editText(of: original, to: "edited")
        let edited = try #require(result.entries.first)
        try await a.run()
        var offline = entry("original")
        offline.modifiedAt = edited.modifiedAt.addingTimeInterval(1)
        offline.capturedAt = offline.modifiedAt
        try await b.store.insert(offline)
        let received = try await b.run()
        #expect(received.entries.map(\.text) == ["edited", "original"])
        #expect(received.entries.first?.pinnedAt == edited.pinnedAt)
        #expect(received.entries.first?.textEditedAt == edited.textEditedAt)
        #expect(received.entries.first?.capturedAt == edited.capturedAt)
        let latest = try #require(received.entries.last)
        #expect(!latest.isPinned && latest.capturedAt == offline.capturedAt)
        #expect(!edited.duplicateIDs.contains(latest.id))
        let expected = [edited.id, latest.id]
        #expect(try await a.run().entries.map(\.id) == expected)
        #expect(try await ClipboardClient(reopening: b, cloud).run().entries.map(\.id) == expected)

        try await b.store.delete(id: latest.id)
        try await b.run()
        #expect(try await a.run().entries.map(\.text) == ["edited"])
        try await b.store.delete(id: copies[1].id)
        try await b.run()
        #expect(try await a.run().entries.isEmpty)
    }

    @Test func sharedFileSizesSurviveSyncAndUnpinForRetention() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root); try? FileManager.default.removeItem(at: b.root) }
        try FileManager.default.createDirectory(at: a.root, withIntermediateDirectories: true)
        let source = a.root.appendingPathComponent("file.txt")
        let data = Data(repeating: 1, count: 4096)
        try data.write(to: source)
        let clip = ClipboardEntry(items: [.init(representations: [.init(type: "public.file-url", data: Data(source.absoluteString.utf8))])])
        try await a.store.insert(clip); try await a.store.setPinned(true, id: clip.id); try await a.run()
        try await b.run(); try await b.store.setPinned(false, id: clip.id)
        let state = try await b.run()
        let unpinned = try #require(state.entries.first)
        #expect(unpinned.ownedFiles.first?.byteCount == data.count)
        #expect(unpinned.retentionByteCount == unpinned.byteCount + data.count)
        #expect(ClipboardHistoryState.trimmed([unpinned], maximumHistoryBytes: 4096).isEmpty)
    }

    private func entry(_ text: String, pinned: Bool = false) -> ClipboardEntry {
        ClipboardEntry(items: [.init(representations: [.init(type: "public.utf8-plain-text", data: Data(text.utf8))])],
                       pinnedAt: pinned ? Date() : nil)
    }
    @Test func optInMergeDeduplicateAndClearAcrossClients() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root); try? FileManager.default.removeItem(at: b.root) }
        let pin = entry("keep", pinned: true)
        try await a.store.insert(pin); try await a.store.insert(entry("same"))
        try await b.store.insert(entry("same")); try await b.store.insert(entry("second"))
        try await a.run(enabled: false)
        #expect(try await cloud.fetch().entries.isEmpty)
        try await a.run(); try await b.run()
        #expect(try await a.run().entries.count == 3)
        try await b.store.clearUnpinned(); try await b.run()
        #expect(try await a.run().entries.map(\.id) == [pin.id])
        try await a.store.delete(id: pin.id); try await a.run()
        #expect(try await b.run().entries.isEmpty)
    }
    @Test func offlineDeleteWinsAndConflictRetries() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root); try? FileManager.default.removeItem(at: b.root) }
        let clip = entry("offline")
        try await a.store.insert(clip); try await a.run(); try await b.run()
        await cloud.setUnavailable(true)
        try await a.store.delete(id: clip.id)
        await #expect(throws: ClipboardCloudError.unavailable) { try await a.run() }
        #expect(try await a.store.load().entries.isEmpty)
        try await b.store.setPinned(true, id: clip.id)
        await cloud.setUnavailable(false); await cloud.setConflict()
        try await a.run(); #expect(try await b.run().entries.isEmpty)
    }
    @Test func tryAgainHonorsTheServerDeadlineAfterClipboardSyncFails() async throws {
        let clock = RetryClock()
        let retry = CloudKitOperationRetry(now: { clock.now }, sleep: { clock.advance($0) })
        let cloud = ClipboardTestCloud()
        let requestTimes = Mutex<[Duration]>([])
        await cloud.observeFetches { requestTimes.withLock { $0.append(clock.elapsed) } }
        await cloud.rateLimitFetches(3)
        let client = ClipboardClient(cloud, retry: retry)
        defer { try? FileManager.default.removeItem(at: client.root) }

        await #expect(throws: CKError.self) { try await client.run() }
        try await client.run()

        #expect(requestTimes.withLock { $0 } == [.zero, .seconds(10), .seconds(20), .seconds(30)])
    }
    @Test func stopCancelsAClipboardRetryWaitBeforeAnotherRequest() async throws {
        let sleep = ClipboardRetrySleepGate()
        let retry = CloudKitOperationRetry(sleep: { _ in try await sleep.wait() })
        let cloud = ClipboardTestCloud()
        await cloud.rateLimitFetches(1)
        let client = ClipboardClient(cloud, retry: retry)
        defer { try? FileManager.default.removeItem(at: client.root) }

        let running = Task { try await client.run() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !sleep.isWaiting && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(sleep.isWaiting)
        client.sync.stop()

        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(await cloud.fetchCount() == 1)
    }
    @Test func retryRechecksAnUnobservedOptInBeforeAnotherRequest() async throws {
        let clock = RetryClock()
        let sleep = ClipboardRetrySleepGate()
        let retry = CloudKitOperationRetry(now: { clock.now }, sleep: { duration in
            try await sleep.wait()
            clock.advance(duration)
        })
        let cloud = ClipboardTestCloud()
        await cloud.rateLimitFetches(1)
        let client = ClipboardClient(cloud, retry: retry)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("stays local"))
        let optIn = ClipboardUnobservedOptIn()
        let running = client.startRun(isEnabled: { optIn.isOn })

        let waiting = await eventually { sleep.isWaiting }
        if !waiting { running.cancel() }
        try #require(waiting, "The fetch retry never waited")
        optIn.isOn = false
        sleep.release()

        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(await cloud.fetchCount() == 1)
        #expect(try await cloud.fetch().entries.isEmpty)
    }
    @Test func accountChangeRequiresQuarantineAndDoesNotUploadOldData() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("account A")); try await client.run()
        await #expect(throws: ClipboardCloudError.accountChanged) { try await client.run(scope: "account B") }
        try await client.sync.resetAccountBinding()
        #expect(try await client.store.load().entries.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: client.root.path).contains { $0.hasPrefix("clipboard-quarantine-") })
    }
    @Test func newSyncGenerationInTheSameAccountIsNotAnAccountChange() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("first generation"))
        try await client.run(scope: namespaceKey(account: "account-A", generation: UUID()))
        await #expect(throws: ClipboardCloudError.syncGenerationChanged) {
            try await client.run(scope: namespaceKey(account: "account-A", generation: UUID()))
        }
    }
    @Test func relaunchedServiceTreatsANewSyncGenerationAsTheSameAccount() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("first generation"))
        try await client.run(scope: namespaceKey(account: "account-A", generation: UUID()))
        let relaunched = ClipboardClient(reopening: client, cloud)
        await #expect(throws: ClipboardCloudError.syncGenerationChanged) {
            try await relaunched.run(scope: namespaceKey(account: "account-A", generation: UUID()))
        }
    }
    @Test func setAsideHistoryNeverUploadsIntoTheNewSyncGeneration() async throws {
        let first = namespaceKey(account: "account-A", generation: UUID())
        let second = namespaceKey(account: "account-A", generation: UUID())
        let firstCloud = ClipboardTestCloud(); let secondCloud = ClipboardTestCloud()
        let client = ClipboardClient(makeTransport: { $0 == first ? firstCloud : secondCloud })
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingURL = client.root.appendingPathComponent("clipboard-account-binding.json")
        let older = entry("first generation")
        try await client.store.insert(older); try await client.run(scope: first)

        await #expect(throws: ClipboardCloudError.syncGenerationChanged) { try await client.run(scope: second) }
        #expect(try await secondCloud.fetch().entries.isEmpty)
        #expect(try await client.store.load().entries.map(\.id) == [older.id])
        #expect(try Data(contentsOf: bindingURL) == JSONEncoder().encode(first))

        try await client.sync.resetAccountBinding()
        #expect(try await client.store.load().entries.isEmpty)
        #expect(try await setAsideEntryIDs(in: client.root) == [[older.id]])
        let newer = entry("second generation")
        try await client.store.insert(newer); try await client.run(scope: second)
        #expect(Set(try await secondCloud.fetch().entries.keys) == [newer.id])
        #expect(try Data(contentsOf: bindingURL) == JSONEncoder().encode(second))
    }
    @Test func syncFollowsANewGenerationAfterItsCallerSetsHistoryAside() async throws {
        let first = namespaceKey(account: "account-A", generation: UUID())
        let second = namespaceKey(account: "account-A", generation: UUID())
        let firstCloud = ClipboardTestCloud(); let secondCloud = ClipboardTestCloud()
        let client = ClipboardClient(makeTransport: { $0 == first ? firstCloud : secondCloud })
        defer { try? FileManager.default.removeItem(at: client.root) }
        let older = entry("first generation"); let newer = entry("second generation")
        try await client.store.insert(older); try await client.run(scope: first)
        var setAsides = 0
        var settled = false

        let result = try await client.sync.synchronizeChanges(generation: second, isEnabled: { true }, settingAside: {
            setAsides += 1
            try await client.sync.resetAccountBinding()
            try await client.store.insert(newer)
        })

        #expect(setAsides == 1)
        guard case .updated(let synced) = result else { Issue.record("\(result)"); return }
        #expect(synced.entries.map(\.id) == [newer.id])
        #expect(try await setAsideEntryIDs(in: client.root) == [[older.id]])
        #expect(Set(try await secondCloud.fetch().entries.keys) == [newer.id])

        // The next pass settles what the upload changed; the one after has nothing to report.
        for _ in 0..<2 {
            let later = try await client.sync.synchronizeChanges(
                generation: second, isEnabled: { true }, settingAside: { setAsides += 1 }
            )
            settled = if case .unchanged = later { true } else { false }
        }
        #expect(settled)
        #expect(setAsides == 1)
    }
    @Test func turningSyncOffWhileHistoryIsSetAsideEndsTheRunBeforeItUploads() async throws {
        let first = namespaceKey(account: "account-A", generation: UUID())
        let second = namespaceKey(account: "account-A", generation: UUID())
        let firstCloud = ClipboardTestCloud(); let secondCloud = ClipboardTestCloud()
        let client = ClipboardClient(makeTransport: { $0 == first ? firstCloud : secondCloud })
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("first generation")); try await client.run(scope: first)
        let optIn = ClipboardUnobservedOptIn()

        await #expect(throws: CancellationError.self) {
            _ = try await client.sync.synchronizeChanges(generation: second, isEnabled: { optIn.isOn }, settingAside: {
                try await client.sync.resetAccountBinding()
                try await client.store.insert(entry("waiting copy"))
                optIn.isOn = false
            })
        }

        #expect(await secondCloud.fetchCount() == 0)
        #expect(try await client.store.load().entries.count == 1)
    }
    /// Another copy of the Mac app can be inside its first save, with no history file there yet.
    @Test func aFirstSaveInAnotherAppCopyIsSetAsideByAReset() async throws {
        let first = namespaceKey(account: "account-A", generation: UUID())
        let second = namespaceKey(account: "account-A", generation: UUID())
        let firstCloud = ClipboardTestCloud(); let secondCloud = ClipboardTestCloud()
        let client = ClipboardClient(makeTransport: { $0 == first ? firstCloud : secondCloud })
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingURL = client.root.appendingPathComponent("clipboard-account-binding.json")
        try await client.run(scope: first)
        #expect(!FileManager.default.fileExists(atPath: client.store.url.path))

        let older = entry("first generation")
        let resume = DispatchSemaphore(value: 0)
        let (isStaged, staged) = AsyncThrowingStream<Void, any Error>.makeStream()
        let otherCopy = ClipboardHistoryStore(url: client.store.url, onStep: { step in
            guard step == .indexStaged else { return }
            staged.finish()
            _ = resume.wait(timeout: .now() + 10)
        })
        let saving = Task {
            do { return try await otherCopy.insert(older) } catch { staged.finish(throwing: error); throw error }
        }
        for try await _ in isStaged {}
        let resetting = Task { try await client.sync.resetAccountBinding() }
        try await Task.sleep(for: .milliseconds(300))
        #expect(FileManager.default.fileExists(atPath: bindingURL.path), "The reset didn't wait")
        resume.signal()
        _ = try await saving.value
        try await resetting.value

        #expect(try await client.store.load().entries.isEmpty)
        #expect(try await setAsideEntryIDs(in: client.root) == [[older.id]])
        try await client.run(scope: second)
        #expect(try await secondCloud.fetch().entries.isEmpty)
        #expect(try Data(contentsOf: bindingURL) == JSONEncoder().encode(second))
    }
    @Test func relaunchedServiceFollowsANewSyncGenerationAfterSettingHistoryAside() async throws {
        let first = namespaceKey(account: "account-A", generation: UUID())
        let second = namespaceKey(account: "account-A", generation: UUID())
        let firstCloud = ClipboardTestCloud(); let secondCloud = ClipboardTestCloud()
        let transport: @Sendable (String) -> any ClipboardCloudTransport = { $0 == first ? firstCloud : secondCloud }
        let client = ClipboardClient(makeTransport: transport)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let older = entry("first generation")
        try await client.store.insert(older); try await client.run(scope: first)

        let relaunched = ClipboardClient(reopening: client, makeTransport: transport)
        await #expect(throws: ClipboardCloudError.syncGenerationChanged) { try await relaunched.run(scope: second) }
        try await relaunched.sync.resetAccountBinding()
        let newer = entry("second generation")
        try await relaunched.store.insert(newer); try await relaunched.run(scope: second)
        #expect(try await setAsideEntryIDs(in: client.root) == [[older.id]])
        #expect(Set(try await secondCloud.fetch().entries.keys) == [newer.id])
    }
    @Test(arguments: ClipboardSetAsideCrash.allCases)
    func relaunchAfterAnInterruptedSetAsideSetsHistoryAsideAgainAndFollows(_ crash: ClipboardSetAsideCrash) async throws {
        let first = namespaceKey(account: "account-A", generation: UUID())
        let second = namespaceKey(account: "account-A", generation: UUID())
        let firstCloud = ClipboardTestCloud(); let secondCloud = ClipboardTestCloud()
        let transport: @Sendable (String) -> any ClipboardCloudTransport = { $0 == first ? firstCloud : secondCloud }
        let client = ClipboardClient(makeTransport: transport)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingURL = client.root.appendingPathComponent("clipboard-account-binding.json")
        let older = entry("first generation")
        try await client.store.insert(older); try await client.run(scope: first)

        // What the interrupted set-aside left on disk; the first binding is still there.
        let copy = client.root.appendingPathComponent("clipboard-quarantine-\(UUID().uuidString).json")
        try FileManager.default.copyItem(at: client.store.url, to: copy)
        if crash == .afterEmptySave { try await client.store.save(ClipboardHistoryState()) }

        let relaunched = ClipboardClient(reopening: client, makeTransport: transport)
        await #expect(throws: ClipboardCloudError.syncGenerationChanged) { try await relaunched.run(scope: second) }
        try await relaunched.sync.resetAccountBinding()
        let newer = entry("second generation")
        try await relaunched.store.insert(newer); try await relaunched.run(scope: second)

        #expect(try Data(contentsOf: bindingURL) == JSONEncoder().encode(second))
        let remote = try await secondCloud.fetch()
        #expect(Set(remote.entries.keys) == [newer.id])
        #expect(remote.tombstones[older.id] == nil)
        let setAside = try await setAsideEntryIDs(in: client.root)
        #expect(setAside.allSatisfy { Set($0).isSubset(of: [older.id]) })
        #expect(setAside.contains([older.id]))
        let active = try await relaunched.store.load()
        #expect(!active.entries.contains { $0.id == older.id })
    }
    @Test func otherAccountOrCloudScopeIsAnAccountChangeAndKeepsTheBindingFile() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let generation = UUID()
        let bound = namespaceKey(account: "account-A", generation: generation)
        try await client.store.insert(entry("account A")); try await client.run(scope: bound)
        await #expect(throws: ClipboardCloudError.accountChanged) {
            try await client.run(scope: namespaceKey(account: "account-B", generation: generation))
        }
        await #expect(throws: ClipboardCloudError.accountChanged) {
            try await client.run(scope: namespaceKey(cloudScope: "shared", account: "account-A", generation: generation))
        }
        let stored = try Data(contentsOf: client.root.appendingPathComponent("clipboard-account-binding.json"))
        #expect(try stored == JSONEncoder().encode(bound))
    }
    @Test func unboundHistoryNeverUploadsWhileTheDeviceIsOnAnotherAccount() async throws {
        let cloud = ClipboardTestCloud()
        let client = ClipboardClient(cloud, accountState: ClipboardTestAccount(.available(accountLineage: "account-B")))
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("copied under account A"))

        await #expect(throws: ClipboardCloudError.accountChanged) {
            try await client.run(scope: namespaceKey(account: "account-A", generation: UUID()))
        }
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: client.bindingURL.path))
    }
    @Test func boundHistoryNeverUploadsWhileTheDeviceIsOnAnotherAccount() async throws {
        let cloud = ClipboardTestCloud()
        let account = ClipboardTestAccount(.available(accountLineage: "account-A"))
        let client = ClipboardClient(cloud, accountState: account)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let accountA = namespaceKey(account: "account-A", generation: UUID())
        let synced = entry("synced under account A")
        try await client.store.insert(synced); try await client.run(scope: accountA)

        account.switchTo(.available(accountLineage: "account-B"))
        try await client.store.insert(entry("copied after the device switched accounts"))
        await #expect(throws: ClipboardCloudError.accountChanged) { try await client.run(scope: accountA) }
        #expect(Set(try await cloud.fetch().entries.keys) == [synced.id])
        #expect(try Data(contentsOf: client.bindingURL) == JSONEncoder().encode(accountA))
    }
    @Test(arguments: [
        (ICloudAccountState.temporarilyUnavailable, ICloudAccountGateError.temporarilyUnavailable),
        (.noAccount, .noAccount), (.restricted, .restricted), (.couldNotDetermine, .couldNotDetermine),
    ])
    func unavailableAccountNeverBindsOrUploads(_ state: ICloudAccountState, _ error: ICloudAccountGateError) async throws {
        let cloud = ClipboardTestCloud()
        let client = ClipboardClient(cloud, accountState: ClipboardTestAccount(state))
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("copied under account A"))

        await #expect(throws: error) {
            try await client.run(scope: namespaceKey(account: "account-A", generation: UUID()))
        }
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: client.bindingURL.path))
    }
    @Test func accountSwitchBeforeTheSaveUploadsNothing() async throws {
        let cloud = ClipboardTestCloud()
        let account = ClipboardTestAccount(.available(accountLineage: "account-A"))
        // The device signs in to account B after the run's fetch and before its save.
        await cloud.observeFetches { account.switchTo(.available(accountLineage: "account-B")) }
        let client = ClipboardClient(cloud, accountState: account)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("copied under account A"))

        await #expect(throws: ClipboardCloudError.accountChanged) {
            try await client.run(scope: namespaceKey(account: "account-A", generation: UUID()))
        }
        #expect(await cloud.serial == 0)
        #expect(try await cloud.fetch().entries.isEmpty)
    }
    @Test func accountChecksPerRunAreBounded() async throws {
        let cloud = ClipboardTestCloud()
        let account = ClipboardTestAccount(.available(accountLineage: "account-A"))
        let client = ClipboardClient(cloud, accountState: account)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let accountA = namespaceKey(account: "account-A", generation: UUID())
        // One check before binding, then one before each save attempt.
        func checks(during run: () async throws -> Void) async rethrows -> Int {
            let before = account.checks
            try await run()
            return account.checks - before
        }

        try await client.store.insert(entry("first"))
        let oneSave = try await checks { try await client.run(scope: accountA) }
        let nothingToUpload = try await checks { try await client.run(scope: accountA) }
        try await client.store.insert(entry("second")); await cloud.setConflict()
        let conflictThenSave = try await checks { try await client.run(scope: accountA) }

        #expect(oneSave == 2)
        #expect(nothingToUpload == 1)
        #expect(conflictThenSave == 3)
        #expect(await cloud.serial == 2)
    }
    @Test func checkedAccountRefusesAGenerationThatIsNotANamespaceKey() async throws {
        let cloud = ClipboardTestCloud()
        let account = ClipboardTestAccount(.available(accountLineage: "account-A"))
        let client = ClipboardClient(cloud, accountState: account)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("copied under account A"))

        await #expect(throws: ClipboardCloudError.unavailable) { try await client.run(scope: "account-generation-A") }
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: client.bindingURL.path))
        #expect(account.checks == 0)
    }
    @Test func accountResetDuringARunWaitsForTheRunToUnwind() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingA = try JSONEncoder().encode("account-generation-A")
        let synced = entry("synced")
        try await client.store.insert(synced); try await client.run()
        try await client.store.insert(entry("copied later"))
        await cloud.pauseNextSave()
        let running = Task { try await client.run() }
        try await requireSavePaused(cloud, during: running)

        // The reset stops the run and waits in `beginUnbinding` for it to unwind.
        let resetting = Task.immediate { try await client.sync.resetAccountBinding() }
        #expect(try await setAsideEntryIDs(in: client.root).isEmpty)
        await cloud.resumeSave()

        try await resetting.value
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(Set(try await cloud.fetch().entries.keys) == [synced.id])
        #expect((try? Data(contentsOf: client.bindingURL)) != bindingA)
        #expect(try await setAsideEntryIDs(in: client.root).count == 1)
        #expect(try await client.store.load().entries.isEmpty)
    }
    @Test func stopDuringThePreBindAccountCheckBindsNothing() async throws {
        let cloud = ClipboardTestCloud()
        let account = ClipboardTestAccount(.available(accountLineage: "account-A"))
        let client = ClipboardClient(cloud, accountState: account)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("copied under account A"))

        account.holdNextCheck()
        let running = Task { try await client.run(scope: namespaceKey(account: "account-A", generation: UUID())) }
        await account.checkHeld()
        client.sync.stop()
        account.release(answering: .available(accountLineage: "account-A"))
        #expect(!account.holdTimedOut)

        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(!FileManager.default.fileExists(atPath: client.bindingURL.path))
        #expect(await cloud.fetchCount() == 0)
        #expect(await cloud.serial == 0)
    }
    @Test func accountResetDuringThePreBindAccountCheckBindsNothing() async throws {
        let cloud = ClipboardTestCloud()
        let account = ClipboardTestAccount(.available(accountLineage: "account-A"))
        let client = ClipboardClient(cloud, accountState: account)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("never synced"))

        account.holdNextCheck()
        let running = Task { try await client.run(scope: namespaceKey(account: "account-A", generation: UUID())) }
        await account.checkHeld()
        try await client.sync.resetAccountBinding(includingUnboundHistory: true)
        let leftByReset = try? Data(contentsOf: client.bindingURL)
        account.release(answering: .available(accountLineage: "account-A"))
        #expect(!account.holdTimedOut)

        await #expect(throws: CancellationError.self) { try await running.value }
        #expect((try? Data(contentsOf: client.bindingURL)) == leftByReset)
        #expect(await cloud.fetchCount() == 0)
        #expect(await cloud.serial == 0)
    }
    @Test func secondSyncDuringThePreBindAccountCheckIsBusy() async throws {
        let cloud = ClipboardTestCloud()
        let account = ClipboardTestAccount(.available(accountLineage: "account-A"))
        let client = ClipboardClient(cloud, accountState: account)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let accountA = namespaceKey(account: "account-A", generation: UUID())
        let copy = entry("copied under account A")
        try await client.store.insert(copy)

        account.holdNextCheck()
        let first = Task { try await client.run(scope: accountA) }
        await account.checkHeld()
        await #expect(throws: ClipboardCloudError.busy) { try await client.run(scope: accountA) }
        account.release(answering: .available(accountLineage: "account-A"))
        #expect(!account.holdTimedOut)

        #expect(try await first.value.entries.map(\.id) == [copy.id])
        #expect(Set(try await cloud.fetch().entries.keys) == [copy.id])
    }
    @Test func failedAccountCheckLeavesTheServiceReadyForTheNextRun() async throws {
        let cloud = ClipboardTestCloud()
        let account = ClipboardTestAccount(.available(accountLineage: "account-B"))
        let client = ClipboardClient(cloud, accountState: account)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let accountA = namespaceKey(account: "account-A", generation: UUID())
        let copy = entry("copied under account A")
        try await client.store.insert(copy)

        await #expect(throws: ClipboardCloudError.accountChanged) { try await client.run(scope: accountA) }
        account.switchTo(.available(accountLineage: "account-A"))
        try await client.run(scope: accountA)

        #expect(Set(try await cloud.fetch().entries.keys) == [copy.id])
    }
    @Test func everySaveAttemptChecksTheAccount() async throws {
        let clock = RetryClock()
        let retry = CloudKitOperationRetry(now: { clock.now }, sleep: { clock.advance($0) })
        let cloud = ClipboardTestCloud()
        await cloud.rateLimitSaves(1)
        let account = ClipboardTestAccount(.available(accountLineage: "account-A"))
        let client = ClipboardClient(cloud, retry: retry, accountState: account)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("copied under account A"))

        try await client.run(scope: namespaceKey(account: "account-A", generation: UUID()))

        // One check before binding, then one before each of the two save attempts.
        #expect(account.checks == 3)
        #expect(await cloud.serial == 1)
    }
    @Test func matchingAccountSyncsAsBefore() async throws {
        let cloud = ClipboardTestCloud()
        let client = ClipboardClient(cloud, accountState: ClipboardTestAccount(.available(accountLineage: "account-A")))
        defer { try? FileManager.default.removeItem(at: client.root) }
        let accountA = namespaceKey(account: "account-A", generation: UUID())
        let clip = entry("copied under account A")
        try await client.store.insert(clip); try await client.run(scope: accountA)

        #expect(Set(try await cloud.fetch().entries.keys) == [clip.id])
        #expect(try Data(contentsOf: client.bindingURL) == JSONEncoder().encode(accountA))
    }
    @Test func pinnedFilesTransferBytesAndUnpinnedReferencesStayLocal() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root); try? FileManager.default.removeItem(at: b.root) }
        try FileManager.default.createDirectory(at: a.root, withIntermediateDirectories: true)
        let source = a.root.appendingPathComponent("example.txt"); try Data("actual file".utf8).write(to: source)
        let clip = ClipboardEntry(items: [.init(representations: [.init(type: "public.file-url", data: Data(source.absoluteString.utf8))])])
        try await a.store.insert(clip); try await a.run()
        #expect(try await b.run().entries.isEmpty)
        try await a.store.setPinned(true, id: clip.id)
        try FileManager.default.removeItem(at: source)
        try await a.run()
        let wire = try #require(try await cloud.fetch().entries[clip.id])
        let payload = try JSONDecoder().decode(ClipboardCloudPayload.self, from: wire)
        #expect(!payload.entry.fileURLs.contains { $0.path.contains(a.root.path) })
        #expect(try await a.store.load().entries.first?.hasBeenShared == true)
        let downloaded = try #require(try await b.run().entries.first)
        let file = try #require(b.files.resolvedFileURLs(for: downloaded).first)
        #expect(try Data(contentsOf: file) == Data("actual file".utf8))
        try await a.store.setPinned(false, id: clip.id); try await a.run()
        #expect(try await b.run().entries.first?.isPinned == false)
    }
    @Test func stopCancelsPendingWriteAndTheNextRunUploads() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("cancel"))
        await cloud.pauseNextSave()
        let running = Task { try await client.run() }
        for _ in 0..<10_000 {
            if await cloud.hasPaused() { break }
            await Task.yield()
        }
        #expect(await cloud.hasPaused())
        client.sync.stop(); await cloud.resumeSave()
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(try await cloud.fetch().entries.isEmpty)
        try await client.run()
        #expect(try await cloud.fetch().entries.count == 1)
    }
    @Test func tryAgainDuringAnUploadThatIsRefusedLeavesNoDelay() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("refused"))
        await cloud.pauseNextSave(thenThrow: CKError(.quotaExceeded))
        let run = Task { try await client.run() }
        try await requireSavePaused(cloud, during: run)
        client.sync.endUploadDelay()
        await cloud.resumeSave()
        await #expect(throws: CKError.self) { try await run.value }
        try await client.run()
        #expect(try await cloud.fetch().entries.count == 1)
    }

    @Test func anUploadItsCallerCancelledDoesNotDelayTheNextOne() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("cancelled"))
        await cloud.pauseNextSave(thenThrow: CKError(.operationCancelled))
        let run = Task { try await client.run() }
        try await requireSavePaused(cloud, during: run)
        run.cancel(); await cloud.resumeSave()
        await #expect(throws: (any Error).self) { try await run.value }
        try await client.run()
        #expect(try await cloud.fetch().entries.count == 1)
    }

    @Test func syncAfterStopWaitsForTheStoppedRunInsteadOfReportingBusy() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let clip = entry("upload after restart")
        try await client.store.insert(clip)
        await cloud.pauseNextSave()
        let stopped = Task { try await client.run() }
        try await requireSavePaused(cloud, during: stopped)

        client.sync.stop()
        let restarted = client.startRun()
        await cloud.resumeSave()

        await #expect(throws: CancellationError.self) { try await stopped.value }
        #expect(try await restarted.value.entries.map(\.id) == [clip.id])
        #expect(Set(try await cloud.fetch().entries.keys) == [clip.id])
    }

    @Test func stopEndsASyncWaitingForTheStoppedRun() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("stays local"))
        await cloud.pauseNextSave()
        let stopped = Task { try await client.run() }
        try await requireSavePaused(cloud, during: stopped)

        client.sync.stop()
        let waiting = client.startRun()
        client.sync.stop()
        await cloud.resumeSave()

        await #expect(throws: CancellationError.self) { try await waiting.value }
        await #expect(throws: CancellationError.self) { try await stopped.value }
        #expect(await cloud.fetchCount() == 1)
        #expect(try await cloud.fetch().entries.isEmpty)
    }

    @Test func stopRevokesAnAdmissionTheWaitingSyncHasNotClaimed() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("stays local"))
        await cloud.pauseNextSave()
        // The defer runs in the main-actor turn that admits the waiting sync, before it resumes.
        let stopped = Task {
            defer { client.sync.stop() }
            try await client.run()
        }
        try await requireSavePaused(cloud, during: stopped)

        client.sync.stop()
        let waiting = client.startRun()
        await cloud.resumeSave()

        await #expect(throws: CancellationError.self) { try await stopped.value }
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(await cloud.fetchCount() == 1)
        #expect(try await cloud.fetch().entries.isEmpty)
    }

    @Test func overlappingSyncReportsBusy() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let clip = entry("in flight")
        try await client.store.insert(clip)
        await cloud.pauseNextSave()
        let running = Task { try await client.run() }
        try await requireSavePaused(cloud, during: running)

        await #expect(throws: ClipboardCloudError.busy) { try await client.run() }
        await cloud.resumeSave()

        #expect(try await running.value.entries.map(\.id) == [clip.id])
        #expect(await cloud.fetchCount() == 1)
    }

    @Test func reopenedServiceSyncsWhileTheStoppedRunUnwinds() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let clip = entry("synced after reopening")
        try await client.store.insert(clip)
        await cloud.pauseNextSave()
        let stopped = Task { try await client.run() }
        try await requireSavePaused(cloud, during: stopped)
        client.sync.stop()

        let reopened = ClipboardClient(reopening: client, cloud)
        #expect(try await reopened.run().entries.map(\.id) == [clip.id])
        await cloud.resumeSave()

        await #expect(throws: CancellationError.self) { try await stopped.value }
        let stored = try await client.store.load().entries
        #expect(stored.map { $0.id } == [clip.id])
        #expect(stored.allSatisfy { $0.hasBeenShared })
        #expect(Set(try await cloud.fetch().entries.keys) == [clip.id])
    }

    @Test func waitingSyncIsRefusedWhenItsOptInEndsBeforeAdmission() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let clip = entry("stays local")
        try await client.store.insert(clip)
        await cloud.pauseNextSave()
        let stopped = Task { try await client.run() }
        try await requireSavePaused(cloud, during: stopped)

        client.sync.stop()
        let optIn = ClipboardOptIn()
        let waiting = client.startRun(isEnabled: { optIn.isOn })
        optIn.isOn = false
        await cloud.resumeSave()

        await #expect(throws: CancellationError.self) { try await stopped.value }
        #expect(try await waiting.value.entries.map(\.id) == [clip.id])
        #expect(await cloud.fetchCount() == 1)
        #expect(try await cloud.fetch().entries.isEmpty)
    }

    @Test func runStopsWhenItsOptInEndsMidRun() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("stays local"))
        await cloud.pauseNextSave()
        let optIn = ClipboardOptIn()
        let running = client.startRun(isEnabled: { optIn.isOn })
        try await requireSavePaused(cloud, during: running)

        #expect(!client.sync.pendingEntryIDs.isEmpty)
        optIn.isOn = false
        let stopped = await eventually { client.sync.pendingEntryIDs.isEmpty }
        await cloud.resumeSave()

        #expect(stopped, "The run kept syncing after its opt-in ended")
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(await cloud.fetchCount() == 1)
        #expect(try await cloud.fetch().entries.isEmpty)
    }

    @Test func stoppedRunReportsCancellationWhenItsTransportFails() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("stays local"))
        await cloud.pauseNextSave(thenThrow: CKError(.operationCancelled))
        let optIn = ClipboardOptIn()
        let running = client.startRun(isEnabled: { optIn.isOn })
        try await requireSavePaused(cloud, during: running)

        #expect(!client.sync.pendingEntryIDs.isEmpty)
        optIn.isOn = false
        let stopped = await eventually { client.sync.pendingEntryIDs.isEmpty }
        await cloud.resumeSave()

        #expect(stopped, "The run kept syncing after its opt-in ended")
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(try await cloud.fetch().entries.isEmpty)
    }

    @Test func runRechecksAnUnobservedOptInAfterItsSave() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("stays unacknowledged"))
        await cloud.pauseNextSave()
        let optIn = ClipboardUnobservedOptIn()
        let running = client.startRun(isEnabled: { optIn.isOn })
        try await requireSavePaused(cloud, during: running)

        optIn.isOn = false
        await cloud.resumeSave()

        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(await cloud.fetchCount() == 1)
        let stored = try await client.store.load().entries
        #expect(stored.count == 1)
        #expect(stored.allSatisfy { !$0.hasBeenShared })
    }

    @Test func runStoppedDuringItsLastLocalWriteReportsNoUpdate() async throws {
        let cloud = ClipboardTestCloud()
        let isOn = Mutex(true)
        let stopsAtNextWrite = Mutex(false)
        let client = ClipboardClient(onStoreStep: { step in
            guard step == .indexReplaced, stopsAtNextWrite.withLock({ $0 }) else { return }
            isOn.withLock { $0 = false }
        }, makeTransport: { _ in cloud })
        defer { try? FileManager.default.removeItem(at: client.root) }
        let clip = entry("uploaded as sync turned off")
        try await client.store.insert(clip)
        stopsAtNextWrite.withLock { $0 = true }

        await #expect(throws: CancellationError.self) { try await client.run(isEnabled: { isOn.withLock { $0 } }) }

        #expect(Set(try await cloud.fetch().entries.keys) == [clip.id])
        #expect(try await client.store.load().entries.map(\.hasBeenShared) == [true])
    }

    @Test func finishedRunStopsWatchingItsOptIn() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        weak var released: ClipboardOptIn?
        do {
            let optIn = ClipboardOptIn()
            released = optIn
            try await client.run(isEnabled: { optIn.isOn })
        }
        let watchEnded = await eventually { released == nil }
        #expect(watchEnded, "The opt-in watch outlived its run")
    }

    @Test func syncWithItsOptInOffStopsTheRunBeforeWaiting() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let clip = entry("stays local")
        try await client.store.insert(clip)
        await cloud.pauseNextSave()
        let running = Task { try await client.run() }
        try await requireSavePaused(cloud, during: running)

        #expect(!client.sync.pendingEntryIDs.isEmpty)
        let disabled = client.startRun(isEnabled: { false })
        #expect(client.sync.pendingEntryIDs.isEmpty)
        await cloud.resumeSave()

        #expect(try await disabled.value.entries.map(\.id) == [clip.id])
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(await cloud.fetchCount() == 1)
        #expect(try await cloud.fetch().entries.isEmpty)
    }

    @Test func rejectsOversizedPinnedPayloadBeforeUpload() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let huge = ClipboardEntry(items: [.init(representations: [.init(type: "public.png", data: Data(count: ClipboardHistoryState.entryByteLimit + 1))])], pinnedAt: Date())
        try await client.store.insert(huge)
        await #expect(throws: ClipboardCloudError.payloadTooLarge) { try await client.run() }
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect(try await client.store.load().entries.count == 1)
    }

    @Test func sameNamedFilesStayDistinctAndRepeatCaptureDeduplicates() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root); try? FileManager.default.removeItem(at: b.root) }
        var originals: [ClipboardEntry] = []
        for folder in ["one", "two"] {
            let directory = a.root.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let source = directory.appendingPathComponent("report.txt")
            try Data(folder.utf8).write(to: source)
            let clip = ClipboardEntry(items: [.init(representations: [.init(type: "public.file-url", data: Data(source.absoluteString.utf8))])])
            originals.append(clip)
            try await a.store.insert(clip); try await a.store.setPinned(true, id: clip.id)
        }
        try await a.run()
        let downloaded = try await b.run()
        #expect(downloaded.entries.count == 2)
        #expect(Set(downloaded.entries.map(\.fingerprint)) == Set(originals.map(\.fingerprint)))
        try await a.run()
        let original = try #require(originals.first)
        try await a.store.insert(ClipboardEntry(items: original.items))
        #expect(try await a.store.load().entries.count == 2)
    }

    @Test func neverSyncedHistorySurvivesAccountReset() async throws {
        let client = ClipboardClient(ClipboardTestCloud())
        defer { try? FileManager.default.removeItem(at: client.root) }
        let local = entry("local pin", pinned: true)
        try await client.store.insert(local)
        var settingAsideCalls = 0
        try await client.sync.resetAccountBinding(settingAside: { settingAsideCalls += 1 })
        #expect(settingAsideCalls == 0)
        #expect(try await setAsideEntryIDs(in: client.root) == [])
        #expect(try await client.store.load().entries.map(\.id) == [local.id])
    }

    @Test func accountResetIncludingUnboundHistorySetsItAside() async throws {
        let client = ClipboardClient(ClipboardTestCloud())
        defer { try? FileManager.default.removeItem(at: client.root) }
        let local = entry("never synced")
        try await client.store.insert(local)
        var settingAsideCalls = 0
        try await client.sync.resetAccountBinding(includingUnboundHistory: true, settingAside: { settingAsideCalls += 1 })
        #expect(settingAsideCalls == 1)
        #expect(try await setAsideEntryIDs(in: client.root) == [[local.id]])
        #expect(try await client.store.load().entries.isEmpty)
    }

    @Test func accountResetStopsWhenSettingAsideThrows() async throws {
        struct SettingAsideFailure: Error {}
        let client = ClipboardClient(ClipboardTestCloud())
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingURL = client.root.appendingPathComponent("clipboard-account-binding.json")
        let synced = entry("synced")
        try await client.store.insert(synced); try await client.run()
        let binding = try Data(contentsOf: bindingURL)

        await #expect(throws: SettingAsideFailure.self) {
            try await client.sync.resetAccountBinding(settingAside: { throw SettingAsideFailure() })
        }

        #expect(try Data(contentsOf: bindingURL) == binding)
        #expect(try await client.store.load().entries.map(\.id) == [synced.id])
        #expect(try await setAsideEntryIDs(in: client.root) == [])
    }

    @Test func failedAccountResetKeepsUnboundHistoryOutOfTheNextAccount() async throws {
        struct SettingAsideFailure: Error {}
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingURL = client.root.appendingPathComponent("clipboard-account-binding.json")
        let older = entry("never synced")
        try await client.store.insert(older)

        await #expect(throws: SettingAsideFailure.self) {
            try await client.sync.resetAccountBinding(includingUnboundHistory: true,
                                                      settingAside: { throw SettingAsideFailure() })
        }
        await #expect(throws: ClipboardCloudError.syncGenerationChanged) {
            try await client.run(scope: "account-generation-B")
        }
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect(try Data(contentsOf: bindingURL) == JSONEncoder().encode("clipboard-reset-pending"))

        try await client.sync.resetAccountBinding()
        #expect(try await setAsideEntryIDs(in: client.root) == [[older.id]])
        #expect(try await client.store.load().entries.isEmpty)

        try await client.run(scope: "account-generation-B")
        #expect(try await cloud.fetch().entries.isEmpty)
    }

    @Test func failedAccountResetBlocksTheNextAccountAfterARelaunch() async throws {
        struct SettingAsideFailure: Error {}
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingURL = client.root.appendingPathComponent("clipboard-account-binding.json")
        let bindingB = try JSONEncoder().encode("account-generation-B")
        let older = entry("never synced")
        try await client.store.insert(older)
        await #expect(throws: SettingAsideFailure.self) {
            try await client.sync.resetAccountBinding(includingUnboundHistory: true,
                                                      settingAside: { throw SettingAsideFailure() })
        }

        let relaunched = ClipboardClient(reopening: client, cloud)
        await #expect(throws: ClipboardCloudError.syncGenerationChanged) {
            try await relaunched.run(scope: "account-generation-B")
        }
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect((try? Data(contentsOf: bindingURL)) != bindingB)

        try await relaunched.sync.resetAccountBinding()
        #expect(try await setAsideEntryIDs(in: client.root) == [[older.id]])
        #expect(try await relaunched.store.load().entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: bindingURL.path))

        try await relaunched.run(scope: "account-generation-B")
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect(try Data(contentsOf: bindingURL) == bindingB)
    }

    @Test func accountResetBusyBehindAnotherResetBlocksTheNextAccountAfterARelaunch() async throws {
        struct SettingAsideFailure: Error {}
        let gate = ClipboardRetrySleepGate()
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingURL = client.root.appendingPathComponent("clipboard-account-binding.json")
        let bindingB = try JSONEncoder().encode("account-generation-B")
        let older = entry("never synced")
        try await client.store.insert(older)
        let holding = Task {
            try await client.sync.resetAccountBinding(includingUnboundHistory: true, settingAside: {
                try await gate.wait()
                throw SettingAsideFailure()
            })
        }

        let held = await eventually { gate.isWaiting }
        if !held { holding.cancel() }
        try #require(held, "The first reset never reached its set-aside")
        await #expect(throws: ClipboardCloudError.busy) {
            try await client.sync.resetAccountBinding(includingUnboundHistory: true)
        }

        let relaunched = ClipboardClient(reopening: client, cloud)
        await #expect(throws: ClipboardCloudError.syncGenerationChanged) {
            try await relaunched.run(scope: "account-generation-B")
        }
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect((try? Data(contentsOf: bindingURL)) != bindingB)

        // The first reset fails without setting anything aside, as if its process ended.
        gate.release()
        await #expect(throws: SettingAsideFailure.self) { try await holding.value }

        try await relaunched.sync.resetAccountBinding()
        #expect(try await setAsideEntryIDs(in: client.root) == [[older.id]])
        #expect(try await relaunched.store.load().entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: bindingURL.path))

        try await relaunched.run(scope: "account-generation-B")
        #expect(try await cloud.fetch().entries.isEmpty)
    }

    @Test func newerResetKeepsTheMarkerWhenAnEarlierResetFinishes() async throws {
        let gate = ClipboardRetrySleepGate()
        let cloud = ClipboardTestCloud()
        let client = ClipboardClient(cloud, resetStep: { step in
            if step == .historyCleared { try await gate.wait() }
        })
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingURL = client.root.appendingPathComponent("clipboard-account-binding.json")
        let bindingB = try JSONEncoder().encode("account-generation-B")
        let marker = try JSONEncoder().encode("clipboard-reset-pending")
        let older = entry("never synced")
        try await client.store.insert(older)
        let first = Task { try await client.sync.resetAccountBinding(includingUnboundHistory: true) }

        let held = await eventually { gate.isWaiting }
        if !held { first.cancel() }
        try #require(held, "The first reset never cleared history")
        let newer = entry("copied during the first reset")
        try await client.store.insert(newer)
        await #expect(throws: ClipboardCloudError.busy) {
            try await client.sync.resetAccountBinding(includingUnboundHistory: true)
        }
        gate.release()
        try await first.value
        #expect((try? Data(contentsOf: bindingURL)) == marker)

        let relaunched = ClipboardClient(reopening: client, cloud)
        await #expect(throws: ClipboardCloudError.syncGenerationChanged) {
            try await relaunched.run(scope: "account-generation-B")
        }
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect((try? Data(contentsOf: bindingURL)) != bindingB)

        try await relaunched.sync.resetAccountBinding()
        #expect(Set(try await setAsideEntryIDs(in: client.root)) == [[older.id], [newer.id]])
        #expect(try await relaunched.store.load().entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: bindingURL.path))

        try await relaunched.run(scope: "account-generation-B")
        #expect(try await cloud.fetch().entries.isEmpty)
    }

    @Test(arguments: ClipboardSetAsideCrash.allCases)
    func relaunchAfterAnInterruptedSetAsideBlocksTheNextAccount(_ crash: ClipboardSetAsideCrash) async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingURL = client.root.appendingPathComponent("clipboard-account-binding.json")
        let bindingB = try JSONEncoder().encode("account-generation-B")
        let older = entry("never synced")
        try await client.store.insert(older)

        // What an interrupted unbound set-aside leaves on disk: the reset marker and a copy.
        let marker = try JSONEncoder().encode("clipboard-reset-pending")
        try marker.write(to: bindingURL, options: .atomic)
        let copy = client.root.appendingPathComponent("clipboard-quarantine-\(UUID().uuidString).json")
        try FileManager.default.copyItem(at: client.store.url, to: copy)
        if crash == .afterEmptySave { try await client.store.save(ClipboardHistoryState()) }

        let relaunched = ClipboardClient(reopening: client, cloud)
        await #expect(throws: ClipboardCloudError.syncGenerationChanged) {
            try await relaunched.run(scope: "account-generation-B")
        }
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect(try Data(contentsOf: bindingURL) == marker)

        try await relaunched.sync.resetAccountBinding()
        #expect(!FileManager.default.fileExists(atPath: bindingURL.path))
        #expect(try await ClipboardHistoryStore(url: copy).load().entries.map(\.id) == [older.id])
        #expect(try await relaunched.store.load().entries.isEmpty)

        try await relaunched.run(scope: "account-generation-B")
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect(try Data(contentsOf: bindingURL) == bindingB)
    }

    @Test func resetMarkerIsAStringNoOlderBuildReadsAsABinding() async throws {
        struct SettingAsideFailure: Error {}
        let client = ClipboardClient(ClipboardTestCloud())
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingURL = client.root.appendingPathComponent("clipboard-account-binding.json")
        try await client.store.insert(entry("never synced"))
        await #expect(throws: SettingAsideFailure.self) {
            try await client.sync.resetAccountBinding(includingUnboundHistory: true,
                                                      settingAside: { throw SettingAsideFailure() })
        }

        // Every build since #138 decodes the binding file as a JSON string.
        let stored = try JSONDecoder().decode(String.self, from: Data(contentsOf: bindingURL))
        #expect(stored == "clipboard-reset-pending")
        // Builds from #340 classify a string that isn't a namespace key as another account.
        #expect(ICloudSyncNamespaceBinding(namespaceKey: CloudSyncNamespaceKey(rawValue: stored)) == nil)
    }

    @Test func accountResetIncludingUnboundHistoryLeavesNoBindingFile() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let bindingURL = client.root.appendingPathComponent("clipboard-account-binding.json")
        try await client.store.insert(entry("never synced"))

        try await client.sync.resetAccountBinding(includingUnboundHistory: true)
        #expect(!FileManager.default.fileExists(atPath: bindingURL.path))

        try await client.run(scope: "account-generation-B")
        #expect(try await cloud.fetch().entries.isEmpty)
        #expect(try Data(contentsOf: bindingURL) == JSONEncoder().encode("account-generation-B"))
    }

    @Test func unchangedSyncDoesNotWriteAnotherManifest() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("unchanged"))
        try await client.run()
        let first = try await cloud.fetch().version
        try await client.run(); try await client.run()
        #expect(try await cloud.fetch().version == first)
    }

    @Test func idlePassesNeverReadTheHistory() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("one")); try await client.store.insert(entry("two", pinned: true))
        try await client.settle()
        let loads = await client.store.loadCount, fetches = await cloud.fetchCount()
        for _ in 0..<5 { #expect(try await client.runForChanges() == nil) }
        #expect(await client.store.loadCount == loads)
        #expect(await cloud.fetchCount() == fetches + 5, "Every pass still checks iCloud")
        #expect(try await client.run().entries.count == 2, "synchronize always returns the history")
    }

    @Test func aChangeFromAnotherStoreIsUploadedByTheNextPass() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("mine"))
        try await client.settle()
        let other = entry("from another process")
        try await ClipboardHistoryStore(url: client.store.url).insert(other)
        #expect(try await client.runForChanges()?.entries.contains { $0.id == other.id } == true)
        #expect(try await cloud.fetch().entries[other.id] != nil)
    }

    @Test func aHistoryFileReplacedByAnOlderCopyIsReadAgain() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("kept"))
        let older = try Data(contentsOf: client.store.url)
        try await client.store.insert(entry("newer"))
        try await client.settle()
        try older.write(to: client.store.url, options: .atomic)
        #expect(try await client.runForChanges()?.entries.count == 2)
        #expect(try await client.store.load().entries.count == 2)
    }

    @Test func aRemoteChangeArrivesOnTheNextPass() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root); try? FileManager.default.removeItem(at: b.root) }
        try await a.store.insert(entry("first"))
        try await a.settle()
        let second = entry("second")
        try await b.store.insert(second); try await b.run()
        #expect(try await a.runForChanges()?.entries.contains { $0.id == second.id } == true)
        try await a.settle()
        try await b.store.delete(id: second.id); try await b.run()
        #expect(try await a.runForChanges()?.entries.contains { $0.id == second.id } == false)
    }

    @Test func aMissingSharedFileIsRestoredAfterTheHistorySettled() async throws {
        let client = ClipboardClient(ClipboardTestCloud())
        defer { try? FileManager.default.removeItem(at: client.root) }
        let source = client.root.appendingPathComponent("source.txt")
        try FileManager.default.createDirectory(at: client.root, withIntermediateDirectories: true)
        try Data("shared bytes".utf8).write(to: source)
        let file = ClipboardEntry(items: [.init(representations: [
            .init(type: "public.file-url", data: Data(source.absoluteString.utf8))
        ])])
        try await client.store.insert(file)
        let pinned = try await client.store.setPinned(true, id: file.id)
        try await client.settle()
        let owned = try #require(pinned.entries.first?.ownedFiles.first)
        let copy = try client.files.url(for: owned)
        try FileManager.default.removeItem(at: copy)
        #expect(try await client.runForChanges() != nil)
        #expect(try Data(contentsOf: copy) == Data("shared bytes".utf8))
    }

    /// The app clears an unchanged pass's pending marks, so it must not get one for a file just pinned.
    @Test func aFilePinnedWhileAnIdlePassChecksFilesIsUploadedByThatPass() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        let source = client.root.appendingPathComponent("local.txt")
        try FileManager.default.createDirectory(at: client.root, withIntermediateDirectories: true)
        try Data("local bytes".utf8).write(to: source)
        let file = ClipboardEntry(items: [.init(representations: [
            .init(type: "public.file-url", data: Data(source.absoluteString.utf8))
        ])])
        try await client.store.insert(entry("shared"))
        try await client.store.insert(file)
        let pinsFile = ClipboardUnobservedOptIn()
        pinsFile.isOn = false
        let sync = ClipboardCloudSyncService(store: client.store, syncRootURL: client.root,
                                             makeTransport: { _ in cloud }, settledCheck: {
            guard pinsFile.isOn else { return }
            pinsFile.isOn = false
            try await client.store.setPinned(true, id: file.id)
        })
        func isUnchanged() async throws -> Bool {
            if case .unchanged = try await sync.synchronizeChanges(generation: "account-generation-A", isEnabled: { true }) { true } else { false }
        }
        for _ in 0..<6 where try await isUnchanged() { break }
        #expect(try await cloud.fetch().entries[file.id] == nil)

        pinsFile.isOn = true
        #expect(try await !isUnchanged())
        #expect(!pinsFile.isOn, "The pass never checked the settled files")
        #expect(try await cloud.fetch().entries[file.id] != nil)
    }

    @Test func aResultDroppedByStopIsReturnedAgain() async throws {
        let client = ClipboardClient(ClipboardTestCloud())
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("dropped"))
        try await client.settle()
        client.sync.stop()
        #expect(try await client.runForChanges()?.entries.count == 1)
    }

    @Test func anOutageDoesNotReadTheHistoryAndTheNextPassCatchesUp() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root); try? FileManager.default.removeItem(at: b.root) }
        try await a.store.insert(entry("before the outage"))
        try await a.settle()
        let loads = await a.store.loadCount
        await cloud.setUnavailable(true)
        for _ in 0..<3 {
            await #expect(throws: ClipboardCloudError.unavailable) { try await a.runForChanges() }
        }
        await cloud.setUnavailable(false)
        #expect(try await a.runForChanges() == nil)
        #expect(await a.store.loadCount == loads)
        await cloud.setUnavailable(true)
        await #expect(throws: ClipboardCloudError.unavailable) { try await a.runForChanges() }
        await cloud.setUnavailable(false)
        let missed = entry("sent during the outage")
        try await b.store.insert(missed); try await b.run()
        #expect(try await a.runForChanges()?.entries.contains { $0.id == missed.id } == true)
    }

    @Test func aCopyMadeDuringASlowFetchIsUploadedByThatPass() async throws {
        let cloud = ClipboardTestCloud(); let client = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: client.root) }
        try await client.store.insert(entry("settled"))
        try await client.settle()
        await cloud.pauseNextFetch()
        let run = Task { try await client.runForChanges() }
        let paused = await cloud.fetchPaused()
        try #require(paused, "The fetch never paused")
        let copy = entry("copied during the fetch")
        try await client.store.insert(copy)
        await cloud.resumeFetch()
        #expect(try await run.value?.entries.contains { $0.id == copy.id } == true)
        #expect(try await cloud.fetch().entries[copy.id] != nil)
    }

    @Test func payloadWorkerReusesUnchangedFilesAndEncoding() async throws {
        let client = ClipboardClient(ClipboardTestCloud())
        defer { try? FileManager.default.removeItem(at: client.root) }
        let file = ClipboardOwnedFile(id: UUID(), name: "sample.txt", relativePath: "sample.txt")
        var clip = entry("file", pinned: true)
        clip.ownedFiles = [file]; clip.hasBeenShared = true
        let bytes = try JSONEncoder().encode(ClipboardCloudPayload(entry: clip, files: [file.id: Data("sample".utf8)]))
        let remote = ClipboardCloudSnapshot(entries: [clip.id: bytes])
        let worker = ClipboardPayloadWorker(store: client.store, files: client.files)
        _ = try await worker.prepare(remote, cancellation: ClipboardCloudCancellation())
        let decodes = await worker.decodeCount, encodes = await worker.encodeCount, imports = await worker.importCount
        _ = try await worker.prepare(remote, cancellation: ClipboardCloudCancellation())
        #expect(await worker.decodeCount == decodes)
        #expect(await worker.encodeCount == encodes)
        #expect(await worker.importCount == imports)
        #expect(try Data(contentsOf: client.files.url(for: file)) == Data("sample".utf8))
    }

    @Test func twoDevicesStopUploadingAClipWithSeveralFiles() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root); try? FileManager.default.removeItem(at: b.root) }
        let clip = try await a.pinFiles(["one", "two", "three", "four", "five"])
        try await a.run(); try await b.run()
        let settled = await cloud.serial
        for _ in 0..<20 { try await a.run(); try await b.run() }
        #expect(await cloud.serial == settled, "No pass after the first exchange may upload")
        let received = try #require(try await b.store.load().entries.first { $0.id == clip.id })
        #expect(try b.files.resolvedFileURLs(for: received).map { try String(contentsOf: $0, encoding: .utf8) }
            == ["one", "two", "three", "four", "five"])
    }

    @Test func equalPayloadsEncodeAlikeInTheFormatOlderBuildsRead() throws {
        let files = Dictionary(uniqueKeysWithValues: (0..<6).map { (UUID(), Data("file \($0)".utf8)) })
        let clip = entry("several files", pinned: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let encodings = try Set((0..<20).map { _ in
            let copy = Dictionary(uniqueKeysWithValues: files.shuffled().map { ($0.key, $0.value) })
            return try encoder.encode(ClipboardCloudPayload(entry: clip, files: copy))
        })
        #expect(encodings.count == 1)
        let older = try JSONDecoder().decode(OlderClipboardPayload.self, from: try #require(encodings.first))
        #expect(older.files == files)
        #expect(older.entry == clip)
        let read = try JSONDecoder().decode(ClipboardCloudPayload.self, from: try encoder.encode(older))
        #expect(read.files == files)
    }

    /// Bytes this build would write differently stay as they are, along with any field it doesn't know.
    @Test func aPayloadAnotherBuildWroteIsNotUploadedAgain() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root); try? FileManager.default.removeItem(at: b.root) }
        let clip = try await a.pinFiles(["one", "two"])
        try await a.run()
        var rewritten = try await cloud.fetch()
        let ours = try #require(rewritten.entries[clip.id])
        var object = try #require(try JSONSerialization.jsonObject(with: ours) as? [String: Any])
        let files = try #require(object["files"] as? [String])
        try #require(files.count == 4)
        object["files"] = [files[2], files[3], files[0], files[1]]
        object["addedByANewerBuild"] = true
        let theirs = try JSONSerialization.data(withJSONObject: object)
        rewritten.entries[clip.id] = theirs
        try await cloud.save(rewritten, cancellation: ClipboardCloudCancellation())
        let version = await cloud.serial
        for _ in 0..<3 { try await a.run(); try await b.run() }
        #expect(await cloud.serial == version)
        #expect(try await cloud.fetch().entries[clip.id] == theirs)

        // A real change still goes out over the other build's bytes.
        let unpinned = try await b.store.setPinned(false, id: clip.id)
        try await b.run()
        #expect(await cloud.serial == version + 1)
        #expect(try await a.run().entries.map(\.modifiedAt) == unpinned.entries.map(\.modifiedAt))
    }

    @Test func aSharedFileTheUserCannotCopyIsRestoredByTheNextFullPass() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root); try? FileManager.default.removeItem(at: b.root) }
        _ = try await a.pinFiles(["shared bytes"])
        try await a.run(); try await b.settle()
        let file = try #require(try await b.store.load().entries.first?.ownedFiles.first)
        let copy = try b.files.url(for: file)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: copy.path)
        try #require(!FileManager.default.isReadableFile(atPath: copy.path))
        try await b.run()
        #expect(try Data(contentsOf: copy) == Data("shared bytes".utf8))

        try Data("shared".utf8).write(to: copy)
        try await b.store.insert(entry("makes the next pass a full one"))
        try await b.run()
        #expect(try Data(contentsOf: copy) == Data("shared bytes".utf8))
    }

    @Test func anIntactFileThatCannotBeWrittenHoldsBackNoUpload() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        let fresh = ClipboardClient(cloud)
        defer { for client in [a, b, fresh] { try? FileManager.default.removeItem(at: client.root) } }
        _ = try await a.pinFiles(["shared bytes"])
        try await a.run(); try await b.settle()
        let copy = try b.files.url(for: try #require(try await b.store.load().entries.first?.ownedFiles.first))
        let folder = copy.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }

        let reopened = ClipboardClient(reopening: b, cloud)
        let text = entry("new text")
        try await reopened.store.insert(text)
        try await reopened.run()
        #expect(try await fresh.run().entries.contains { $0.id == text.id })
    }

    @Test func aSharedScriptStaysExecutable() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root) }
        let script = a.root.appendingPathComponent("script.sh")
        try FileManager.default.createDirectory(at: a.root, withIntermediateDirectories: true)
        try Data("echo hi".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let clip = ClipboardEntry(items: [.init(representations: [
            .init(type: "public.file-url", data: Data(script.absoluteString.utf8))
        ])])
        try await a.store.insert(clip); try await a.store.setPinned(true, id: clip.id)
        let copy = try a.files.url(for: try #require(try await a.store.load().entries.first?.ownedFiles.first))
        try await a.settle()
        for contents in ["echo hi", "ECHO HI"] {
            try Data(contents.utf8).write(to: copy)
            try await ClipboardClient(reopening: a, cloud).run()
            #expect(try Data(contentsOf: copy) == Data("echo hi".utf8))
            let mode = try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int
            #expect(mode == 0o755)
        }
    }

    @Test func aDamagedFileWhoseRestoreFailedIsRestoredByTheNextPass() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        let fresh = ClipboardClient(cloud)
        defer { for client in [a, b, fresh] { try? FileManager.default.removeItem(at: client.root) } }
        let clip = try await a.pinFiles(["shared bytes"])
        try await a.run(); try await b.settle()
        let copy = try b.files.url(for: try #require(try await b.store.load().entries.first?.ownedFiles.first))
        let folder = copy.deletingLastPathComponent().path
        try Data("SHARED BYTES".utf8).write(to: copy)

        let reopened = ClipboardClient(reopening: b, cloud)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        await #expect(throws: (any Error).self) { try await reopened.run() }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        try await reopened.run()
        try await reopened.store.setPinned(false, id: clip.id)
        try await reopened.run()

        let received = try #require(try await fresh.run().entries.first)
        #expect(!received.isPinned)
        let file = try fresh.files.url(for: try #require(received.ownedFiles.first))
        #expect(try Data(contentsOf: file) == Data("shared bytes".utf8))
    }

    @Test func localFileReferencesDoNotEvictSharedHistory() async throws {
        let cloud = ClipboardTestCloud(); let a = ClipboardClient(cloud); let b = ClipboardClient(cloud)
        defer { try? FileManager.default.removeItem(at: a.root); try? FileManager.default.removeItem(at: b.root) }
        let shared = entry("shared text")
        try await a.store.insert(shared); try await a.run()
        for index in 0..<100 {
            try await b.store.insert(ClipboardEntry(items: [.init(representations: [
                .init(type: "public.file-url", data: Data("file:///local-\(index).txt".utf8))
            ])]))
        }
        try await b.run()
        #expect(try await a.run().entries.map(\.id) == [shared.id])
        #expect(try await b.store.load().entries.count == 101)
    }

}

private final class ClipboardRetrySleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    var isWaiting: Bool {
        lock.lock(); defer { lock.unlock() }
        return continuation != nil
    }

    func wait() async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = lock.withLock {
                    if Task.isCancelled { return true }
                    self.continuation = continuation
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        }, onCancel: {
            self.cancelWaiter()
        })
    }

    func release() {
        takeContinuation()?.resume()
    }

    func cancelWaiter() {
        takeContinuation()?.resume(throwing: CancellationError())
    }

    private func takeContinuation() -> CheckedContinuation<Void, Error>? {
        lock.withLock {
            defer { continuation = nil }
            return continuation
        }
    }
}
