import Foundation
import SnipSnapCore

@MainActor
extension AppModel {
    /// Routes composer text for lists that left the library.
    struct ComposerRedirection {
        private enum DeletedList {
            /// Deleted in this draft scope. Its draft text moved to the end of Inbox at
            /// `inboxRevision`; later text from its composer replaces that tail.
            case redirected(text: String, inboxRevision: UInt64)
            /// Left with the previous draft scope. Its composer no longer writes.
            case retired
        }

        /// A list with no entry owns no Inbox tail, so its redirected text appends.
        private var deletedLists: [UUID: DeletedList] = [:]
        private var inboxRevision: UInt64 = 0

        func isRetired(_ listID: UUID) -> Bool {
            if case .retired = deletedLists[listID] { true } else { false }
        }

        mutating func inboxChanged() { inboxRevision &+= 1 }

        mutating func listsReturned(_ liveIDs: Set<UUID>) {
            deletedLists = deletedLists.filter { !liveIDs.contains($0.key) }
        }

        mutating func listDeleted(_ listID: UUID, movedText: String) {
            inboxChanged()
            guard !movedText.isEmpty else { return }
            deletedLists[listID] = .redirected(text: movedText, inboxRevision: inboxRevision)
        }

        /// Returns the new Inbox text, or nil when Inbox keeps its text.
        mutating func redirect(_ text: String, from listID: UUID, inboxText: String) -> String? {
            var previous = ""
            var ownsInboxTail = false
            if case .redirected(let redirectedText, let revision) = deletedLists[listID] {
                previous = redirectedText
                ownsInboxTail = revision == inboxRevision
            }
            guard text != previous else { return nil }
            var updated: String?
            if ownsInboxTail, !previous.isEmpty, inboxText.hasSuffix(previous) {
                var base = String(inboxText.dropLast(previous.count))
                if base.hasSuffix("\n\n") { base.removeLast(2) }
                updated = base + (base.isEmpty || text.isEmpty ? "" : "\n\n") + text
            } else if !text.isEmpty {
                updated = inboxText + (inboxText.isEmpty ? "" : "\n\n") + text
            }
            inboxChanged()
            deletedLists[listID] = .redirected(text: text, inboxRevision: inboxRevision)
            return updated
        }

        mutating func switchScope(retiring listIDs: Set<UUID>) {
            deletedLists = Dictionary(uniqueKeysWithValues: listIDs.map { ($0, DeletedList.retired) })
            inboxChanged()
        }
    }

    func composerDraft(for listID: UUID) -> ComposerDraft {
        composerDrafts.draft(for: listID)
    }

    var composerDraftScope: String { composerDrafts.scope }

    var cliScopeToken: String {
        Self.cliScopeToken(for: recoveryScope, accountID: additionalAccountID)
    }

    /// The token `cliScopeToken` takes once the model shows the library of `recoveryScope`.
    static func cliScopeToken(for recoveryScope: SnipRecoveryScope?, accountID: UUID? = nil) -> String {
        let scope = draftScope(for: recoveryScope)
        guard let accountID else { return SnipCLIScopeToken.token(for: scope) }
        return SnipCLIScopeToken.token(for: "library:\(accountID.uuidString):\(scope)")
    }

    var attachmentSourceScope: SnipRecoveryScope { SnipRecoveryScope(Self.draftScope(for: recoveryScope)) }

    static func draftScope(for recoveryScope: SnipRecoveryScope?) -> String {
        recoveryScope?.rawValue ?? "local"
    }

    func saveComposerText(_ text: String, for listID: UUID) {
        guard !composerRedirection.isRetired(listID) else { return }
        guard liveComposerListID(listID) != listID else {
            composerDrafts.setText(text, for: listID)
            if listID == SnipList.inboxID { composerRedirection.inboxChanged() }
            return
        }
        let inboxText = composerDrafts.draft(for: SnipList.inboxID).text
        if let updated = composerRedirection.redirect(text, from: listID, inboxText: inboxText) {
            composerDrafts.setText(updated, for: SnipList.inboxID)
        }
    }

    func flushComposerDrafts() {
        composerDrafts.flushText()
    }

    func addDraftAttachments(_ urls: [URL], to listID: UUID) {
        guard !composerRedirection.isRetired(listID) else { return }
        composerDrafts.add(urls, to: liveComposerListID(listID))
    }

    func replaceDraftAttachments(_ urls: [URL], in listID: UUID) {
        guard !composerRedirection.isRetired(listID) else { return }
        composerDrafts.replaceAttachments(urls, for: liveComposerListID(listID))
    }

    func addTemporaryDraftAttachment(_ url: URL, to listID: UUID) {
        guard !composerRedirection.isRetired(listID) else { return }
        composerDrafts.addTemporary(url, to: liveComposerListID(listID))
    }

    func stageScreenCapture() -> URL {
        composerDrafts.stageScreenCapture()
    }

    func finishScreenCapture(_ url: URL, in listID: UUID, succeeded: Bool) {
        guard !composerRedirection.isRetired(listID) else { return }
        composerDrafts.finishScreenCapture(
            url, in: liveComposerListID(listID), succeeded: succeeded
        )
    }

    func removeDraftAttachment(_ url: URL, from listID: UUID) {
        guard !composerRedirection.isRetired(listID) else { return }
        composerDrafts.remove(url, from: liveComposerListID(listID))
    }

    private func liveComposerListID(_ listID: UUID) -> UUID {
        lists.contains(where: { $0.id == listID }) ? listID : SnipList.inboxID
    }

    func clearDraft(for listID: UUID) {
        guard !composerRedirection.isRetired(listID) else { return }
        composerDrafts.clear(listID: listID)
        if listID == SnipList.inboxID { composerRedirection.inboxChanged() }
    }

    func moveComposerDraftToInbox(from listID: UUID) {
        composerDrafts.moveDraft(from: listID, to: SnipList.inboxID)
        composerDrafts.flushText()
        composerRedirection.inboxChanged()
    }

    func redirectDeletedListDraft(from listID: UUID) {
        let text = composerDrafts.draft(for: listID).text
        composerDrafts.moveDraft(from: listID, to: SnipList.inboxID)
        composerDrafts.flushText()
        composerRedirection.listDeleted(listID, movedText: text)
    }

    func saveComposerDraft(
        content: String, listID: UUID, destinationListID: UUID? = nil,
        expectedScope: String? = nil, expectedLibraryRevision: UUID? = nil
    ) async -> Bool {
        let revision = expectedLibraryRevision ?? libraryRevision
        let scope = expectedScope ?? composerDrafts.scope
        let destinationID = destinationListID ?? listID
        return await withCommandLock {
            guard libraryRevision == revision, composerDrafts.scope == scope,
                  !composerRedirection.isRetired(listID),
                  liveComposerListID(listID) == listID,
                  lists.contains(where: { $0.id == destinationID }) else { return false }
            let snapshot = composerDrafts.beginSave(listID: listID, content: content)
            let result = await addResultUnlocked(
                content: snapshot.draft.text,
                origin: .quickEntry,
                source: nil,
                attachmentURLs: snapshot.draft.attachments,
                listID: destinationID,
                requestID: UUID()
            )
            let saved: Bool
            switch result {
            case .success(.added): saved = true
            case .success(.duplicate): saved = false
            case .failure(let error):
                presentError(error, operation: "snip.add")
                saved = false
            }
            composerDrafts.finishSave(snapshot, saved: saved)
            return saved
        }
    }
}
