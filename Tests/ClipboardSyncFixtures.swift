import CloudKit
import Foundation
import SnipSnapPersistence
@testable import SnipSnapCloud

// Clipboard sync fixtures the Mac and iOS clipboard tests share.

/// The saved-snips namespace key the app passes as the clipboard generation, for a new sync
/// generation in one account.
func clipboardSyncGeneration(account: String = "account-A") -> String {
    let generation = UUID()
    let value = generation.uuidString.lowercased()
    let namespace = ICloudSyncNamespaceBinding(
        scope: "private",
        accountLineage: account,
        generation: generation,
        zones: [
            ICloudSyncZoneBinding(name: "snips-\(value)", ownerName: "_defaultOwner"),
            ICloudSyncZoneBinding(name: "payloads-\(value)", ownerName: "_defaultOwner"),
        ]
    )
    return SnipRecoveryScopeFactory.scope(forActiveCloudNamespace: namespace)!.rawValue
}

/// The sync generation the app reports; a test changes it to adopt a new one.
@MainActor
final class ClipboardSyncGenerationSource {
    var current: String
    /// Each sync run, and each retry after a set-aside, asks once.
    private(set) var requestCount = 0

    init(_ current: String) {
        self.current = current
    }

    func generation() async -> String? {
        requestCount += 1
        return current
    }
}

/// Holds the first upload, if asked, until the test resumes it; a cancelled run then uploads nothing.
actor ClipboardHeldUploadCloud: ClipboardCloudTransport {
    private var snapshot = ClipboardCloudSnapshot()
    private var holdsNextSave: Bool
    private var heldSave: CheckedContinuation<Void, Never>?

    init(holdsFirstUpload: Bool = true) {
        holdsNextSave = holdsFirstUpload
    }

    var uploadedEntryIDs: Set<UUID> { Set(snapshot.entries.keys) }
    var uploadedTombstoneIDs: Set<UUID> { Set(snapshot.tombstones.keys) }

    /// Waits for the upload to be held. On timeout it stops holding, so no later upload hangs.
    func uploadHeld(within timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while heldSave == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if heldSave == nil { holdsNextSave = false }
        return heldSave != nil
    }

    func resumeUpload() {
        heldSave?.resume()
        heldSave = nil
    }

    func fetch() -> ClipboardCloudSnapshot { snapshot }

    func save(_ incoming: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation) async throws {
        if holdsNextSave {
            holdsNextSave = false
            await withCheckedContinuation { heldSave = $0 }
        }
        try cancellation.check()
        snapshot = incoming
    }

}

/// An iCloud account with no storage left, which refuses every upload.
actor ClipboardFullCloud: ClipboardCloudTransport {
    private(set) var uploadTries = 0

    func fetch() -> ClipboardCloudSnapshot { ClipboardCloudSnapshot() }

    func save(_ incoming: ClipboardCloudSnapshot, cancellation: ClipboardCloudCancellation) async throws {
        uploadTries += 1
        throw CKError(.quotaExceeded)
    }
}

@MainActor
final class ClipboardSyncGenerationGate {
    private(set) var requestCount = 0
    private let heldRequests: Set<Int>
    private var held: [Int: CheckedContinuation<String?, any Error>] = [:]

    init(holding requests: Set<Int>) {
        heldRequests = requests
    }

    func generation() async throws -> String? {
        requestCount += 1
        let request = requestCount
        guard heldRequests.contains(request) else { return nil }
        return try await withCheckedThrowingContinuation { held[request] = $0 }
    }

    func isHolding(_ request: Int) -> Bool {
        held[request] != nil
    }

    func release(_ request: Int, throwing error: (any Error)? = nil) {
        guard let continuation = held.removeValue(forKey: request) else { return }
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume(returning: nil)
        }
    }

    /// The clipboard cloud service rejects an empty generation as unavailable before it uses
    /// CloudKit. A released run that reaches the service while sync is on reports that error.
    func releaseWithEmptyGeneration(_ request: Int) {
        held.removeValue(forKey: request)?.resume(returning: "")
    }
}
