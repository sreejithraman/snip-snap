import Observation
import ImageIO
import SnipSnapCore
@testable import SnipSnapCloud
import SnipSnapPersistence
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import SnipSnapiOS

enum IOSCachePreflightFailure: Error, AppDiagnosticErrorCodeProviding {
    case pathOutsideRoot

    var appDiagnosticCode: String { "storage.pathOutsideRoot" }
}

actor IOSCloudSyncHandlerProbe: SyncedAttachmentHandling, LibrarySyncing {
    private var states: [UUID: SyncedAttachmentTransferState]
    private let active: Bool
    private let activeReadFails: Bool
    private let activeReadFailsAfterFirst: Bool
    private let stateReadFails: Bool
    private var activeReadCount = 0
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var prepareContinuations: [CheckedContinuation<URL, any Error>] = []
    private var prepareStarted = false
    private var prepareCountWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var syncCalls = 0
    private var prepareCalls = 0
    private var scheduleCalls = 0
    private let onSchedule: (@Sendable () -> Void)?
    private let beforeActiveRead: (@Sendable () async -> Void)?

    init(
        states: [UUID: SyncedAttachmentTransferState],
        isActive: Bool = true,
        activeReadFails: Bool = false,
        activeReadFailsAfterFirst: Bool = false,
        stateReadFails: Bool = false,
        onSchedule: (@Sendable () -> Void)? = nil,
        beforeActiveRead: (@Sendable () async -> Void)? = nil
    ) {
        self.states = states
        active = isActive
        self.activeReadFails = activeReadFails
        self.activeReadFailsAfterFirst = activeReadFailsAfterFirst
        self.stateReadFails = stateReadFails
        self.onSchedule = onSchedule
        self.beforeActiveRead = beforeActiveRead
    }

    func retry() async { syncCalls += 1 }
    func scheduleAfterLocalChange() async {
        scheduleCalls += 1
        onSchedule?()
    }
    func isCloudSyncActive() async throws -> Bool {
        await beforeActiveRead?()
        defer { activeReadCount += 1 }
        if activeReadFails || (activeReadFailsAfterFirst && activeReadCount > 0) {
            throw SnipLibraryError.storeUnavailable
        }
        return active
    }
    func activeReads() -> Int { activeReadCount }
    func syncCount() -> Int { syncCalls }
    func scheduleCount() -> Int { scheduleCalls }
    func prepareCount() -> Int { prepareCalls }
    func setState(_ state: SyncedAttachmentTransferState, for id: UUID) { states[id] = state }
    func syncedAttachmentStates() async throws -> [UUID: SyncedAttachmentTransferState] {
        if stateReadFails { throw SnipLibraryError.storeUnavailable }
        return states
    }

    func prepareSyncedAttachment(_ id: UUID, for use: SyncedAttachmentUse) async throws -> URL {
        prepareCalls += 1
        prepareStarted = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        let ready = prepareCountWaiters.filter { prepareCalls >= $0.0 }
        prepareCountWaiters.removeAll { prepareCalls >= $0.0 }
        ready.forEach { $0.1.resume() }
        return try await withCheckedThrowingContinuation { prepareContinuations.append($0) }
    }

    func waitUntilPrepareStarts() async {
        if prepareStarted { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func waitUntilPrepareCount(_ count: Int) async {
        if prepareCalls >= count { return }
        await withCheckedContinuation { prepareCountWaiters.append((count, $0)) }
    }

    func finishPrepare(with result: Result<URL, any Error>, at index: Int = 0) {
        guard prepareContinuations.indices.contains(index) else { return }
        let continuation = prepareContinuations.remove(at: index)
        switch result {
        case .success(let url): continuation.resume(returning: url)
        case .failure(let error): continuation.resume(throwing: error)
        }
    }
}

/// Answers the transfers of a real sync session.
actor IOSCloudSyncSessionProbe {
    enum Failure: LocalizedError {
        case offline

        var errorDescription: String? { "iCloud is offline." }
    }

    private var result: SnipSnapCloudSyncResult
    private let library: any SnipLibrary
    private let syncError: Failure?
    private let activeLibraryError: Failure?
    private var synchronizeCallCount = 0
    private var retryCallCount = 0
    private var scheduleCallCount = 0
    private var remoteChangeRequestCount = 0
    private let pausesCloudWork: Bool
    private var cloudWorkStarted = false
    private var cloudWorkStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var cloudWorkRelease: CheckedContinuation<Void, Never>?
    private let automaticSyncResults: AsyncStream<SnipSnapCloudSyncResult>

    init(
        result: SnipSnapCloudSyncResult,
        activeLibrary: any SnipLibrary,
        syncError: Failure? = nil,
        activeLibraryError: Failure? = nil,
        pausesCloudWork: Bool = false,
        automaticSyncResults: AsyncStream<SnipSnapCloudSyncResult> = AsyncStream { $0.finish() }
    ) {
        self.result = result
        library = activeLibrary
        self.syncError = syncError
        self.activeLibraryError = activeLibraryError
        self.pausesCloudWork = pausesCloudWork
        self.automaticSyncResults = automaticSyncResults
    }

    nonisolated func makeSession() -> SnipSnapCloudSyncSession {
        SnipSnapCloudSyncSession(
            synchronize: { try await self.synchronize() },
            retry: { try await self.retrySynchronization() },
            scheduleAutomaticSync: { await self.scheduleAutomaticSync() },
            requestRemoteChanges: { await self.requestRemoteChanges() },
            enable: { .enabled },
            activeLibrary: { try await self.activeLibrary() },
            activeRecoveryScope: { nil },
            automaticSyncResults: automaticSyncResults
        )
    }

    private func synchronize() async throws -> SnipSnapCloudSyncResult {
        synchronizeCallCount += 1
        await pauseCloudWorkIfNeeded()
        if let syncError { throw syncError }
        return result
    }

    private func retrySynchronization() async throws -> SnipSnapCloudSyncResult {
        retryCallCount += 1
        await pauseCloudWorkIfNeeded()
        if let syncError { throw syncError }
        return result
    }

    private func scheduleAutomaticSync() async {
        scheduleCallCount += 1
        await pauseCloudWorkIfNeeded()
    }

    private func requestRemoteChanges() async {
        remoteChangeRequestCount += 1
        await pauseCloudWorkIfNeeded()
    }

    private func activeLibrary() throws -> SnipSnapCloudActiveLibrary {
        if let activeLibraryError { throw activeLibraryError }
        return SnipSnapCloudActiveLibrary(library: library, recoveryScope: nil)
    }

    func setResult(_ next: SnipSnapCloudSyncResult) { result = next }
    func syncCount() -> Int { synchronizeCallCount }
    func retryCount() -> Int { retryCallCount }
    func scheduleCount() -> Int { scheduleCallCount }
    func remoteChangeRequests() -> Int { remoteChangeRequestCount }

    func waitUntilCloudWorkStarts() async {
        if cloudWorkStarted { return }
        await withCheckedContinuation { cloudWorkStartWaiters.append($0) }
    }

    func resumeCloudWork() {
        cloudWorkRelease?.resume()
        cloudWorkRelease = nil
    }

    private func pauseCloudWorkIfNeeded() async {
        guard pausesCloudWork else { return }
        cloudWorkStarted = true
        cloudWorkStartWaiters.forEach { $0.resume() }
        cloudWorkStartWaiters.removeAll()
        await withCheckedContinuation { cloudWorkRelease = $0 }
    }
}

actor MutableIOSCloudSyncHandler: SyncedAttachmentHandling {
    private var active: Bool
    private var states: [UUID: SyncedAttachmentTransferState]

    init(active: Bool, states: [UUID: SyncedAttachmentTransferState]) {
        self.active = active
        self.states = states
    }

    func set(active: Bool, states: [UUID: SyncedAttachmentTransferState]) {
        self.active = active
        self.states = states
    }

    func isCloudSyncActive() async throws -> Bool { active }
    func syncedAttachmentStates() async throws -> [UUID: SyncedAttachmentTransferState] {
        states
    }
    func prepareSyncedAttachment(
        _ id: UUID,
        for use: SyncedAttachmentUse
    ) async throws -> URL {
        throw SnipLibraryError.attachmentCopyFailed
    }
}

actor IOSCopyShareActionHandlerProbe: SyncedAttachmentHandling {
    struct PrepareCall: Equatable {
        let id: UUID
        let use: SyncedAttachmentUse
    }

    private let states: [UUID: SyncedAttachmentTransferState]
    private var results: [Result<URL, any Error>]
    private var calls: [PrepareCall] = []

    init(
        states: [UUID: SyncedAttachmentTransferState],
        results: [Result<URL, any Error>]
    ) {
        self.states = states
        self.results = results
    }

    func isCloudSyncActive() async throws -> Bool { true }
    func syncedAttachmentStates() async throws -> [UUID: SyncedAttachmentTransferState] { states }

    func prepareSyncedAttachment(_ id: UUID, for use: SyncedAttachmentUse) async throws -> URL {
        calls.append(PrepareCall(id: id, use: use))
        guard !results.isEmpty else { throw SnipLibraryError.attachmentCopyFailed }
        return try results.removeFirst().get()
    }

    func prepareCalls() -> [PrepareCall] { calls }
}

/// Holds only the next presentation read; attachment preparation remains usable.
actor HeldAttachmentStatusHandler: SyncedAttachmentHandling, LibrarySyncing {
    private var states: [UUID: SyncedAttachmentTransferState]
    private let urls: [UUID: URL]
    private var active = true
    private var holdsNextRead = false
    private var queuesActiveReads = false
    private var release: CheckedContinuation<Void, Never>?
    private var queuedActiveReads: [CheckedContinuation<Void, Never>] = []
    private(set) var isActiveReadHeld = false
    private(set) var prepareCount = 0
    private(set) var isReadHeld = false
    private(set) var schedules = 0
    /// Schedules that arrived carrying a save's attachment copy reporter.
    private(set) var schedulesWithCopyReporter = 0
    private(set) var explicitSyncs = 0

    init(states: [UUID: SyncedAttachmentTransferState] = [:], urls: [UUID: URL] = [:]) {
        self.states = states
        self.urls = urls
    }

    func holdNextRead(queuesActiveReads: Bool = false) {
        holdsNextRead = true
        self.queuesActiveReads = queuesActiveReads
    }
    func setLocalOnly() { active = false }
    func releaseRead() {
        release?.resume(); release = nil
        queuedActiveReads.forEach { $0.resume() }
        queuedActiveReads.removeAll()
    }
    func retry() async { explicitSyncs += 1 }
    func scheduleAfterLocalChange() async {
        schedules += 1
        if AttachmentCopyProgress.report != nil { schedulesWithCopyReporter += 1 }
    }
    func isCloudSyncActive() async throws -> Bool {
        if isReadHeld && queuesActiveReads {
            isActiveReadHeld = true
            await withCheckedContinuation { queuedActiveReads.append($0) }
        }
        return active
    }
    func syncedAttachmentStates() async throws -> [UUID: SyncedAttachmentTransferState] {
        let captured = states
        if holdsNextRead {
            holdsNextRead = false
            isReadHeld = true
            await withCheckedContinuation { release = $0 }
            isReadHeld = false
        }
        return captured
    }
    func prepareSyncedAttachment(_ id: UUID, for use: SyncedAttachmentUse) async throws -> URL {
        prepareCount += 1
        if isReadHeld && queuesActiveReads { await withCheckedContinuation { queuedActiveReads.append($0) } }
        guard let url = urls[id] else { throw SnipLibraryError.attachmentCopyFailed }
        return url
    }
}
