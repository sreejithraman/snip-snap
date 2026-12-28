import Foundation
import SnipSnapCore

@MainActor
extension IOSAppModel {
    @MainActor
    final class AttachmentCapture {
        private let snips: [Snip]
        private let allowsDeletion: Bool
        private(set) var isValid = true

        init(snips: [Snip], allowsDeletion: Bool) {
            self.snips = snips
            self.allowsDeletion = allowsDeletion
        }

        func validate(in currentSnips: [Snip]) {
            guard isValid else { return }
            isValid = snips.allSatisfy { captured in
                guard let current = currentSnips.first(where: { $0.id == captured.id }) else {
                    return allowsDeletion
                }
                return captured.attachments.allSatisfy { current.attachments.contains($0) }
            }
        }
    }

    struct PendingAttachmentCapture {
        weak var value: AttachmentCapture?
    }

    func captureAttachments(in snips: [Snip], allowingDeletion: Bool) -> AttachmentCapture {
        let capture = AttachmentCapture(snips: snips, allowsDeletion: allowingDeletion)
        capture.validate(in: self.snips)
        attachmentCaptures.removeAll { $0.value == nil }
        attachmentCaptures.append(PendingAttachmentCapture(value: capture))
        return capture
    }

    struct PreparedAttachmentRecord {
        var url: URL
        var identity: PreparedAttachmentIdentity?
    }

    /// The preparations of one attachment that are running at the same time.
    struct AttachmentPreparationGroup {
        var memberCount = 0
        var strongestOutcome = AttachmentPreparationOutcome.cancelled
        /// Shown again when every member is cancelled. Each refresh replaces it.
        var reportedState: SyncedAttachmentTransferState?

        var shownState: SyncedAttachmentTransferState? {
            if strongestOutcome == .succeeded { return .available }
            if memberCount > 0 { return .syncing }
            if strongestOutcome == .failed { return .failed }
            return reportedState
        }
    }
    /// Declared weakest first, so a group keeps the strongest outcome of its members.
    enum AttachmentPreparationOutcome: Comparable {
        case cancelled
        case failed
        case succeeded
    }
    /// Where attachment files come from once the app knows whether iCloud sync is on.
    enum AttachmentFileSource: Equatable {
        /// No iCloud handler, or iCloud sync is off: library files are used as they are.
        case libraryFiles
        /// iCloud sync is on. Until its transfer states are current, only verified downloads show.
        case iCloudSync(statesAreCurrent: Bool)
    }
    enum CloudAttachmentKnowledge {
        /// Whether iCloud sync is on is unknown: never read, being read by `refresh`, or the read failed.
        case unknown(lastKnown: AttachmentFileSource?, refresh: UUID?)
        /// iCloud sync is on and `refresh` is reading its transfer states; the last ones stay in use.
        case readingStates(refresh: UUID, lastStatesAreCurrent: Bool)
        case known(AttachmentFileSource)

        var source: AttachmentFileSource? {
            switch self {
            case .unknown(let lastKnown, .some): lastKnown
            case .unknown: nil
            case .readingStates(_, let lastStatesAreCurrent):
                .iCloudSync(statesAreCurrent: lastStatesAreCurrent)
            case .known(let source): source
            }
        }

        var lastKnownSource: AttachmentFileSource? {
            if case .unknown(let lastKnown, _) = self { return lastKnown }
            return source
        }

        var refresh: UUID? {
            switch self {
            case .unknown(_, let refresh): refresh
            case .readingStates(let refresh, _): refresh
            case .known: nil
            }
        }
    }
    var isCloudSyncActive: Bool {
        if case .iCloudSync = cloudAttachmentKnowledge.lastKnownSource { return true }
        return false
    }

    func attachmentURL(for attachmentID: UUID) -> URL? {
        switch cloudAttachmentKnowledge.source {
        case nil:
            return preparedAttachments[attachmentID]?.url
        case .libraryFiles:
            return attachmentURLs[attachmentID]
        case .iCloudSync(let statesAreCurrent):
            if !statesAreCurrent || attachmentTransferStates[attachmentID] != nil {
                return preparedAttachments[attachmentID]?.url
            }
            return attachmentURLs[attachmentID]
        }
    }

    func usableAttachmentURL(for attachmentID: UUID) -> URL? {
        guard let url = attachmentURL(for: attachmentID),
              isAvailablePreparedAttachment(url) else { return nil }
        return url
    }

    func attachmentTransferState(for attachmentID: UUID) -> SyncedAttachmentTransferState {
        if let state = attachmentTransferStates[attachmentID] { return state }
        switch cloudAttachmentKnowledge.source {
        case nil, .iCloudSync(statesAreCurrent: false):
            return .waiting
        case .libraryFiles, .iCloudSync(statesAreCurrent: true):
            return attachmentURLs[attachmentID] == nil ? .waiting : .available
        }
    }

    /// Prepared bytes may be cached, but a stale page/search request must not present them.
    func prepareAttachmentPreview(_ attachmentID: UUID) async -> URL? {
        let originRevision = selectionRevision
        let url = await prepareAttachment(
            attachmentID, for: .preview,
            failureIsRelevant: { self.selectionRevision == originRevision }
        )
        guard !Task.isCancelled, selectionRevision == originRevision else { return nil }
        return url
    }

    func prepareAttachment(
        _ attachmentID: UUID,
        for use: SyncedAttachmentUse,
        fallbackLocalURL: URL? = nil,
        capturedSnipID: UUID? = nil,
        showsFailureAlert: Bool = true,
        onFailure: ((String) -> Void)? = nil,
        onCancellation: (() -> Void)? = nil,
        failureIsRelevant: () -> Bool = { true }
    ) async -> URL? {
        guard let sourceRevision = attachmentSourceRevision else { return nil }
        if let capturedSnipID, !snips.contains(where: { $0.id == capturedSnipID }) {
            guard use == .copy else { return nil }
            do {
                if let fallbackLocalURL, isAvailablePreparedAttachment(fallbackLocalURL) {
                    return fallbackLocalURL
                }
                guard let attachmentHandler else { return nil }
                let url = try await attachmentHandler.prepareSyncedAttachment(attachmentID, for: .copy)
                guard attachmentSourceRevision == sourceRevision, !Task.isCancelled else { return nil }
                return url
            } catch {
                guard attachmentSourceRevision == sourceRevision else { return nil }
                if error is CancellationError || Task.isCancelled { onCancellation?() }
                else { onFailure?(diagnosticErrorCode(error)) }
                return nil
            }
        }
        if let preparedURL = preparedAttachments[attachmentID]?.url,
           isAvailablePreparedAttachment(preparedURL)
        {
            attachmentTransferStates[attachmentID] = .available
            return preparedURL
        }
        preparedAttachments[attachmentID] = nil
        let localURL = [fallbackLocalURL, attachmentURLs[attachmentID]]
            .compactMap { $0 }
            .first(where: isAvailablePreparedAttachment)
        guard let attachmentHandler else { return localURL }
        let source = cloudAttachmentKnowledge.source
        if source == .libraryFiles {
            return localURL
        }
        if source == .iCloudSync(statesAreCurrent: true),
           attachmentTransferStates[attachmentID] == nil,
           let localURL
        {
            return localURL
        }
        var group = attachmentPreparations[attachmentID] ?? AttachmentPreparationGroup(
            reportedState: attachmentTransferStates[attachmentID] ?? .waiting
        )
        group.memberCount += 1
        attachmentPreparations[attachmentID] = group
        attachmentTransferStates[attachmentID] = .syncing
        let identity = preparedAttachmentIdentity(for: attachmentID)
        do {
            let url = try await attachmentHandler.prepareSyncedAttachment(attachmentID, for: use)
            guard attachmentSourceRevision == sourceRevision else { return nil }
            let currentIdentity = preparedAttachmentIdentity(for: attachmentID)
            if let identity, let currentIdentity, identity != currentIdentity {
                finishAttachmentPreparation(attachmentID, outcome: .cancelled)
                return nil
            }
            // A captured Copy may finish after ordinary deletion without restoring model entries.
            if identity != nil, currentIdentity == nil {
                attachmentPreparations[attachmentID] = nil
                attachmentTransferStates[attachmentID] = nil
                return use == .copy ? url : nil
            }
            attachmentURLs[attachmentID] = url
            preparedAttachments[attachmentID] = PreparedAttachmentRecord(
                url: url,
                identity: identity ?? currentIdentity
            )
            finishAttachmentPreparation(attachmentID, outcome: .succeeded)
            return url
        } catch is CancellationError {
            guard attachmentSourceRevision == sourceRevision else { return nil }
            finishAttachmentPreparation(attachmentID, outcome: .cancelled)
            onCancellation?()
            return nil
        } catch {
            guard attachmentSourceRevision == sourceRevision else { return nil }
            if Task.isCancelled {
                finishAttachmentPreparation(attachmentID, outcome: .cancelled)
                onCancellation?()
                return nil
            }
            if let preparedURL = preparedAttachments[attachmentID]?.url,
               isAvailablePreparedAttachment(preparedURL) {
                finishAttachmentPreparation(attachmentID, outcome: .cancelled)
                return preparedURL
            }
            finishAttachmentPreparation(attachmentID, outcome: .failed)
            let code = diagnosticErrorCode(error)
            switch use {
            case .preview, .open:
                if showsFailureAlert && failureIsRelevant() {
                    let message = String(localized: "Couldn’t download this file. Try again.")
                    if errorMessage != message {
                        diagnostics.record(.failure(
                            operation: "attachment.prepare",
                            errorCode: code,
                            visibility: .user
                        ))
                    }
                    presentFailure(AppFailure(message: message, operation: "attachment.prepare", diagnosticCode: code))
                } else {
                    diagnostics.record(.failure(
                        operation: "attachment.prepare",
                        errorCode: code,
                        visibility: .background
                    ))
                }
            case .copy, .export:
                onFailure?(code)
            }
            return nil
        }
    }

    private func finishAttachmentPreparation(
        _ attachmentID: UUID, outcome: AttachmentPreparationOutcome
    ) {
        guard var group = attachmentPreparations[attachmentID] else { return }
        group.memberCount -= 1
        group.strongestOutcome = max(group.strongestOutcome, outcome)
        attachmentTransferStates[attachmentID] = group.shownState
        attachmentPreparations[attachmentID] = group.memberCount > 0 ? group : nil
    }

    struct PreparedAttachmentIdentity: Equatable {
        var fileName: String
        var byteCount: Int64
    }

    private func preparedAttachmentIdentity(for attachmentID: UUID) -> PreparedAttachmentIdentity? {
        guard let attachment = snips.lazy.flatMap(\.attachments).first(where: { $0.id == attachmentID })
        else { return nil }
        return PreparedAttachmentIdentity(
            fileName: attachment.fileName,
            byteCount: attachment.byteCount
        )
    }

    func retainPreparedAttachments(in snapshot: SnipLibrarySnapshot) {
        let attachments = Dictionary(
            snapshot.snips.flatMap(\.attachments).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        preparedAttachments = preparedAttachments.filter { id, prepared in
            guard let attachment = attachments[id],
                  let identity = prepared.identity,
                  attachment.fileName == identity.fileName,
                  attachment.byteCount == identity.byteCount,
                  isAvailablePreparedAttachment(prepared.url) else { return false }
            return true
        }
    }

    private func isAvailablePreparedAttachment(_ url: URL) -> Bool {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return false }
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [
            .isRegularFileKey,
            .isSymbolicLinkKey,
        ]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    func scheduleAttachmentTransferStateRefresh() {
        guard let revision = attachmentSourceRevision else { return }
        Task { [weak self] in
            guard let self, self.attachmentSourceRevision == revision else { return }
            await self.refreshAttachmentTransferStates()
        }
    }

    func refreshAttachmentTransferStates() async {
        guard let revision = attachmentSourceRevision else { return }
        guard let attachmentHandler else {
            cloudAttachmentKnowledge = .known(.libraryFiles)
            replaceAttachmentTransferStates(with: Dictionary(uniqueKeysWithValues:
                attachmentURLs.keys.map { ($0, .available) }
            ))
            return
        }
        let refresh = UUID()
        let lastKnown = cloudAttachmentKnowledge.lastKnownSource
        cloudAttachmentKnowledge = .unknown(lastKnown: lastKnown, refresh: refresh)
        // A failed read keeps the last known states while iCloud is unavailable.
        let isActive: Bool
        do {
            isActive = try await attachmentHandler.isCloudSyncActive()
        } catch {
            guard attachmentSourceRevision == revision, cloudAttachmentKnowledge.refresh == refresh else { return }
            if case .iCloudSync = lastKnown {
                cloudAttachmentKnowledge = .unknown(
                    lastKnown: .iCloudSync(statesAreCurrent: false), refresh: nil
                )
            } else {
                cloudAttachmentKnowledge = .unknown(lastKnown: lastKnown, refresh: nil)
            }
            return
        }
        guard attachmentSourceRevision == revision, cloudAttachmentKnowledge.refresh == refresh else { return }
        guard isActive else {
            cloudAttachmentKnowledge = .known(.libraryFiles)
            replaceAttachmentTransferStates(with: [:])
            preparedAttachments.removeAll()
            return
        }
        // With iCloud sync off, its empty transfer states were current.
        let lastStatesAreCurrent = switch lastKnown {
        case nil: false
        case .libraryFiles: true
        case .iCloudSync(let statesAreCurrent): statesAreCurrent
        }
        cloudAttachmentKnowledge = .readingStates(
            refresh: refresh, lastStatesAreCurrent: lastStatesAreCurrent
        )
        let states: [UUID: SyncedAttachmentTransferState]
        do {
            states = try await attachmentHandler.syncedAttachmentStates()
        } catch {
            guard attachmentSourceRevision == revision, cloudAttachmentKnowledge.refresh == refresh else { return }
            cloudAttachmentKnowledge = .known(.iCloudSync(statesAreCurrent: false))
            return
        }
        guard attachmentSourceRevision == revision, cloudAttachmentKnowledge.refresh == refresh else { return }
        replaceAttachmentTransferStates(with: states)
        cloudAttachmentKnowledge = .known(.iCloudSync(statesAreCurrent: true))
        // Failed must show the failure badge, not the downloaded photo.
        // Waiting and syncing keep it, or a refresh brings the spinner back.
        preparedAttachments = preparedAttachments.filter { id, _ in
            guard let state = attachmentTransferStates[id] else { return false }
            return state != .failed
        }
    }

    func replaceAttachmentTransferStates(
        with states: [UUID: SyncedAttachmentTransferState]
    ) {
        attachmentTransferStates = states
        for id in attachmentPreparations.keys {
            attachmentPreparations[id]?.reportedState = states[id]
        }
    }
}
