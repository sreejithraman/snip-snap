import Observation
import ImageIO
import SnipSnapCore
import SnipSnapCloud
import SnipSnapPersistence
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import SnipSnapiOS
import SnipSnapTestSupport

typealias JSONSnipLibrary = SnipSnapTestSupport.JSONSnipLibrary

@MainActor
class IOSModelTestCase: XCTestCase {
    func makeModel(library: any SnipLibrary) -> IOSAppModel {
        IOSAppModel(library: library)
    }

    func makeImportModel(
        library: any SnipLibrary, librarySync: (any LibrarySyncing)? = nil
    ) -> IOSAppModel {
        // The shipped assembly with no sync-mode manifest keeps the library and has no recovery scope.
        let assembly = SnipLibraryAssembly(
            library: library,
            syncModeRootURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("IOSImportModel-\(UUID().uuidString)", isDirectory: true)
        )
        return IOSAppModel(
            library: assembly.library,
            previewBackupImport: assembly.previewBackupImport,
            librarySync: librarySync
        )
    }

    func makeFeedback() -> IOSHapticFeedback {
        let suite = "copy-check-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let feedback = IOSHapticFeedback(defaults: defaults, player: RecordingHapticPlayer())
        feedback.isActive = true
        return feedback
    }
}

extension IOSAppModel {
    /// Presents an unrelated dialog failure without recording diagnostics.
    func presentDialogFailure(_ message: String) {
        presentFailure(AppFailure(message: message, operation: "app.user_action", diagnosticCode: "presentation.message"))
    }
}

/// Readiness waits for work a test started. Cold CI simulators can stall for tens of seconds, so the
/// bound holds there; a met condition returns at once, and only broken behavior waits the full bound.
enum TestReadiness {
    static let timeout: TimeInterval = 30

    /// Polls `condition`, suspending between checks, until it holds or the bound passes.
    @MainActor
    static func wait(timeout: TimeInterval = TestReadiness.timeout, until condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while await !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

/// Brings up the keyboard once per test process. CI's focus timeouts have come in a host's first keyboard
/// session after launch (a correlation, not a proven cause), so focus tests warm it up first.
@MainActor
enum TestKeyboard {
    private static var isWarm = false
    /// Long enough for CI's slowest observed show (about 7 s); short enough that a Simulator with a
    /// hardware keyboard, where the keyboard never shows, doesn't pay the full readiness bound.
    private static let showTimeout: TimeInterval = 15

    /// Logs whether the keyboard showed, so CI logs can tell a warmed run from one where it never appeared,
    /// for example with a hardware keyboard connected. Never fails the test.
    static func warmUp() async {
        guard !isWarm else { return }
        isWarm = true
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            NSLog("TestKeyboard: no window scene, skipped the warm-up")
            return
        }
        let shown = KeyboardFlag(), hidden = KeyboardFlag()
        let center = NotificationCenter.default
        let observers = [
            center.addObserver(forName: UIResponder.keyboardDidShowNotification, object: nil, queue: nil) { _ in shown.set() },
            center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: nil) { _ in hidden.set() },
        ]
        defer { observers.forEach { center.removeObserver($0) } }

        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        let field = UITextView(frame: CGRect(x: 0, y: 100, width: 200, height: 40))
        controller.view.addSubview(field)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let start = ContinuousClock.now
        let tookFocus = field.becomeFirstResponder()
        let didShow = await TestReadiness.wait(timeout: showTimeout) { shown.value }
        let elapsed = ContinuousClock.now - start
        if didShow {
            NSLog("TestKeyboard: keyboard showed after %@", "\(elapsed)")
        } else {
            NSLog("TestKeyboard: keyboard did not show within %@ (took focus: %@); continuing", "\(elapsed)", "\(tookFocus)")
        }
        field.resignFirstResponder()
        // Let the keyboard finish leaving, so the first measured test starts without it.
        if didShow, await !TestReadiness.wait(until: { hidden.value }) {
            NSLog("TestKeyboard: keyboard did not hide after the warm-up")
        }
    }
}

/// Names which focus step failed: each composer's mount and first-responder state, the focus binding,
/// and whether the host's window is key.
@MainActor
func composerFocusDiagnostics(_ host: UIViewController, focused: Bool) -> String {
    func composers(in view: UIView) -> [ComposerTextView] {
        (view as? ComposerTextView).map { [$0] } ?? view.subviews.flatMap { composers(in: $0) }
    }
    let states = composers(in: host.view).map {
        "mounted=\($0.window != nil) firstResponder=\($0.isFirstResponder) canBecome=\($0.canBecomeFirstResponder)"
    }
    return "composers=\(states) binding=\(focused) keyWindow=\(host.view.window?.isKeyWindow ?? false)"
}

private final class KeyboardFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false

    func set() { lock.withLock { isSet = true } }
    var value: Bool { lock.withLock { isSet } }
}

@MainActor
final class RecordingHapticPlayer: IOSHapticPlaying {
    var prepared: [IOSHapticFeedback.Meaning] = []
    var played: [IOSHapticFeedback.Meaning] = []
    func prepare(_ meaning: IOSHapticFeedback.Meaning) { prepared.append(meaning) }
    func play(_ meaning: IOSHapticFeedback.Meaning) { played.append(meaning) }
}

final class IOSDiagnosticRecorderProbe: @unchecked Sendable {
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

actor ModelTestLibrary: SnipLibrary {
    private var snips: [Snip]
    private var lists: [SnipList] = [.inbox]
    private let attachmentURLs: [UUID: URL]
    private(set) var lastAddedAttachmentURLs: [URL] = []
    private(set) var lastAttachmentEdit: (snipID: UUID, content: String, edits: [SnipAttachmentEdit])?
    private var attachmentPruneCalls = 0
    private var recovery: SnipRecoverySnapshot
    private var resolvedChoices: [SnipRecoveryChoice] = []
    private var attachmentRetentionCalls: [Set<UUID>] = []
    private let commandDelay: Duration?
    private let failsDeletion: Bool
    private let failsDone: Bool
    private var failsReopenOnce: Bool
    private var failsRestoreOnce: Bool
    private let failsListDeletion: Bool
    private var failsMoveOnce: Bool
    private var failsNextAdd = false
    private var failsNextRecoveryChoice = false
    private var readError: (any Error)?
    private let rejectsCancelledCommands: Bool
    private var suspendsFirstCommand: Bool
    private var suspendsNextSnapshot = false
    private var snapshotStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var snapshotContinuation: CheckedContinuation<Void, Never>?
    private var firstCommandStarted = false
    private var firstCommandStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstCommandContinuation: CheckedContinuation<Void, Never>?
    /// The copy reporter the suspended command's save set, as the real library's copy would read it.
    private var firstCommandCopyReport: (@Sendable (Int64) -> Void)?
    private var recoveryStarted = false
    private var suspendsNextRecovery = false
    private var recoveryStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var recoveryContinuation: CheckedContinuation<Void, Never>?
    private var activeCommandCount = 0
    private var maximumActiveCommandCount = 0
    private var lastMergedIDs: Set<UUID>?

    init(
        snips: [Snip] = [],
        lists: [SnipList] = [.inbox],
        recovery: SnipRecoverySnapshot = .empty,
        attachmentURLs: [UUID: URL] = [:],
        commandDelay: Duration? = nil,
        suspendsFirstCommand: Bool = false,
        failsDeletion: Bool = false,
        failsDone: Bool = false,
        failsReopenOnce: Bool = false,
        failsRestoreOnce: Bool = false,
        failsListDeletion: Bool = false,
        failsMoveOnce: Bool = false,
        rejectsCancelledCommands: Bool = false
    ) {
        self.snips = snips
        self.lists = lists
        self.recovery = recovery
        self.attachmentURLs = attachmentURLs
        self.commandDelay = commandDelay
        self.suspendsFirstCommand = suspendsFirstCommand
        self.failsDeletion = failsDeletion
        self.failsDone = failsDone
        self.failsReopenOnce = failsReopenOnce
        self.failsRestoreOnce = failsRestoreOnce
        self.failsListDeletion = failsListDeletion
        self.failsMoveOnce = failsMoveOnce
        self.rejectsCancelledCommands = rejectsCancelledCommands
    }

    func addedAttachmentURLs() -> [URL] {
        lastAddedAttachmentURLs
    }

    func pruneCalls() -> Int {
        attachmentPruneCalls
    }

    func replaceText(_ text: String, for id: UUID) {
        guard let index = snips.firstIndex(where: { $0.id == id }) else { return }
        snips[index].content = text
    }

    func replaceAttachments(_ attachments: [SnipAttachment], on snipID: UUID) {
        guard let index = snips.firstIndex(where: { $0.id == snipID }) else { return }
        snips[index].attachments = attachments
    }

    /// Stands in for a repository refresh, such as a sync apply, that rewrites a stored snip.
    func replaceSnip(_ snip: Snip) {
        guard let index = snips.firstIndex(where: { $0.id == snip.id }) else { return }
        snips[index] = snip
    }

    func resolutionChoices() -> [SnipRecoveryChoice] {
        resolvedChoices
    }

    func recoverySnapshot(in scope: SnipRecoveryScope) async -> SnipRecoverySnapshot {
        _ = scope
        if suspendsNextRecovery {
            suspendsNextRecovery = false
            recoveryStartWaiters.forEach { $0.resume() }
            recoveryStartWaiters.removeAll()
            await withCheckedContinuation { recoveryContinuation = $0 }
        }
        return recovery
    }

    func suspendNextRecovery() {
        suspendsNextRecovery = true
    }

    func waitUntilRecoveryStarts() async {
        if recoveryContinuation != nil { return }
        await withCheckedContinuation { recoveryStartWaiters.append($0) }
    }

    func resumeRecovery() {
        recoveryContinuation?.resume()
        recoveryContinuation = nil
    }

    func resolveRecovery(
        _ id: UUID,
        in scope: SnipRecoveryScope,
        choice: SnipRecoveryChoice,
        expectation: SnipRecoveryExpectation?
    ) async throws -> SnipLibrarySnapshot {
        if let expectation, case .snip(let review) = expectation.record {
            guard expectation.currentSnip == recovery.currentSnip(for: review, in: snips) else {
                throw SnipLibraryError.recoveryChanged
            }
        }
        return try await resolveRecovery(id, in: scope, choice: choice)
    }

    func resolveRecovery(
        _ id: UUID,
        in scope: SnipRecoveryScope,
        choice: SnipRecoveryChoice
    ) async throws -> SnipLibrarySnapshot {
        recoveryStarted = true
        activeCommandCount += 1
        maximumActiveCommandCount = max(maximumActiveCommandCount, activeCommandCount)
        defer { activeCommandCount -= 1 }
        _ = scope
        guard recovery.pendingSnips.contains(where: { $0.id == id })
            || recovery.pendingLists.contains(where: { $0.id == id })
        else { throw SnipLibraryError.recoveryNotFound }
        if suspendsFirstCommand {
            suspendsFirstCommand = false
            firstCommandStarted = true
            firstCommandStartWaiters.forEach { $0.resume() }
            firstCommandStartWaiters.removeAll()
            await withCheckedContinuation { firstCommandContinuation = $0 }
        }
        if failsNextRecoveryChoice {
            failsNextRecoveryChoice = false
            throw SnipLibraryError.storeUnavailable
        }
        resolvedChoices.append(choice)
        recovery = SnipRecoverySnapshot(
            pendingSnips: recovery.pendingSnips.filter { $0.id != id },
            pendingLists: recovery.pendingLists.filter { $0.id != id }
        )
        return makeSnapshot(sortMode: .chronological)
    }

    func retentionCalls() -> [Set<UUID>] {
        attachmentRetentionCalls
    }

    func waitUntilFirstCommandStarts() async {
        if firstCommandStarted { return }
        await withCheckedContinuation { firstCommandStartWaiters.append($0) }
    }

    func failNextAdd() {
        failsNextAdd = true
    }

    func suspendNextCommand() {
        firstCommandStarted = false
        suspendsFirstCommand = true
    }

    /// Reports bytes copied, as the suspended command's attachment copy would.
    func reportCopied(_ bytes: Int64) {
        firstCommandCopyReport?(bytes)
    }

    func resumeFirstCommand() {
        firstCommandContinuation?.resume()
        firstCommandContinuation = nil
    }

    func didRecoveryStart() -> Bool {
        recoveryStarted
    }

    func suspendNextSnapshot() {
        suspendsNextSnapshot = true
    }

    func waitUntilSnapshotStarts() async {
        if snapshotContinuation != nil { return }
        await withCheckedContinuation { snapshotStartWaiters.append($0) }
    }

    func resumeSnapshot() {
        snapshotContinuation?.resume()
        snapshotContinuation = nil
    }

    /// Like the managed library, an unreadable one still shows an empty Inbox.
    func snapshot(sortedBy sortMode: SnipSortMode) async -> SnipLibrarySnapshot {
        (try? await checkedSnapshot(sortedBy: sortMode)) ?? SnipLibrarySnapshot(snips: [], lists: [.inbox])
    }

    func checkedSnapshot(sortedBy sortMode: SnipSortMode) async throws -> SnipLibrarySnapshot {
        if suspendsNextSnapshot {
            suspendsNextSnapshot = false
            snapshotStartWaiters.forEach { $0.resume() }
            snapshotStartWaiters.removeAll()
            await withCheckedContinuation { snapshotContinuation = $0 }
        }
        if let readError { throw readError }
        return makeSnapshot(sortMode: sortMode)
    }

    func setUnreadable(_ unreadable: Bool) {
        readError = unreadable ? SnipLibraryError.storeUnavailable : nil
    }

    func failNextRecoveryChoice() {
        failsNextRecoveryChoice = true
    }

    func failReads(with error: any Error) {
        readError = error
    }

    func perform(
        _ command: SnipLibraryCommand,
        sortedBy sortMode: SnipSortMode
    ) async throws -> SnipLibraryUpdate {
        if let readError { throw readError }
        activeCommandCount += 1
        maximumActiveCommandCount = max(maximumActiveCommandCount, activeCommandCount)
        defer { activeCommandCount -= 1 }
        if suspendsFirstCommand {
            suspendsFirstCommand = false
            firstCommandStarted = true
            firstCommandCopyReport = AttachmentCopyProgress.report
            firstCommandStartWaiters.forEach { $0.resume() }
            firstCommandStartWaiters.removeAll()
            await withCheckedContinuation { firstCommandContinuation = $0 }
        }
        if let commandDelay { try? await Task.sleep(for: commandDelay) }
        if rejectsCancelledCommands { try Task.checkCancellation() }
        let outcome = try apply(command)
        return SnipLibraryUpdate(snapshot: makeSnapshot(sortMode: sortMode), outcome: outcome)
    }

    func maximumConcurrentOperations() -> Int {
        maximumActiveCommandCount
    }

    func mergedIDs() -> Set<UUID>? { lastMergedIDs }

    private func apply(_ command: SnipLibraryCommand) throws -> SnipLibraryOutcome {
        let outcome: SnipLibraryOutcome
        switch command {
        case .add(
            let content, let origin, let source, let listID, let attachmentURLs, let requestID,
            let now
        ):
            if failsNextAdd {
                failsNextAdd = false
                throw SnipLibraryError.attachmentCopyFailed
            }
            // Like the real library, a request ID saves once.
            if snips.contains(where: { $0.requestID == requestID }) {
                return .add(.duplicate)
            }
            lastAddedAttachmentURLs = attachmentURLs
            let snip = Snip(
                requestID: requestID,
                createdAt: now,
                content: content,
                origin: origin,
                source: source,
                listID: listID,
                manualPosition: nextTopPosition(in: listID)
            )
            snips.append(snip)
            outcome = .add(.added(snip.id))
        case .update(let id, let content, _, _, let now):
            guard let index = snips.firstIndex(where: { $0.id == id }) else {
                throw SnipLibraryError.snipNotFound
            }
            snips[index].content = content
            snips[index].updatedAt = now
            outcome = .none
        case .editAttachments(let snipID, let content, let edits, _, let now):
            guard let index = snips.firstIndex(where: { $0.id == snipID }) else {
                throw SnipLibraryError.snipNotFound
            }
            lastAttachmentEdit = (snipID, content, edits)
            snips[index].content = content
            snips[index].updatedAt = now
            outcome = .none
        case .merge(let ids, let now):
            lastMergedIDs = ids
            let merged = Snip(createdAt: now, content: "Controlled merge result", origin: .quickEntry)
            snips.removeAll { ids.contains($0.id) }
            snips.append(merged)
            outcome = .merged(merged)
        case .delete(let ids):
            if failsDeletion { throw SnipLibraryError.snipNotFound }
            snips.removeAll { ids.contains($0.id) }
            outcome = .none
        case .pruneAttachments(let retainedIDs):
            attachmentPruneCalls += 1
            attachmentRetentionCalls.append(retainedIDs)
            outcome = .none
        case .restore(let restored), .undoDelete(let restored):
            if failsRestoreOnce {
                failsRestoreOnce = false
                throw SnipLibraryError.storeUnavailable
            }
            let existing = Set(snips.map(\.id))
            snips.append(contentsOf: restored.filter { !existing.contains($0.id) })
            outcome = .none
        case .setDone(let ids, let done):
            if failsDone { throw SnipLibraryError.storeUnavailable }
            if !done, failsReopenOnce {
                failsReopenOnce = false
                throw SnipLibraryError.storeUnavailable
            }
            for index in snips.indices where ids.contains(snips[index].id) {
                snips[index].isDone = done
                snips[index].updatedAt = Date()
            }
            outcome = .none
        case .place where failsMoveOnce, .moveChronologically where failsMoveOnce:
            failsMoveOnce = false
            throw SnipLibraryError.storeUnavailable
        case .place(let ids, let listID, let destinationID, let sortMode):
            let moving = Set(ids)
            var destination = Snip.sorted(
                snips.filter { $0.listID == listID && !moving.contains($0.id) },
                by: sortMode
            ).map(\.id)
            let insertion = destinationID.flatMap(destination.firstIndex) ?? destination.endIndex
            destination.insert(contentsOf: ids, at: insertion)
            let sourceLists = Set(snips.filter { moving.contains($0.id) }.map(\.listID))
            for index in snips.indices where moving.contains(snips[index].id) {
                snips[index].listID = listID
            }
            reindex(listID: listID, orderedIDs: destination)
            for sourceList in sourceLists where sourceList != listID { reindex(listID: sourceList) }
            outcome = .none
        case .moveChronologically(let ids, let listID):
            for index in snips.indices where ids.contains(snips[index].id) && snips[index].listID != listID {
                snips[index].listID = listID
                snips[index].manualPosition = nextTopPosition(in: listID, excluding: Set(ids))
            }
            outcome = .none
        case .createList(let proposedName, let systemImage, let color, let namePolicy):
            var name = proposedName
            if namePolicy == .available {
                var suffix = 2
                while lists.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    name = "\(proposedName) (\(suffix))"
                    suffix += 1
                }
            }
            guard !lists.contains(where: {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) else { throw SnipLibraryError.duplicateList }
            let list = SnipList(
                id: UUID(),
                name: name,
                systemImage: systemImage,
                color: color,
                position: lists.count
            )
            lists.append(list)
            outcome = .listCreated(list)
        case .updateList(let id, let name, let systemImage, let color):
            guard let index = lists.firstIndex(where: { $0.id == id }) else {
                throw SnipLibraryError.invalidList
            }
            guard !lists.contains(where: {
                $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) else { throw SnipLibraryError.duplicateList }
            lists[index].name = name
            lists[index].systemImage = systemImage
            if case .set(let value) = color { lists[index].color = value }
            outcome = .none
        case .deleteList(let id):
            if failsListDeletion { throw SnipLibraryError.snipNotFound }
            lists.removeAll { $0.id == id }
            for index in snips.indices where snips[index].listID == id {
                snips[index].listID = SnipList.inboxID
            }
            for index in lists.indices { lists[index].position = index }
            outcome = .none
        case .batch(let commands):
            var last: SnipLibraryOutcome = .none
            for command in commands {
                let next = try apply(command)
                if next != .none { last = next }
            }
            outcome = last
        case .guarded(let expectation, let command):
            let snipsByID = Dictionary(uniqueKeysWithValues: snips.map { ($0.id, $0) })
            let listsByID = Dictionary(uniqueKeysWithValues: lists.map { ($0.id, $0) })
            guard expectation.expectedSnips.allSatisfy({ snipsByID[$0.id] == $0 }),
                expectation.expectedCompletionSnips.allSatisfy({ expected in
                    guard let current = snipsByID[expected.id] else { return false }
                    return current.requestID == expected.requestID
                        && current.content == expected.content
                        && current.attachments == expected.attachments
                        && current.pinnedAt == expected.pinnedAt
                        && current.isDone == expected.isDone
                }),
                expectation.expectedLists.allSatisfy({ listsByID[$0.id] == $0 }),
                expectation.requiredListIDs.allSatisfy({ listsByID[$0] != nil }),
                expectation.expectedListMemberships.allSatisfy({ listID, expectedIDs in
                    listsByID[listID] != nil
                        && Set(snips.lazy.filter { $0.listID == listID }.map(\.id)) == expectedIDs
                })
            else { throw SnipLibraryError.snipChanged }
            outcome = try apply(command)
        default:
            outcome = .none
        }
        return outcome
    }

    private func makeSnapshot(sortMode: SnipSortMode) -> SnipLibrarySnapshot {
        let orderedSnips = lists.sorted { $0.position < $1.position }.flatMap { list in
            Snip.sorted(snips.filter { $0.listID == list.id }, by: sortMode)
        }
        let orderedLists = lists.sorted { $0.position < $1.position }
        return SnipLibrarySnapshot(
            snips: canonicalRoundTrip(orderedSnips),
            lists: canonicalRoundTrip(orderedLists),
            attachmentURLs: attachmentURLs
        )
    }

    private func canonicalRoundTrip<Value: Codable>(_ value: Value) -> Value {
        guard let data = try? JSONEncoder().encode(value),
            let decoded = try? JSONDecoder().decode(Value.self, from: data)
        else { return value }
        return decoded
    }

    private func nextTopPosition(in listID: UUID, excluding: Set<UUID> = []) -> Int64 {
        (snips.filter { $0.listID == listID && !excluding.contains($0.id) }
            .map(\.manualPosition).min() ?? 1) - 1
    }

    private func reindex(listID: UUID, orderedIDs: [UUID]? = nil) {
        let ids = orderedIDs ?? Snip.sorted(
            snips.filter { $0.listID == listID },
            by: .manual
        ).map(\.id)
        for (position, id) in ids.enumerated() {
            guard let index = snips.firstIndex(where: { $0.id == id }) else { continue }
            snips[index].manualPosition = Int64(position)
        }
    }
}
