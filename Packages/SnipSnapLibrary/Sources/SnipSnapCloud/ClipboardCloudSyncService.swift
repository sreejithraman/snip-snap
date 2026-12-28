import CloudKit
import Foundation
import Observation
import SnipSnapCore
import SnipSnapPersistence

package struct ClipboardCloudPayload: Codable, Sendable {
    var entry: ClipboardEntry
    var files: [UUID: Data]

    private enum CodingKeys: String, CodingKey { case entry, files }

    /// Writes the format the dictionary's own encoding has, but in ID order. A dictionary's order
    /// differs from one copy to the next, so two devices would encode the same files differently.
    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entry, forKey: .entry)
        var orderedFiles = container.nestedUnkeyedContainer(forKey: .files)
        for (id, data) in files.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try orderedFiles.encode(id)
            try orderedFiles.encode(data)
        }
    }
}

/// Owns the clipboard cloud binding and history store: one run or unbinding at a time.
private enum ClipboardCloudLifecycle {
    case idle
    case syncing(ClipboardCloudOperation)
    /// `stop()` ended this run. It keeps the store until it unwinds, then admits the first sync
    /// call waiting for it; later waiters are busy.
    case stopping(runID: UUID, syncWaiters: [CheckedContinuation<UUID, any Error>])
    /// The admitted sync starts only if it claims this admission before `stop()` revokes it.
    case admitting(UUID)
    case unbinding(UUID, unwindingRun: ClipboardCloudUnwindingRun?)
}

private struct ClipboardCloudOperation {
    let id = UUID()
    let cancellation = ClipboardCloudCancellation()
    var cancelRetry: (@Sendable () -> Void)?

    func cancel() {
        cancellation.cancel()
        cancelRetry?()
    }
}

private struct ClipboardCloudUnwindingRun {
    let id: UUID
    let waiter: CheckedContinuation<Void, Never>
}

/// The sync generation this service is bound to and the transport scoped to it.
private struct ClipboardCloudBinding {
    let generation: String
    let transport: any ClipboardCloudTransport
}

/// The inputs of a finished pass that wrote nothing here or in iCloud. A pass over the same inputs
/// would write nothing again. Its payload bytes are the ones the transport already caches.
package struct ClipboardSettledSync: Sendable {
    let revision: ClipboardHistoryRevision
    let remote: ClipboardCloudSnapshot
    let sharedFiles: [ClipboardOwnedFile]
}

/// An upload that failed for a reason time alone seldom fixes, such as full iCloud storage. The
/// same upload waits longer after each failure; one with anything new in it goes out at once.
private struct ClipboardRefusedUpload {
    let snapshot: ClipboardCloudSnapshot
    let error: any Error
    let failures: Int
    let retryAt: ContinuousClock.Instant

    init(_ snapshot: ClipboardCloudSnapshot, error: any Error, after previous: ClipboardRefusedUpload?,
         at now: ContinuousClock.Instant) {
        self.snapshot = snapshot
        self.error = error
        failures = (previous?.failures ?? 0) + 1
        // 30 s, then 1, 2, 4 and 5 minutes.
        retryAt = now.advanced(by: .seconds(min(300, 15 << min(failures, 5))))
    }

    static func covers(_ error: any Error) -> Bool {
        error as? ClipboardCloudError != .conflict && !CloudKitRetryPolicy.isTransient(error)
    }
}

public enum ClipboardSyncResult: Sendable {
    case updated(ClipboardHistoryState)
    /// Neither the stored history nor iCloud changed since the last result, so nothing was read.
    case unchanged
}

/// How the stored binding relates to the generation a sync asks for.
private enum ClipboardStoredBinding {
    /// Stored while a started account reset hasn't set history aside. It matches no namespace key.
    static let resetMarker = "clipboard-reset-pending"

    /// No readable binding file.
    case unbound
    /// A started account reset hasn't set history aside, so nothing may bind.
    case resetPending
    case current
    /// Both are namespace keys with the same cloud scope and account lineage.
    case newSyncGeneration
    case otherAccount

    init(stored: String?, requested: String) {
        guard let stored else { self = .unbound; return }
        if stored == Self.resetMarker { self = .resetPending; return }
        if stored == requested { self = .current; return }
        guard let old = ICloudSyncNamespaceBinding(namespaceKey: CloudSyncNamespaceKey(rawValue: stored)),
              let new = ICloudSyncNamespaceBinding(namespaceKey: CloudSyncNamespaceKey(rawValue: requested)),
              old.scope == new.scope, old.accountLineage == new.accountLineage
        else { self = .otherAccount; return }
        self = .newSyncGeneration
    }
}

/// Creates the CloudKit account source on its first check, so building the service never creates
/// a container.
private actor ClipboardLazyAccountState: ICloudAccountStateSource {
    private let containerIdentifier: String
    private var source: CloudKitICloudAccountStateSource?

    init(containerIdentifier: String) {
        self.containerIdentifier = containerIdentifier
    }

    func currentAccountState() async -> ICloudAccountState {
        let source = source ?? CloudKitICloudAccountStateSource(container: CKContainer(identifier: containerIdentifier))
        self.source = source
        return await source.currentAccountState()
    }
}

/// A step of `resetAccountBinding()` that a test can pause or fail at.
package enum ClipboardBindingResetStep: Sendable {
    case historyCleared, bindingRemoved
}

/// Shares the saved-snips account/generation scope, but requires its own opt-in.
@MainActor public final class ClipboardCloudSyncService {
    public private(set) var pendingEntryIDs: Set<UUID> = []
    private let store: ClipboardHistoryStore
    private let worker: ClipboardPayloadWorker
    private let bindingURL: URL
    private let makeTransport: @Sendable (String) -> any ClipboardCloudTransport
    private let accountState: (any ICloudAccountStateSource)?
    private let retry: CloudKitOperationRetry
    private let resetStep: @MainActor (ClipboardBindingResetStep) async throws -> Void
    /// Runs before a pass checks the settled history's files, so a test can change the store then.
    private let settledCheck: @MainActor () async throws -> Void
    private var binding: ClipboardCloudBinding?
    /// Cleared by `stop()`, since the caller drops the result of a run it stopped.
    private var settled: ClipboardSettledSync?
    private var refusedUpload: ClipboardRefusedUpload?
    /// How often the user ended the delay, so an upload already running when they did starts none.
    private var delaysEnded = 0
    private let now: @Sendable () -> ContinuousClock.Instant
    private var lifecycle = ClipboardCloudLifecycle.idle
    /// The started account reset that hasn't set history aside yet, so nothing may bind. The reset
    /// marker keeps the block across a relaunch.
    private var pendingSetAside: UUID?

    public convenience init(store: ClipboardHistoryStore,
                            containerIdentifier: String, syncRootURL: URL) {
        self.init(store: store, syncRootURL: syncRootURL, makeTransport: { scope in
            CloudKitClipboardTransport(database: CKContainer(identifier: containerIdentifier).privateCloudDatabase,
                                       generation: scope)
        }, accountState: ClipboardLazyAccountState(containerIdentifier: containerIdentifier))
    }
    package init(store: ClipboardHistoryStore, syncRootURL: URL,
                 makeTransport: @escaping @Sendable (String) -> any ClipboardCloudTransport,
                 accountState: (any ICloudAccountStateSource)? = nil,
                 retry: CloudKitOperationRetry = CloudKitOperationRetry(),
                 now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
                 resetStep: @escaping @MainActor (ClipboardBindingResetStep) async throws -> Void = { _ in },
                 settledCheck: @escaping @MainActor () async throws -> Void = {}) {
        self.store = store
        worker = ClipboardPayloadWorker(store: store, files: store.files)
        bindingURL = syncRootURL.appendingPathComponent("clipboard-account-binding.json")
        self.makeTransport = makeTransport
        self.accountState = accountState
        self.retry = retry
        self.now = now
        self.resetStep = resetStep
        self.settledCheck = settledCheck
    }

    /// Whether this service checks the iCloud account before it binds or uploads. Exposed so app
    /// composition tests can confirm each app passes a real account source.
    public var checksAccount: Bool { accountState != nil }

    /// Call before disabling sync or responding to an account change. A sync call waiting for a
    /// stopped run ends with `CancellationError`.
    public func stop() {
        pendingEntryIDs = []
        settled = nil
        refusedUpload = nil
        switch lifecycle {
        case .idle, .unbinding:
            break
        case .syncing(let run):
            run.cancel()
            lifecycle = .stopping(runID: run.id, syncWaiters: [])
        case .stopping(let runID, let waiters):
            lifecycle = .stopping(runID: runID, syncWaiters: [])
            for waiter in waiters { waiter.resume(throwing: CancellationError()) }
        case .admitting:
            lifecycle = .idle
        }
    }

    /// Lets a refused upload try again without waiting. Call it when the user asks to sync, even if
    /// a sync is running.
    public func endUploadDelay() {
        refusedUpload = nil
        delaysEnded += 1
    }

    /// Syncs while `isEnabled` holds. If it doesn't hold on entry or when the run is admitted, the
    /// service stops and returns local history. If it stops holding during the run, the service
    /// stops the run, which throws `CancellationError`: at once when observable state it reads
    /// changes, otherwise at the run's next step. A sync for a new sync generation in the bound
    /// account, or while a started set-aside hasn't finished, even after a relaunch, throws
    /// `syncGenerationChanged`; the caller sets history aside with `resetAccountBinding()` before
    /// syncing again. Before binding and before each save, it checks the device's iCloud account:
    /// another account throws `accountChanged`, and no usable account throws the account gate error.
    @discardableResult public func synchronize(
        generation: String,
        isEnabled: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> ClipboardHistoryState {
        try await history(from: synchronizeChanges(generation: generation, isEnabled: isEnabled))
    }

    private func history(from result: ClipboardSyncResult) async throws -> ClipboardHistoryState {
        switch result {
        case .updated(let history): history
        case .unchanged: try await store.load()
        }
    }

    /// Like `synchronize`, for a caller that keeps the last result: it reads no history when
    /// nothing changed since. Results before a `stop()` don't count.
    public func synchronizeChanges(
        generation: String,
        isEnabled: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> ClipboardSyncResult {
        guard isEnabled() else { return .updated(try await stopAndLoadLocalHistory()) }
        try await waitForStoppedRun()
        try await checkAccountBeforeRun(generation)
        guard isEnabled() else { return .updated(try await stopAndLoadLocalHistory()) }
        let (run, transport) = try beginRun(generation: generation)
        let runID = run.id
        let optInWatch = Task { [weak self] in
            for await enabled in Observations(isEnabled) where !enabled {
                self?.stopRun(runID)
                return
            }
        }
        defer { optInWatch.cancel() }
        return try await performRun(run, using: transport, generation: generation, isEnabled: isEnabled)
    }

    /// Syncs, following the bound account to a new sync generation. `settingAside` runs first there
    /// and must finish `resetAccountBinding()`, so history from the old generation never uploads
    /// into the new one. It throws `CancellationError` when the caller's run ended meanwhile.
    public func synchronize(
        generation: String,
        isEnabled: @escaping @MainActor @Sendable () -> Bool,
        settingAside: @MainActor () async throws -> Void
    ) async throws -> ClipboardHistoryState {
        try await history(from: synchronizeChanges(
            generation: generation, isEnabled: isEnabled, settingAside: settingAside
        ))
    }

    /// Like `synchronize(generation:isEnabled:settingAside:)`, for a caller that keeps the last result.
    public func synchronizeChanges(
        generation: String,
        isEnabled: @escaping @MainActor @Sendable () -> Bool,
        settingAside: @MainActor () async throws -> Void
    ) async throws -> ClipboardSyncResult {
        do {
            return try await synchronizeChanges(generation: generation, isEnabled: isEnabled)
        } catch ClipboardCloudError.syncGenerationChanged {
            try await settingAside()
            guard isEnabled() else { throw CancellationError() }
            return try await synchronizeChanges(generation: generation, isEnabled: isEnabled)
        }
    }

    /// Holds an admission across the account check, so a `stop()` or unbinding during it ends this
    /// call with `CancellationError` before it binds. A busy service is left to `beginRun`.
    private func checkAccountBeforeRun(_ generation: String) async throws {
        guard accountState != nil, case .idle = lifecycle else { return }
        let admission = UUID()
        lifecycle = .admitting(admission)
        defer { if holdsAdmission(admission) { lifecycle = .idle } }
        do {
            try await requireAccount(for: generation)
        } catch {
            guard holdsAdmission(admission) else { throw CancellationError() }
            throw error
        }
        guard holdsAdmission(admission) else { throw CancellationError() }
    }

    private func holdsAdmission(_ admission: UUID) -> Bool {
        if case .admitting(let current) = lifecycle { current == admission } else { false }
    }

    /// Passes only while the device is signed in to the generation's iCloud account.
    private func requireAccount(for generation: String) async throws {
        guard let accountState else { return }
        guard let binding = ICloudSyncNamespaceBinding(namespaceKey: CloudSyncNamespaceKey(rawValue: generation))
        else { throw ClipboardCloudError.unavailable }
        switch await accountState.currentAccountState() {
        case .available(let lineage) where lineage == binding.accountLineage:
            return
        case .available:
            throw ClipboardCloudError.accountChanged
        case .noAccount:
            throw ICloudAccountGateError.noAccount
        case .restricted:
            throw ICloudAccountGateError.restricted
        case .temporarilyUnavailable:
            throw ICloudAccountGateError.temporarilyUnavailable
        case .couldNotDetermine:
            throw ICloudAccountGateError.couldNotDetermine
        }
    }

    private func beginRun(generation: String) throws -> (ClipboardCloudOperation, any ClipboardCloudTransport) {
        guard case .idle = lifecycle else { throw ClipboardCloudError.busy }
        guard !generation.isEmpty else { throw ClipboardCloudError.unavailable }
        let transport = try bind(to: generation)
        let run = ClipboardCloudOperation()
        lifecycle = .syncing(run)
        return (run, transport)
    }

    private func performRun(
        _ run: ClipboardCloudOperation,
        using transport: any ClipboardCloudTransport,
        generation: String,
        isEnabled: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> ClipboardSyncResult {
        defer { finishRun(run.id) }
        do {
            for _ in 0..<4 {
                let remote = try await performWithRetry(operationName: "clipboard fetch", owner: run.id) { @MainActor [runID = run.id, worker] in
                    try self.checkCurrentRun(runID, isEnabled: isEnabled)
                    return try await transport.fetch(reusing: { try await worker.storedPayloads(for: $0) })
                }
                try checkCurrentRun(run.id, isEnabled: isEnabled)
                var settledRevision: ClipboardHistoryRevision?
                if let settled {
                    try await settledCheck()
                    if await worker.isSettled(settled, for: remote) { settledRevision = settled.revision }
                }
                // Read after that check, so a change made during it gets a full pass.
                let startingRevision = await store.revision
                try checkCurrentRun(run.id, isEnabled: isEnabled)
                if let settledRevision, settledRevision == startingRevision { return .unchanged }
                settled = nil
                var uploaded = false
                let (local, shared, outgoing, pending) = try await worker.prepare(remote, cancellation: run.cancellation)
                try checkCurrentRun(run.id, isEnabled: isEnabled)
                pendingEntryIDs = pending
                do {
                    if !pending.isEmpty || outgoing.count != remote.entries.count
                        || shared.tombstones != remote.tombstones || shared.retentionTombstones != remote.retentionTombstones
                        || shared.unpinnedThrough != (remote.unpinnedThrough ?? [:]) {
                        let snapshot = ClipboardCloudSnapshot(
                            entries: outgoing, tombstones: shared.tombstones, retentionTombstones: shared.retentionTombstones,
                            unpinnedThrough: shared.unpinnedThrough, version: remote.version
                        )
                        if let refusedUpload, refusedUpload.retryAt > now(), refusedUpload.snapshot.hasSameHistory(as: snapshot) {
                            throw refusedUpload.error
                        }
                        try await performWithRetry(operationName: "clipboard save", owner: run.id) { @MainActor [runID = run.id, cancellation = run.cancellation] in
                            try await self.requireAccount(for: generation)
                            try self.checkCurrentRun(runID, isEnabled: isEnabled)
                            let delaysEnded = self.delaysEnded
                            do {
                                try await transport.save(snapshot, cancellation: cancellation)
                            } catch where ClipboardRefusedUpload.covers(error) && !Task.isCancelled && self.isCurrentRun(runID)
                                && delaysEnded == self.delaysEnded {
                                self.refusedUpload = ClipboardRefusedUpload(snapshot, error: error, after: self.refusedUpload, at: self.now())
                                throw error
                            }
                        }
                        uploaded = true
                    }
                    refusedUpload = nil
                }
                catch ClipboardCloudError.conflict { continue }
                try checkCurrentRun(run.id, isEnabled: isEnabled)
                pendingEntryIDs = []
                let acknowledgments = local.entries.filter { outgoing[$0.id] != nil }.map { item in
                    var item = item; item.hasBeenShared = true; return item
                }
                _ = try await store.merge(ClipboardHistoryState(entries: acknowledgments))
                let (latest, latestRevision) = try await store.loadWithRevision()
                var acknowledgedLocal = local
                acknowledgedLocal.merge(ClipboardHistoryState(entries: acknowledgments))
                if latest != acknowledgedLocal { continue }
                if !uploaded, let latestRevision, latestRevision == startingRevision, isCurrentRun(run.id) {
                    settled = ClipboardSettledSync(revision: latestRevision, remote: remote,
                                                   sharedFiles: shared.entries.flatMap(\.ownedFiles))
                }
                return .updated(latest)
            }
            throw ClipboardCloudError.conflict
        } catch where !isCurrentRun(run.id) {
            throw CancellationError()
        }
    }

    /// Keep the previous account's history on disk but never upload it to another account.
    /// Sets history aside when a binding exists, or when the caller includes unbound history
    /// because clipboard sync is on. Runs `settingAside` once, just before setting it aside. If
    /// `settingAside` throws, the reset stops with nothing set aside and the binding kept.
    /// A started reset without a binding stores the reset marker. Until the history is set aside,
    /// nothing binds, even after a relaunch, and a later call sets the history aside.
    public func resetAccountBinding(
        includingUnboundHistory: Bool = false,
        settingAside: @MainActor () async throws -> Void = {}
    ) async throws {
        guard includingUnboundHistory || pendingSetAside != nil
            || FileManager.default.fileExists(atPath: bindingURL.path) else { return }
        let setAside = UUID()
        pendingSetAside = setAside
        if !FileManager.default.fileExists(atPath: bindingURL.path) {
            try writeStoredBinding(ClipboardStoredBinding.resetMarker)
        }
        let unbinding = try await beginUnbinding()
        defer { endUnbinding(unbinding) }
        try await settingAside()
        try await store.setAside()
        if pendingSetAside == setAside { pendingSetAside = nil }
        try await resetStep(.historyCleared)
        try releaseBinding()
        try await resetStep(.bindingRemoved)
        await worker.reset()
    }
    /// Removes the binding file, or stores the reset marker in its place while a reset is pending.
    private func releaseBinding() throws {
        if pendingSetAside != nil {
            try writeStoredBinding(ClipboardStoredBinding.resetMarker)
        } else if FileManager.default.fileExists(atPath: bindingURL.path) {
            try FileManager.default.removeItem(at: bindingURL)
        }
        binding = nil
    }

    private func stopAndLoadLocalHistory() async throws -> ClipboardHistoryState {
        stop()
        return try await store.load()
    }

    private func waitForStoppedRun() async throws {
        guard case .stopping(let runID, let waiters) = lifecycle else { return }
        let admission: UUID = try await withCheckedThrowingContinuation { waiter in
            lifecycle = .stopping(runID: runID, syncWaiters: waiters + [waiter])
        }
        guard case .admitting(let current) = lifecycle, current == admission else { throw CancellationError() }
        lifecycle = .idle
    }

    private func finishRun(_ id: UUID) {
        switch lifecycle {
        case .syncing(let run) where run.id == id:
            lifecycle = .idle
        case .stopping(let runID, let waiters) where runID == id:
            guard let admitted = waiters.first else {
                lifecycle = .idle
                return
            }
            let admission = UUID()
            lifecycle = .admitting(admission)
            admitted.resume(returning: admission)
            for waiter in waiters.dropFirst() { waiter.resume(throwing: ClipboardCloudError.busy) }
        case .unbinding(let unbinding, let unwinding?) where unwinding.id == id:
            lifecycle = .unbinding(unbinding, unwindingRun: nil)
            unwinding.waiter.resume()
        default:
            break
        }
    }

    private func isCurrentRun(_ id: UUID) -> Bool {
        if case .syncing(let run) = lifecycle { run.id == id } else { false }
    }

    /// Stops the run first if `isEnabled` no longer holds.
    private func checkCurrentRun(_ id: UUID, isEnabled: @MainActor () -> Bool) throws {
        if !isEnabled() { stopRun(id) }
        guard isCurrentRun(id) else { throw CancellationError() }
    }

    private func stopRun(_ id: UUID) {
        if isCurrentRun(id) { stop() }
    }

    private func beginUnbinding() async throws -> UUID {
        if case .unbinding = lifecycle { throw ClipboardCloudError.busy }
        stop()
        let unbinding = UUID()
        if case .stopping(let runID, _) = lifecycle {
            await withCheckedContinuation { waiter in
                lifecycle = .unbinding(
                    unbinding,
                    unwindingRun: ClipboardCloudUnwindingRun(id: runID, waiter: waiter)
                )
            }
        } else {
            lifecycle = .unbinding(unbinding, unwindingRun: nil)
        }
        return unbinding
    }

    private func endUnbinding(_ id: UUID) {
        guard case .unbinding(id, _) = lifecycle else { return }
        lifecycle = .idle
    }
    private func bind(to generation: String) throws -> any ClipboardCloudTransport {
        if pendingSetAside != nil { throw ClipboardCloudError.syncGenerationChanged }
        let stored = try (try? Data(contentsOf: bindingURL)).map { try JSONDecoder().decode(String.self, from: $0) }
        switch ClipboardStoredBinding(stored: stored, requested: generation) {
        case .unbound:
            try writeStoredBinding(generation)
        case .current:
            break
        case .resetPending, .newSyncGeneration:
            throw ClipboardCloudError.syncGenerationChanged
        case .otherAccount:
            throw ClipboardCloudError.accountChanged
        }
        if let binding, binding.generation == generation { return binding.transport }
        let transport = makeTransport(generation)
        binding = ClipboardCloudBinding(generation: generation, transport: transport)
        return transport
    }
    private func writeStoredBinding(_ value: String) throws {
        try FileManager.default.createDirectory(at: bindingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: bindingURL, options: .atomic)
    }
    /// Keeps retries scoped to the owning cloud operation so `stop()` can cancel a pending delay.
    private func performWithRetry<Value: Sendable>(
        operationName: String,
        owner: UUID,
        _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let task = Task { [retry] in try await retry.run(operationName: operationName, operation) }
        setRetryCancellation(for: owner) { task.cancel() }
        defer { setRetryCancellation(for: owner, nil) }
        return try await withTaskCancellationHandler(operation: {
            try await task.value
        }, onCancel: {
            task.cancel()
        })
    }

    private func setRetryCancellation(for owner: UUID, _ cancel: (@Sendable () -> Void)?) {
        switch lifecycle {
        case .syncing(var run) where run.id == owner:
            run.cancelRetry = cancel
            lifecycle = .syncing(run)
        default:
            cancel?()
        }
    }
}

/// Keeps large payload and file work off the UI executor.
package actor ClipboardPayloadWorker {
    private let store: ClipboardHistoryStore
    private let files: ClipboardFileStore
    private var decodedCache: [UUID: (Data, ClipboardCloudPayload)] = [:]
    private var encodedCache: [UUID: (ClipboardEntry, Data)] = [:]
    package private(set) var decodeCount = 0
    package private(set) var encodeCount = 0
    package private(set) var importCount = 0

    package init(store: ClipboardHistoryStore, files: ClipboardFileStore) {
        self.store = store; self.files = files
    }

    package func reset() { decodedCache = [:]; encodedCache = [:] }

    /// Whether a pass over `remote` would repeat `settled`. A missing file needs a full pass to restore it.
    package func isSettled(_ settled: ClipboardSettledSync, for remote: ClipboardCloudSnapshot) -> Bool {
        settled.remote.hasSameHistory(as: remote) && settled.sharedFiles.allSatisfy { file in
            guard let url = try? files.url(for: file) else { return false }
            return FileManager.default.isReadableFile(atPath: url.path)
        }
    }

    package func prepare(_ remote: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation) async throws
        -> (ClipboardHistoryState, ClipboardHistoryState, [UUID: Data], Set<UUID>) {
        try cancellation.check()
        decodedCache = decodedCache.filter { remote.entries[$0.key] != nil }
        var changed: Set<UUID> = []
                let decoded = try remote.entries.map { id, data -> ClipboardCloudPayload in
                    if let cached = decodedCache[id], cached.0 == data { return cached.1 }
                    decodeCount += 1
                    guard data.count <= 64 * 1_024 * 1_024 else { throw ClipboardCloudError.payloadTooLarge }
                    var payload = try JSONDecoder().decode(ClipboardCloudPayload.self, from: data)
                    guard payload.entry.byteCount <= ClipboardHistoryState.entryByteLimit else { throw ClipboardCloudError.payloadTooLarge }
                    var size = payload.entry.byteCount
                    for bytes in payload.files.values {
                        guard bytes.count <= ClipboardHistoryState.entryByteLimit - size else { throw ClipboardCloudError.payloadTooLarge }; size += bytes.count
                    }
                    payload.entry.ownedFiles = try payload.entry.ownedFiles.map { file in
                        guard let bytes = payload.files[file.id] else { throw ClipboardCloudError.invalidPayload }
                        var file = file; file.byteCount = bytes.count; return file
                    }
                    guard payload.entry.id == id, (payload.entry.isSyncEligible || !payload.entry.ownedFiles.isEmpty) else { throw ClipboardCloudError.invalidPayload }
                    // Cached again below, once its files are in, so a failed import is tried again.
                    decodedCache[id] = nil
                    changed.insert(id)
                    return payload
                }
                let remoteState = ClipboardHistoryState(
                    entries: decoded.map(\.entry), tombstones: remote.tombstones,
                    retentionTombstones: remote.retentionTombstones, unpinnedThrough: remote.unpinnedThrough
                )
                try cancellation.check()
                let local = try await store.merge(remoteState)
                try cancellation.check()
                let liveFiles = Set(local.entries.flatMap(\.ownedFiles).map(\.id))
                for payload in decoded {
                    for file in payload.entry.ownedFiles where liveFiles.contains(file.id) {
                        guard let data = payload.files[file.id] else { throw ClipboardCloudError.invalidPayload }
                        try cancellation.check()
                        if try changed.contains(payload.entry.id) || !hasUsableFile(file, byteCount: data.count) {
                            try files.importOwnedFile(file, data: data)
                            importCount += 1
                        }
                    }
                    if changed.contains(payload.entry.id), let data = remote.entries[payload.entry.id] {
                        decodedCache[payload.entry.id] = (data, payload)
                    }
                }
                // Local-only file references do not consume another device's synced history limit.
                var shared = remoteState
                shared.merge(ClipboardHistoryState(
                    entries: local.entries.filter { $0.isSyncEligible || remote.entries[$0.id] != nil },
                    tombstones: local.tombstones, retentionTombstones: local.retentionTombstones,
                    unpinnedThrough: local.unpinnedThrough
                ))
                var outgoing: [UUID: Data] = [:]
                for entry in shared.entries {
                    // iCloud already holds this entry, and the import above took its files from
                    // there. The bytes can still differ, since older builds write files in any order
                    // and newer ones may add fields, so two devices could replace them forever.
                    if let remoteData = remote.entries[entry.id], decodedCache[entry.id]?.1.entry == Self.uploadEntry(for: entry) {
                        outgoing[entry.id] = remoteData
                        continue
                    }
                    try cancellation.check()
                    outgoing[entry.id] = try encodedPayload(for: entry)
                }

        encodedCache = encodedCache.filter { outgoing[$0.key] != nil }
        return (local, shared, outgoing, Set(outgoing.filter { remote.entries[$0.key] != $0.value }.map(\.key)))
    }

    /// This device's encoding of its stored entries among `ids`, without any it can't encode, such
    /// as one with a missing file. Nothing has checked the files yet, so these bytes are only for
    /// comparing with iCloud's digests and never join the encodings kept for upload.
    package func storedPayloads(for ids: Set<UUID>) async throws -> [UUID: Data] {
        guard let stored = try? await store.load() else { return [:] }
        var payloads: [UUID: Data] = [:]
        for entry in stored.entries where ids.contains(entry.id) {
            try Task.checkCancellation()
            payloads[entry.id] = try? encode(entry)
        }
        return payloads
    }

    private func encodedPayload(for entry: ClipboardEntry) throws -> Data {
        if let cached = encodedCache[entry.id], cached.0 == entry,
           try entry.ownedFiles.allSatisfy({ FileManager.default.isReadableFile(atPath: try files.url(for: $0).path) }) {
            return cached.1
        }
        let data = try encode(entry)
        encodedCache[entry.id] = (entry, data)
        return data
    }

    private func encode(_ entry: ClipboardEntry) throws -> Data {
        var contents: [UUID: Data] = [:]
        var total = entry.byteCount
        guard total <= ClipboardHistoryState.entryByteLimit else { throw ClipboardCloudError.payloadTooLarge }
        for file in entry.ownedFiles {
            let url = try files.url(for: file)
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
            guard size <= ClipboardHistoryState.entryByteLimit - total else { throw ClipboardCloudError.payloadTooLarge }
            total += size
            contents[file.id] = try Data(contentsOf: url)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(ClipboardCloudPayload(entry: Self.uploadEntry(for: entry), files: contents))
        encodeCount += 1
        return data
    }

    /// Whether the user could copy the file: a readable regular file of the shared size.
    private func hasUsableFile(_ file: ClipboardOwnedFile, byteCount: Int) throws -> Bool {
        let url = try files.url(for: file)
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        return values?.isRegularFile == true && values?.fileSize == byteCount
            && FileManager.default.isReadableFile(atPath: url.path)
    }

    /// The entry as other devices get it: marked as shared, with no path from this device.
    private static func uploadEntry(for entry: ClipboardEntry) -> ClipboardEntry {
        var entry = entry
        entry.hasBeenShared = true
        guard !entry.ownedFiles.isEmpty else { return entry }
        entry.payloadFingerprint = entry.fingerprint
        entry.items = entry.items.map { item in
            ClipboardPayloadItem(representations: item.representations.map { representation in
                guard representation.type == "public.file-url", let source = String(data: representation.data, encoding: .utf8), let url = URL(string: source) else { return representation }
                return ClipboardRepresentation(type: representation.type, data: Data(URL(fileURLWithPath: "/" + url.lastPathComponent).absoluteString.utf8))
            })
        }
        return entry
    }
}
