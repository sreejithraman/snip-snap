import Foundation
import SnipSnapCore
@testable import SnipSnap
@testable import SnipSnapPersistence
import SnipSnapTestSupport

typealias JSONSnipLibrary = SnipSnapTestSupport.JSONSnipLibrary

actor InMemorySnipLibrary: SnipLibrary {
    private var snips: [Snip]
    private var lists: [SnipList]
    private var attachmentURLs: [UUID: URL]
    private var recovery: SnipRecoverySnapshot
    private(set) var addedContents: [String] = []
    private(set) var snapshotCallCount = 0
    private(set) var recoveryChoices: [SnipRecoveryChoice] = []
    private var suspendsFirstCommand: Bool
    private var failsAfterNextWrite = false
    private var failsBeforeNextWrite = false
    private var failsRecoveryReadAfterNextWrite = false
    private var failsNextCheckedSnapshot = false
    private var failsNextRecoveryChoice = false
    private var checkedReadError: any Error = SnipLibraryError.storeUnavailable
    private var recoveryOnCheckedFailure: SnipRecoverySnapshot?
    private var returnsFallbackSnapshot = false
    private var firstCommandStarted = false
    private var firstCommandStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstCommandContinuation: CheckedContinuation<Void, Never>?

    init(
        snips: [Snip],
        lists: [SnipList] = [.inbox],
        recovery: SnipRecoverySnapshot = .empty,
        attachmentURLs: [UUID: URL] = [:],
        suspendsFirstCommand: Bool = false
    ) {
        self.snips = snips
        self.lists = lists
        self.recovery = recovery
        self.attachmentURLs = attachmentURLs
        self.suspendsFirstCommand = suspendsFirstCommand
    }

    func snapshot(sortedBy sortMode: SnipSortMode) -> SnipLibrarySnapshot {
        snapshotCallCount += 1
        if returnsFallbackSnapshot {
            returnsFallbackSnapshot = false
            return SnipLibrarySnapshot(snips: [], lists: [.inbox])
        }
        return makeSnapshot(sortedBy: sortMode)
    }

    func checkedSnapshot(sortedBy sortMode: SnipSortMode) throws -> SnipLibrarySnapshot {
        if failsNextCheckedSnapshot {
            failsNextCheckedSnapshot = false
            if let recoveryOnCheckedFailure {
                recovery = recoveryOnCheckedFailure
                self.recoveryOnCheckedFailure = nil
            }
            throw checkedReadError
        }
        return makeSnapshot(sortedBy: sortMode)
    }

    private func makeSnapshot(sortedBy sortMode: SnipSortMode) -> SnipLibrarySnapshot {
        SnipLibrarySnapshot(
            snips: Snip.sorted(snips, by: sortMode),
            lists: lists,
            attachmentURLs: attachmentURLs.filter {
                FileManager.default.fileExists(atPath: $0.value.path)
            }
        )
    }

    func perform(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate {
        if suspendsFirstCommand {
            suspendsFirstCommand = false
            firstCommandStarted = true
            firstCommandStartWaiters.forEach { $0.resume() }
            firstCommandStartWaiters.removeAll()
            await withCheckedContinuation { firstCommandContinuation = $0 }
        }
        if failsBeforeNextWrite {
            failsBeforeNextWrite = false
            failsNextCheckedSnapshot = failsRecoveryReadAfterNextWrite
            failsRecoveryReadAfterNextWrite = false
            throw CocoaError(.fileWriteUnknown)
        }
        let outcome: SnipLibraryOutcome
        switch command {
        case .guarded(_, let inner):
            return try await perform(inner, sortedBy: sortMode)
        case .batch(let commands) where commands.isEmpty:
            outcome = .none
        case let .add(content, origin, source, listID, _, requestID, now):
            if snips.contains(where: { $0.requestID == requestID }) {
                outcome = .add(.duplicate)
            } else {
                let snip = Snip(
                    requestID: requestID,
                    createdAt: now,
                    content: origin == .selection ? content
                        : content.trimmingCharacters(in: .whitespacesAndNewlines),
                    origin: origin,
                    source: source,
                    listID: listID
                )
                snips.append(snip)
                addedContents.append(content)
                outcome = .add(.added(snip.id))
            }
        case .update(let id, let content, _, _, let now):
            guard let index = snips.firstIndex(where: { $0.id == id }) else {
                throw SnipLibraryError.snipNotFound
            }
            snips[index].content = content
            snips[index].updatedAt = now
            outcome = .none
        case .setDone(let ids, let done):
            for index in snips.indices where ids.contains(snips[index].id) {
                snips[index].isDone = done
            }
            outcome = .none
        case .createList(let name, let systemImage, let color, _):
            let list = SnipList(
                id: UUID(), name: name, systemImage: systemImage,
                color: color, position: lists.count
            )
            lists.append(list)
            outcome = .listCreated(list)
        case .updateList(let id, let name, let systemImage, _):
            guard let index = lists.firstIndex(where: { $0.id == id }) else {
                throw SnipLibraryError.storeUnavailable
            }
            lists[index].name = name
            lists[index].systemImage = systemImage
            outcome = .none
        case .moveChronologically(let ids, let listID):
            for index in snips.indices where ids.contains(snips[index].id) {
                snips[index].listID = listID
            }
            outcome = .none
        case .deleteList(let id):
            lists.removeAll { $0.id == id }
            for index in snips.indices where snips[index].listID == id {
                snips[index].listID = SnipList.inboxID
            }
            outcome = .none
        case .pruneAttachments:
            outcome = .none
        default:
            throw SnipLibraryError.storeUnavailable
        }
        let update = SnipLibraryUpdate(snapshot: makeSnapshot(sortedBy: sortMode),
                                       outcome: outcome)
        if failsAfterNextWrite {
            failsAfterNextWrite = false
            if failsRecoveryReadAfterNextWrite {
                failsRecoveryReadAfterNextWrite = false
                failsNextCheckedSnapshot = true
            }
            throw CocoaError(.fileWriteUnknown)
        }
        return update
    }

    func failAfterNextWrite() { failsAfterNextWrite = true }

    func failAfterNextWriteAndRecoveryRead() {
        failsAfterNextWrite = true
        failsRecoveryReadAfterNextWrite = true
    }

    func failBeforeNextWrite() { failsBeforeNextWrite = true }

    func failBeforeNextWriteAndRecoveryRead() {
        failsBeforeNextWrite = true
        failsRecoveryReadAfterNextWrite = true
    }

    func returnFallbackSnapshotAndFailCheckedRead() {
        returnsFallbackSnapshot = true
        failsNextCheckedSnapshot = true
    }

    func failNextRecoveryChoice() {
        failsNextRecoveryChoice = true
    }

    func failNextCheckedRead(
        with error: any Error = SnipLibraryError.storeUnavailable,
        recording recovery: SnipRecoverySnapshot? = nil
    ) {
        failsNextCheckedSnapshot = true
        checkedReadError = error
        recoveryOnCheckedFailure = recovery
    }

    func waitUntilFirstCommandStarts() async {
        if firstCommandStarted { return }
        await withCheckedContinuation { firstCommandStartWaiters.append($0) }
    }

    func resumeFirstCommand() {
        firstCommandContinuation?.resume()
        firstCommandContinuation = nil
    }

    func recoverySnapshot(in scope: SnipRecoveryScope) -> SnipRecoverySnapshot {
        recovery
    }

    func resolveRecovery(
        _ id: UUID,
        in scope: SnipRecoveryScope,
        choice: SnipRecoveryChoice,
        expectation: SnipRecoveryExpectation?
    ) throws -> SnipLibrarySnapshot {
        if let expectation, case .snip(let review) = expectation.record {
            guard expectation.currentSnip == recovery.currentSnip(for: review, in: snips) else {
                throw SnipLibraryError.recoveryChanged
            }
        }
        return try resolveRecovery(id, in: scope, choice: choice)
    }

    func resolveRecovery(
        _ recoveryID: UUID,
        in scope: SnipRecoveryScope,
        choice: SnipRecoveryChoice
    ) throws -> SnipLibrarySnapshot {
        guard recovery.pendingSnips.contains(where: { $0.id == recoveryID })
            || recovery.pendingLists.contains(where: { $0.id == recoveryID })
        else { throw SnipLibraryError.recoveryNotFound }
        if failsNextRecoveryChoice {
            failsNextRecoveryChoice = false
            throw SnipLibraryError.storeUnavailable
        }
        recoveryChoices.append(choice)
        recovery = SnipRecoverySnapshot(
            pendingSnips: recovery.pendingSnips.filter { $0.id != recoveryID },
            pendingLists: recovery.pendingLists.filter { $0.id != recoveryID }
        )
        return makeSnapshot(sortedBy: .chronological)
    }

    func replaceText(_ text: String, for id: UUID) {
        guard let index = snips.firstIndex(where: { $0.id == id }) else { return }
        let current = snips[index]
        snips[index] = Snip(
            id: current.id,
            requestID: current.requestID,
            createdAt: current.createdAt,
            updatedAt: current.updatedAt,
            content: text,
            origin: current.origin,
            source: current.source,
            listID: current.listID,
            isDone: current.isDone,
            manualSortKey: current.manualSortKey,
            attachments: current.attachments
        )
    }

    func recordedRecoveryChoices() -> [SnipRecoveryChoice] {
        recoveryChoices
    }

    func deleteRemotely(_ id: UUID) {
        snips.removeAll { $0.id == id }
    }
}


struct MacAttachmentPreparationRequest: Equatable, Sendable {
    let id: UUID
    let use: SyncedAttachmentUse
}

enum MacAttachmentPreparationError: Error {
    case unavailable
}

actor MacOptionalCloudSyncHandlerProbe: SyncedAttachmentHandling, LibrarySyncing {
    private var requests: [MacAttachmentPreparationRequest] = []
    private let urls: [UUID: URL]
    private var failuresRemaining: Int
    private var syncCalls = 0
    private var scheduleCalls = 0
    private let onSchedule: (@Sendable () -> Void)?

    init(
        urls: [UUID: URL] = [:],
        failuresRemaining: Int = 0,
        onSchedule: (@Sendable () -> Void)? = nil
    ) {
        self.urls = urls
        self.failuresRemaining = failuresRemaining
        self.onSchedule = onSchedule
    }

    func retry() async { syncCalls += 1 }
    func scheduleAfterLocalChange() async {
        scheduleCalls += 1
        onSchedule?()
    }
    func syncCount() -> Int { syncCalls }
    func scheduleCount() -> Int { scheduleCalls }
    func isCloudSyncActive() async throws -> Bool { true }
    func syncedAttachmentStates() async throws -> [UUID: SyncedAttachmentTransferState] { [:] }

    func prepareSyncedAttachment(
        _ id: UUID,
        for use: SyncedAttachmentUse
    ) async throws -> URL {
        requests.append(MacAttachmentPreparationRequest(id: id, use: use))
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw MacAttachmentPreparationError.unavailable
        }
        guard let url = urls[id] else { throw MacAttachmentPreparationError.unavailable }
        return url
    }

    func preparationRequests() -> [MacAttachmentPreparationRequest] { requests }
}

actor MacHeldAttachmentStatusHandler: SyncedAttachmentHandling, LibrarySyncing {
    private var release: CheckedContinuation<Void, Never>?
    private(set) var isReadHeld = false
    private(set) var explicitSyncs = 0
    func retry() async { explicitSyncs += 1 }
    func scheduleAfterLocalChange() async {}
    func isCloudSyncActive() async throws -> Bool { true }
    func syncedAttachmentStates() async throws -> [UUID: SyncedAttachmentTransferState] {
        isReadHeld = true
        await withCheckedContinuation { release = $0 }
        return [:]
    }
    func releaseRead() { release?.resume(); release = nil }
    func prepareSyncedAttachment(_ id: UUID, for use: SyncedAttachmentUse) async throws -> URL {
        throw SnipLibraryError.attachmentCopyFailed
    }
}
